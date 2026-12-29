defmodule KilnCMSWeb.GraphqlCustomWhereTest do
  @moduledoc """
  `customWhere` (#2290): typed conditions on admin-defined custom fields, on
  every list query that takes `customFilter`. The conditions are translated
  into `customFilter`'s own conditions by `CustomFieldQuery`, so the tests pin
  the operator matrix, the kind check, privacy, limits and, throughout, that the
  two arguments agree.
  """
  # async: false — the documents go through the shared endpoint and sandbox.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.CMS

  @schema KilnCMSWeb.GraphqlSchema

  @query """
  query ($w: [CustomFieldCondition!], $f: JsonString) {
    publishedPosts(limit: 100, customWhere: $w, customFilter: $f) { results { id } }
  }
  """

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "gcw-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp slug, do: "gcw-#{System.unique_integer([:positive])}"

  defp run(vars, actor \\ nil, query \\ @query),
    do: Absinthe.run(query, @schema, variables: vars, context: %{actor: actor})

  defp ids!(where, actor \\ nil) do
    assert {:ok, result} = run(%{"w" => where}, actor)
    refute Map.has_key?(result, :errors), inspect(result[:errors])
    result.data["publishedPosts"]["results"] |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  defp filter_ids!(filter, actor \\ nil) do
    assert {:ok, result} = run(%{"f" => Jason.encode!(filter)}, actor)
    refute Map.has_key?(result, :errors), inspect(result[:errors])
    result.data["publishedPosts"]["results"] |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  defp error!(where, actor \\ nil) do
    assert {:ok, %{errors: [_ | _] = errors}} = run(%{"w" => where}, actor)
    errors |> Enum.map_join("; ", & &1.message)
  end

  defp sorted(posts), do: posts |> Enum.map(& &1.id) |> Enum.sort()

  setup do
    admin = user(:admin)

    for {name, type, extra} <- [
          {"title_text", :string, %{}},
          {"count", :integer, %{}},
          {"price", :float, %{}},
          {"featured", :boolean, %{}},
          {"on", :date, %{}},
          {"at", :datetime, %{}},
          {"tagged", :string, %{multiple: true}},
          {"secret", :string, %{private: true}}
        ] do
      CMS.create_field_definition!(
        Map.merge(%{content_type: :post, label: name, name: name, field_type: type}, extra),
        actor: admin
      )
    end

    post = fn fields ->
      %{title: "Post #{System.unique_integer([:positive])}", slug: slug(), custom_fields: fields}
      |> CMS.create_post!(actor: admin)
      |> then(&CMS.publish_post!(&1, %{}, actor: admin))
    end

    apple =
      post.(%{
        "title_text" => "Red Apple",
        "count" => 1,
        "price" => 5.5,
        "featured" => true,
        "on" => "2026-01-01",
        "at" => "2026-01-01T10:00:00Z",
        "tagged" => ["a", "b"],
        "secret" => "classified"
      })

    pear =
      post.(%{
        "title_text" => "green_pear 100%",
        "count" => 5,
        "price" => 10,
        "featured" => false,
        "on" => "2026-06-01",
        "at" => "2026-06-01T10:00:00Z",
        "tagged" => ["c"]
      })

    plum =
      post.(%{
        "title_text" => "Blue Plum",
        "count" => 10,
        "price" => 20.25,
        "on" => "2026-12-01",
        "at" => "2026-12-01T10:00:00Z"
      })

    bare = post.(%{})

    %{admin: admin, apple: apple, pear: pear, plum: plum, bare: bare}
  end

  describe "the operator matrix" do
    test "string", %{apple: a, pear: p, plum: l} do
      t = fn op -> [%{"name" => "title_text", "string" => op}] end

      assert ids!(t.(%{"eq" => "Red Apple"})) == sorted([a])
      assert ids!(t.(%{"notEq" => "Red Apple"})) == sorted([p, l])
      assert ids!(t.(%{"in" => ["Red Apple", "Blue Plum"]})) == sorted([a, l])
      assert ids!(t.(%{"contains" => "PLUM"})) == sorted([l])
      assert ids!(t.(%{"startsWith" => "red"})) == sorted([a])
      assert ids!(t.(%{"startsWith" => "apple"})) == []
      assert ids!(t.(%{"isNull" => false})) == sorted([a, p, l])
    end

    test "int", %{apple: a, pear: p, plum: l} do
      t = fn op -> [%{"name" => "count", "int" => op}] end

      assert ids!(t.(%{"eq" => 5})) == sorted([p])
      assert ids!(t.(%{"notEq" => 5})) == sorted([a, l])
      assert ids!(t.(%{"in" => [1, 10]})) == sorted([a, l])
      assert ids!(t.(%{"gt" => 5})) == sorted([l])
      assert ids!(t.(%{"gte" => 5})) == sorted([p, l])
      assert ids!(t.(%{"lt" => 5})) == sorted([a])
      assert ids!(t.(%{"lte" => 5})) == sorted([a, p])
      assert ids!(t.(%{"gte" => 2, "lt" => 10})) == sorted([p])
    end

    test "float compares numerically, not as text", %{apple: a, pear: p, plum: l} do
      t = fn op -> [%{"name" => "price", "float" => op}] end

      assert ids!(t.(%{"gt" => 9.5})) == sorted([p, l])
      assert ids!(t.(%{"eq" => 10.0})) == sorted([p])
      assert ids!(t.(%{"notEq" => 10})) == sorted([a, l])
      assert ids!(t.(%{"in" => [5.5, 20.25]})) == sorted([a, l])
      assert ids!(t.(%{"lte" => 5.5})) == sorted([a])
      assert ids!(t.(%{"lt" => 20.25, "gte" => 5.5})) == sorted([a, p])
    end

    test "boolean", %{apple: a, pear: p, bare: b} do
      t = fn op -> [%{"name" => "featured", "boolean" => op}] end

      assert ids!(t.(%{"eq" => true})) == sorted([a])
      assert ids!(t.(%{"eq" => false})) == sorted([p])
      assert b.id in ids!(t.(%{"isNull" => true}))
      assert ids!(t.(%{"isNull" => false})) == sorted([a, p])
    end

    test "date", %{apple: a, pear: p, plum: l} do
      t = fn op -> [%{"name" => "on", "date" => op}] end

      assert ids!(t.(%{"eq" => "2026-06-01"})) == sorted([p])
      assert ids!(t.(%{"notEq" => "2026-06-01"})) == sorted([a, l])
      assert ids!(t.(%{"in" => ["2026-01-01", "2026-12-01"]})) == sorted([a, l])
      assert ids!(t.(%{"gt" => "2026-01-01"})) == sorted([p, l])
      assert ids!(t.(%{"gte" => "2026-06-01", "lte" => "2026-06-30"})) == sorted([p])
      assert ids!(t.(%{"lt" => "2026-06-01"})) == sorted([a])
    end

    test "dateTime", %{apple: a, pear: p, plum: l} do
      t = fn op -> [%{"name" => "at", "dateTime" => op}] end

      assert ids!(t.(%{"eq" => "2026-06-01T10:00:00Z"})) == sorted([p])
      assert ids!(t.(%{"gt" => "2026-06-01T10:00:00Z"})) == sorted([l])
      assert ids!(t.(%{"lte" => "2026-06-01T10:00:00Z"})) == sorted([a, p])
      # Wall clock (#2678): an offset is ignored, as the write ignored it, so
      # 10:00+02:00 is the stored 10:00 and 12:00+02:00 is not.
      assert ids!(t.(%{"eq" => "2026-06-01T10:00:00+02:00"})) == sorted([p])
      assert ids!(t.(%{"eq" => "2026-06-01T12:00:00+02:00"})) == []
      assert ids!(t.(%{"gt" => "2026-06-01T10:00:00-05:00"})) == sorted([l])
      # No offset at all is a time as written, too.
      assert ids!(t.(%{"eq" => "2026-06-01T10:00:00"})) == sorted([p])

      assert ids!(t.(%{"in" => ["2026-01-01T10:00:00Z", "2026-12-01T10:00:00Z"]})) ==
               sorted([a, l])
    end

    test "a dateTime operand variable is a NaiveDateTime", %{pear: p} do
      query = fn type ->
        """
        query ($t: #{type}) {
          publishedPosts(limit: 100, customWhere: [{name: "at", dateTime: {eq: $t}}]) {
            results { id }
          }
        }
        """
      end

      assert {:ok, %{data: data} = result} =
               run(%{"t" => "2026-06-01T10:00:00"}, nil, query.("NaiveDateTime"))

      refute Map.has_key?(result, :errors)
      assert Enum.map(data["publishedPosts"]["results"], & &1["id"]) == [p.id]

      assert {:ok, %{errors: [_ | _]}} =
               run(%{"t" => "2026-06-01T10:00:00Z"}, nil, query.("DateTime"))
    end

    # #2678: the operand kept its fractional seconds, and every spelling a
    # write could have stored is matched.
    test "dateTime with fractional seconds", %{admin: admin, pear: p, plum: l} do
      post = fn at ->
        %{title: "Post", slug: slug(), custom_fields: %{"at" => at}}
        |> CMS.create_post!(actor: admin)
        |> then(&CMS.publish_post!(&1, %{}, actor: admin))
      end

      short = post.("2026-06-01T10:00:00.25")
      full = post.("2026-06-01T10:00:00.250000")
      t = fn op -> [%{"name" => "at", "dateTime" => op}] end

      assert ids!(t.(%{"eq" => "2026-06-01T10:00:00.250Z"})) == sorted([short, full])
      assert ids!(t.(%{"notEq" => "2026-06-01T10:00:00.25Z"})) |> Enum.member?(short.id) == false
      assert ids!(t.(%{"gt" => "2026-06-01T10:00:00.25Z"})) == sorted([l])
      assert ids!(t.(%{"gte" => "2026-06-01T10:00:00.25Z"})) == sorted([short, full, l])

      assert ids!(t.(%{"gt" => "2026-06-01T10:00:00Z", "lt" => "2026-12-01T10:00:00Z"})) ==
               sorted([short, full])

      assert ids!(t.(%{"lte" => "2026-06-01T10:00:00Z"})) |> Enum.member?(p.id)
    end

    test "conditions are ANDed, also on one field", %{pear: p, plum: l} do
      assert ids!([
               %{"name" => "count", "int" => %{"gt" => 1}},
               %{"name" => "price", "float" => %{"gt" => 15}}
             ]) == sorted([l])

      assert ids!([
               %{"name" => "count", "int" => %{"gt" => 1}},
               %{"name" => "count", "int" => %{"lt" => 10}}
             ]) == sorted([p])
    end

    test "a multiple string keeps eq and in as list contains", %{apple: a, pear: p} do
      t = fn op -> [%{"name" => "tagged", "string" => op}] end

      assert ids!(t.(%{"eq" => "a"})) == sorted([a])
      assert ids!(t.(%{"in" => ["b", "c"]})) == sorted([a, p])
    end

    test "an empty or missing customWhere changes nothing", %{apple: a, pear: p, plum: l, bare: b} do
      assert ids!([]) == sorted([a, p, l, b])
      assert {:ok, %{data: %{"publishedPosts" => _}}} = run(%{})
    end
  end

  describe "escaping" do
    test "contains and startsWith take %, _ and \\ literally", %{pear: p} do
      t = fn key, text -> [%{"name" => "title_text", "string" => %{key => text}}] end

      assert ids!(t.("contains", "100%")) == sorted([p])
      assert ids!(t.("contains", "n_p")) == sorted([p])
      # An unescaped `_` or `%` would match these.
      assert ids!(t.("contains", "g_e")) == []
      assert ids!(t.("contains", "%")) == sorted([p])
      assert ids!(t.("startsWith", "%")) == []
      assert ids!(t.("startsWith", "green_")) == sorted([p])
      assert ids!(t.("startsWith", "gre_n")) == []
      assert ids!(t.("contains", "\\")) == []
    end

    test "customFilter takes the same operators (additive)", %{apple: a, pear: p} do
      assert filter_ids!(%{"title_text" => %{"contains" => "APPLE"}}) == sorted([a])
      assert filter_ids!(%{"title_text" => %{"starts_with" => "green_"}}) == sorted([p])
      assert filter_ids!(%{"title_text" => %{"contains" => "n_p"}}) == sorted([p])
      assert filter_ids!(%{"title_text" => %{"contains" => "n__p"}}) == []
    end

    test "the new operators are refused on a non-text field through customFilter" do
      assert {:ok, %{errors: [%{message: message}]}} =
               run(%{"f" => Jason.encode!(%{"count" => %{"contains" => "1"}})})

      assert message =~ "text-like"
    end

    test "the new operators are refused on a multiple field through customFilter" do
      assert {:ok, %{errors: [%{message: message}]}} =
               run(%{"f" => Jason.encode!(%{"tagged" => %{"contains" => "["}})})

      assert message =~ "contains is not supported on custom field \"tagged\" (a list)"
    end
  end

  # #2739: `customFilter` is JSON, so an operand can be an object or a list of
  # them; it is the argument's error, not a raise out of `to_string/1`.
  describe "customFilter operand shapes" do
    test "an object or a list of objects beside ilike is an error naming the field" do
      for {operand, expected} <- [
            {[%{}], ~s(ilike on custom field "title_text" takes one value, not a list)},
            {%{"x" => 1},
             ~s(ilike on custom field "title_text" takes a value, not a nested filter)}
          ] do
        assert {:ok, %{errors: [%{message: message}]}} =
                 run(%{"f" => Jason.encode!(%{"title_text" => %{"ilike" => operand}})})

        assert message =~ expected
      end
    end

    test "an object among the items of in on a date list or field is an error" do
      date = %{"year" => 2026, "month" => 3, "day" => 1}

      assert {:ok, %{errors: [%{message: message}]}} =
               run(%{"f" => Jason.encode!(%{"on" => %{"in" => [date]}})})

      assert message =~ ~s(in on custom field "on" takes a value, not a nested filter)
    end
  end

  # #2677: the issue's four examples, through both arguments — an operand is
  # matched as sent and as the write stored it.
  describe "operands tidied as the write tidied the value" do
    test "color, email, telephone and time match their stored spelling", %{admin: admin} do
      for {type, written, operand} <- [
            {:color, "#ffffff", "#FFF"},
            {:email, "a@example.com", "a@Example.com"},
            {:telephone, "+442079460958", "+44 20 7946 0958"},
            {:time, "09:30", "9:30"}
          ] do
        name = "tidy#{System.unique_integer([:positive])}"

        CMS.create_field_definition!(
          %{content_type: :post, label: name, name: name, field_type: type},
          actor: admin
        )

        match =
          %{title: "Tidy", slug: slug(), custom_fields: %{name => written}}
          |> CMS.create_post!(actor: admin)
          |> then(&CMS.publish_post!(&1, %{}, actor: admin))

        assert {type, ids!([%{"name" => name, "string" => %{"eq" => operand}}])} ==
                 {type, [match.id]}

        assert {type, ids!([%{"name" => name, "string" => %{"in" => ["x", operand]}}])} ==
                 {type, [match.id]}

        assert {type, ids!([%{"name" => name, "string" => %{"notEq" => operand}}])} ==
                 {type, []}

        assert {type, filter_ids!(%{name => operand})} == {type, [match.id]}
        assert {type, filter_ids!(%{name => %{"in" => [operand]}})} == {type, [match.id]}
      end
    end
  end

  describe "customFilter regression" do
    test "customFilter still works alone, with ilike and bare equality", %{apple: a, plum: l} do
      assert filter_ids!(%{"count" => %{"gt" => 5}}) == sorted([l])
      assert filter_ids!(%{"title_text" => "Red Apple"}) == sorted([a])
      assert filter_ids!(%{"title_text" => %{"ilike" => "%apple"}}) == sorted([a])
    end

    test "customWhere and customFilter together are ANDed", %{pear: p, plum: l} do
      assert {:ok, %{data: data}} =
               run(%{
                 "w" => [%{"name" => "count", "int" => %{"gte" => 5}}],
                 "f" => Jason.encode!(%{"price" => %{"gt" => 15}})
               })

      assert Enum.map(data["publishedPosts"]["results"], & &1["id"]) == [l.id]
      refute p.id == l.id
    end

    test "customWhere returns the rows customFilter does", %{apple: a} do
      pairs = [
        {[%{"name" => "price", "float" => %{"gt" => 5, "lt" => 15}}],
         %{"price" => %{"gt" => 5, "lt" => 15}}},
        {[%{"name" => "title_text", "string" => %{"in" => ["Red Apple", "x"]}}],
         %{"title_text" => %{"in" => ["Red Apple", "x"]}}},
        {[%{"name" => "featured", "boolean" => %{"eq" => true}}], %{"featured" => true}},
        {[%{"name" => "on", "date" => %{"gte" => "2026-02-01"}}],
         %{"on" => %{"gte" => "2026-02-01"}}},
        {[%{"name" => "count", "int" => %{"isNull" => true}}], %{"count" => %{"null" => true}}}
      ]

      for {where, filter} <- pairs do
        assert ids!(where) == filter_ids!(filter), inspect(where)
      end

      assert a.id in ids!([%{"name" => "featured", "boolean" => %{"eq" => true}}])
    end
  end

  describe "the kind check" do
    test "a wrong kind names the field's actual kind" do
      message = error!([%{"name" => "title_text", "float" => %{"gt" => 1}}])
      assert message =~ ~s("title_text")
      assert message =~ "string field"
      assert message =~ "not float"

      assert error!([%{"name" => "count", "string" => %{"eq" => "1"}}]) =~ "int field"
      assert error!([%{"name" => "price", "int" => %{"eq" => 1}}]) =~ "float field"
      assert error!([%{"name" => "at", "date" => %{"eq" => "2026-01-01"}}]) =~ "dateTime field"
    end

    test "exactly one kind key, and at least one operator" do
      assert error!([%{"name" => "count"}]) =~ "exactly one of"
      assert error!([%{"name" => "count"}]) =~ "got none"

      both = [%{"name" => "count", "int" => %{"eq" => 1}, "float" => %{"eq" => 1}}]
      assert error!(both) =~ "got int, float"

      assert error!([%{"name" => "count", "int" => %{}}]) =~ "at least one operator"
    end

    test "a list of strings takes string eq, notEq, in and isNull" do
      assert error!([%{"name" => "tagged", "string" => %{"contains" => "a"}}]) =~
               "supports only eq, notEq, in and isNull"

      assert error!([%{"name" => "tagged", "int" => %{"eq" => 1}}]) =~
               "is a list of string values, not int"
    end

    test "a field customWhere does not type is pointed at customFilter", %{admin: admin} do
      CMS.create_field_definition!(
        %{content_type: :post, name: "where", label: "Where", field_type: :geolocation},
        actor: admin
      )

      assert error!([%{"name" => "where", "string" => %{"eq" => "x"}}]) =~ "customFilter"
    end

    # #2913: the other surfaces get snake_case; GraphQL's own text is unchanged,
    # word for word, so a client matching on it keeps working.
    test "the messages keep GraphQL's camelCase spelling", %{admin: admin} do
      CMS.create_field_definition!(
        %{content_type: :post, name: "spot", label: "Spot", field_type: :geolocation},
        actor: admin
      )

      assert error!([%{"name" => "at", "date" => %{"eq" => "2026-01-01"}}]) =~
               ~s(custom field "at" is a dateTime field, not date; use the dateTime condition)

      assert error!([%{"name" => "count", "string" => %{"eq" => "1"}}]) =~
               ~s(custom field "count" is a int field, not string; use the int condition)

      assert error!([%{"name" => "count"}]) =~
               ~s(the condition on "count" needs exactly one of string, int, float, boolean, ) <>
                 "date, dateTime, got none"

      assert error!([%{"name" => "tagged", "string" => %{"contains" => "a"}}]) =~
               ~s(custom field "tagged" is a list: customWhere supports only eq, notEq, in and ) <>
                 "isNull on it (customFilter also takes has, has_all, has_none and count)"

      assert error!([%{"name" => "spot", "string" => %{"eq" => "x"}}]) =~
               ~s(custom field "spot" has kind geolocation, which customWhere does not ) <>
                 "support; use customFilter"
    end

    test "a built-in relationship name is not a custom field" do
      assert error!([%{"name" => "tags", "string" => %{"eq" => "x"}}]) =~ "unknown custom field"
    end

    test "an unknown field is refused" do
      assert error!([%{"name" => "nope", "string" => %{"eq" => "x"}}]) =~
               ~s(unknown custom field "nope")
    end

    test "an operand of the wrong type is refused by GraphQL, not the database" do
      assert {:ok, %{errors: [_ | _]}} =
               run(%{"w" => [%{"name" => "price", "float" => %{"gt" => "abc"}}]})

      assert {:ok, %{errors: [_ | _]}} =
               run(%{"w" => [%{"name" => "on", "date" => %{"gt" => "not a date"}}]})
    end
  end

  describe "private fields" do
    @secret [%{"name" => "secret", "string" => %{"eq" => "classified"}}]

    test "unknown below editor, the same error as a missing field", %{apple: a} do
      missing = error!([%{"name" => "nope", "string" => %{"eq" => "classified"}}])
      assert missing =~ "unknown custom field"

      for actor <- [nil, user(:viewer)] do
        assert error!(@secret, actor) == String.replace(missing, "nope", "secret")
      end

      assert ids!(@secret, user(:editor)) == sorted([a])
      assert ids!(@secret, user(:admin)) == sorted([a])
    end

    test "customWhere and customFilter agree for every actor", %{apple: a} do
      for actor <- [nil, user(:viewer), user(:editor)] do
        where = run(%{"w" => @secret}, actor)
        filter = run(%{"f" => Jason.encode!(%{"secret" => "classified"})}, actor)

        case {where, filter} do
          {{:ok, %{errors: [w]}}, {:ok, %{errors: [f]}}} ->
            assert w.message == f.message

          {{:ok, %{data: w}}, {:ok, %{data: f}}} ->
            assert w == f
            assert Enum.map(w["publishedPosts"]["results"], & &1["id"]) == [a.id]
        end
      end
    end
  end

  describe "Entry scoping" do
    test "a dynamic type's field is typed per type", %{admin: admin} do
      mk = fn n ->
        type =
          CMS.create_type_definition!(
            %{name: "gcw_type_#{n}_#{System.unique_integer([:positive])}", label: "T#{n}"},
            actor: admin
          )

        CMS.create_field_definition!(
          %{type_definition_id: type.id, name: "rank", label: "Rank", field_type: :integer},
          actor: admin
        )

        entry =
          %{
            title: "E#{n}",
            slug: slug(),
            type_definition_id: type.id,
            custom_fields: %{"rank" => n}
          }
          |> CMS.create_entry!(actor: admin)
          |> CMS.publish_entry!(%{}, actor: admin)

        {type, entry}
      end

      {type1, e1} = mk.(1)
      {_type2, e2} = mk.(2)

      query = """
      query ($t: String, $w: [CustomFieldCondition!]) {
        publishedEntries(limit: 100, filter: {typeName: {eq: $t}}, customWhere: $w) { results { id } }
      }
      """

      where = [%{"name" => "rank", "int" => %{"gte" => 1}}]
      assert {:ok, %{data: data} = result} = run(%{"t" => type1.name, "w" => where}, nil, query)
      refute result[:errors]
      assert Enum.map(data["publishedEntries"]["results"], & &1["id"]) == [e1.id]
      refute e1.id == e2.id

      bad = [%{"name" => "rank", "string" => %{"eq" => "1"}}]

      assert {:ok, %{errors: [%{message: message}]}} =
               run(%{"t" => type1.name, "w" => bad}, nil, query)

      assert message =~ "int field"
    end
  end

  describe "limits" do
    test "more than the maximum conditions is refused" do
      max = KilnCMSWeb.GraphqlLimits.max_custom_conditions()
      one = %{"name" => "count", "int" => %{"gte" => 0}}

      assert is_list(ids!(List.duplicate(one, max)))
      assert error!(List.duplicate(one, max + 1)) =~ "at most #{max} conditions"
    end

    test "an in list over the maximum is refused" do
      max = KilnCMSWeb.GraphqlLimits.max_custom_in_values()

      assert is_list(ids!([%{"name" => "count", "int" => %{"in" => Enum.to_list(1..max)}}]))

      assert error!([%{"name" => "count", "int" => %{"in" => Enum.to_list(1..(max + 1))}}]) =~
               "at most #{max} values"
    end

    test "each condition adds to the query's price" do
      none = KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{}, 3, nil)

      three =
        KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{custom_where: [%{}, %{}, %{}]}, 3, nil)

      assert three > none
      assert three - none == 3 * 5
    end

    test "a document of maximum conditions stays under the complexity cap" do
      max = KilnCMSWeb.GraphqlLimits.max_custom_conditions()

      cost =
        KilnCMSWeb.GraphqlLimits.custom_where_complexity(
          %{limit: 10, custom_where: List.duplicate(%{}, max)},
          1,
          nil
        )

      assert cost <= KilnCMSWeb.GraphqlLimits.max_complexity()
    end
  end

  describe "customFilter price (#2446)" do
    defp filter_price(filter),
      do:
        KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{custom_filter: filter}, 3, nil) -
          KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{}, 3, nil)

    test "each custom field name adds 5, at the top level or in a group" do
      assert filter_price(%{"price" => %{"gt" => 1}, "count" => 2}) == 2 * 5

      # One field pays once, however many operators it holds.
      assert filter_price(%{"price" => %{"gt" => 1, "lt" => 9}}) == 5

      assert filter_price(%{
               "price" => 1,
               "_or" => [
                 %{"count" => 1},
                 %{"_not" => %{"_and" => [%{"count" => 2}, %{"on" => "2026-01-01"}]}}
               ]
             }) == 4 * 5
    end

    test "groups are counted in every spelling the read accepts" do
      # Position-keyed (a query string's list) and atom keys (an Elixir caller).
      assert filter_price(%{"_or" => %{"0" => %{"a" => 1}, "1" => %{"b" => 1}}}) == 2 * 5
      assert filter_price(%{_or: [%{a: 1}, %{_not: %{b: 1}}]}) == 2 * 5
    end

    test "_native pays 1 per built-in predicate and a malformed filter costs nothing extra" do
      assert filter_price(%{"_native" => %{"title" => "x"}}) == 1
      assert filter_price(%{"_or" => [%{"_native" => %{"title" => "x"}}, %{"a" => 1}]}) == 5 + 1
      assert filter_price(nil) == 0
      assert filter_price(%{"_or" => "nope", "_not" => 1}) == 0
    end

    test "customFilter and customWhere add up" do
      both =
        KilnCMSWeb.GraphqlLimits.custom_where_complexity(
          %{custom_filter: %{"a" => 1}, custom_where: [%{}, %{}]},
          3,
          nil
        )

      assert both - KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{}, 3, nil) == 3 * 5
    end

    test "the endpoint's cap refuses a wide group the read would accept" do
      query = """
      query ($f: JsonString) {
        publishedPosts(limit: 2, customFilter: $f) { results { id } }
      }
      """

      capped = fn filter ->
        Absinthe.run(
          query,
          @schema,
          [variables: %{"f" => Jason.encode!(filter)}, context: %{actor: nil}] ++
            KilnCMSWeb.GraphqlLimits.options()
        )
      end

      narrow = %{"_or" => [%{"count" => 1}, %{"count" => 10}]}
      assert {:ok, %{data: %{"publishedPosts" => %{"results" => [_, _]}}}} = capped.(narrow)

      # 50 members is within the read's own cap; at 5 each it is over 200.
      wide = %{"_or" => List.duplicate(%{"count" => 1}, 50)}
      assert is_list(filter_ids!(wide))
      assert {:ok, %{errors: [_ | _] = errors} = result} = capped.(wide)
      refute Map.has_key?(result, :data)
      assert Enum.any?(errors, &(&1.message =~ "complexity")), inspect(errors)
    end

    # `JsonString` decodes one layer of JSON and the read's `:map` argument
    # decodes the string that is left, so the filter applies either way.
    test "a customFilter encoded twice costs what it costs encoded once" do
      price = fn filter ->
        KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{custom_filter: filter}, 3, nil)
      end

      filter = %{"_or" => [%{"count" => 1}, %{"price" => 2}], "featured" => true}
      once = price.(filter)

      assert once - price.(%{}) == 3 * 5
      assert price.(Jason.encode!(filter)) == once
      assert price.(filter |> Jason.encode!() |> Jason.encode!()) == once
      assert price.("not json") == price.(%{})

      query = """
      query ($f: JsonString) {
        publishedPosts(limit: 2, customFilter: $f) { results { id } }
      }
      """

      capped = fn variable ->
        Absinthe.run(
          query,
          @schema,
          [variables: %{"f" => variable}, context: %{actor: nil}] ++
            KilnCMSWeb.GraphqlLimits.options()
        )
      end

      twice = fn filter -> filter |> Jason.encode!() |> Jason.encode!() end

      narrow = %{"_or" => [%{"count" => 1}, %{"count" => 10}]}

      assert {:ok, %{data: %{"publishedPosts" => %{"results" => [_, _]}}}} =
               capped.(twice.(narrow))

      wide = %{"_or" => List.duplicate(%{"count" => 1}, 50)}
      assert {:ok, %{errors: [_ | _] = errors} = result} = capped.(twice.(wide))
      refute Map.has_key?(result, :data)
      assert Enum.any?(errors, &(&1.message =~ "complexity")), inspect(errors)
    end

    test "a relationship list pays for its conditions too" do
      limits = KilnCMSWeb.GraphqlLimits

      assert limits.list_complexity(%{limit: 1, custom_filter: %{"a" => 1, "b" => 2}}, 1, nil) -
               limits.list_complexity(%{limit: 1}, 1, nil) == 2 * 5

      assert limits.list_complexity(%{custom_where: [%{_or: [%{}, %{}]}]}, 1, nil) -
               limits.list_complexity(%{}, 1, nil) == 2 * 5
    end

    test "the documented boundary: 5 fields on a default page fit, a sixth does not" do
      query = """
      query ($f: JsonString) {
        publishedPosts(customFilter: $f) { results { title tags { name } } }
      }
      """

      capped = fn filter ->
        Absinthe.run(
          query,
          @schema,
          [variables: %{"f" => Jason.encode!(filter)}, context: %{actor: nil}] ++
            KilnCMSWeb.GraphqlLimits.options()
        )
      end

      five = %{
        "title_text" => %{"not_eq" => "z"},
        "count" => %{"gte" => 0},
        "price" => %{"gte" => 0},
        "on" => %{"gte" => "2000-01-01"},
        "at" => %{"gte" => "2000-01-01T00:00:00Z"}
      }

      assert {:ok, %{data: %{"publishedPosts" => _}} = ok} = capped.(five)
      refute ok[:errors]

      six = Map.put(five, "_or", [%{"featured" => true}])
      assert {:ok, %{errors: [_ | _] = errors} = result} = capped.(six)
      refute Map.has_key?(result, :data)
      assert Enum.any?(errors, &(&1.message =~ "complexity")), inspect(errors)
    end

    test "a nested list's conditions are paid once per parent row" do
      query = fn limit ->
        """
        query ($f: JsonString) {
          publishedPosts#{limit} { results { title relatedPosts(customFilter: $f) { id } } }
        }
        """
      end

      capped = fn limit ->
        Absinthe.run(
          query.(limit),
          @schema,
          [variables: %{"f" => ~s({"count": 1})}, context: %{actor: nil}] ++
            KilnCMSWeb.GraphqlLimits.options()
        )
      end

      # 25 × (1 + (5 × 1 + 5) + 1) = 300 on the default page; 10 rows is 120.
      assert {:ok, %{errors: [_ | _] = errors}} = capped.("")
      assert Enum.any?(errors, &(&1.message =~ "complexity")), inspect(errors)
      assert {:ok, %{data: %{"publishedPosts" => _}} = ok} = capped.("(limit: 10)")
      refute ok[:errors]
    end

    test "the endpoint's cap refuses a wide group on a nested relationship list" do
      query = """
      query ($f: JsonString) {
        publishedPosts(limit: 1) { results { relatedPosts(limit: 1, customFilter: $f) { id } } }
      }
      """

      capped = fn filter ->
        Absinthe.run(
          query,
          @schema,
          [variables: %{"f" => Jason.encode!(filter)}, context: %{actor: nil}] ++
            KilnCMSWeb.GraphqlLimits.options()
        )
      end

      assert {:ok, %{data: %{"publishedPosts" => _}}} = capped.(%{"count" => 1})

      wide = %{"_or" => List.duplicate(%{"count" => 1}, 50)}
      assert {:ok, %{errors: [_ | _] = errors} = result} = capped.(wide)
      refute Map.has_key?(result, :data)
      assert Enum.any?(errors, &(&1.message =~ "complexity")), inspect(errors)
    end
  end

  describe "boolean groups (#2445)" do
    defp cond_count(n), do: %{"name" => "count", "int" => %{"eq" => n}}

    test "_or matches either, _and both, _not the rest", %{apple: a, pear: p, plum: l, bare: b} do
      assert ids!([%{"_or" => [cond_count(1), cond_count(10)]}]) == sorted([a, l])

      assert ids!([
               %{
                 "_and" => [cond_count(5), %{"name" => "featured", "boolean" => %{"eq" => false}}]
               }
             ]) == sorted([p])

      # A row without the field is not "count = 1" either, so _not keeps it.
      assert ids!([%{"_not" => cond_count(1)}]) == sorted([p, l, b])
    end

    test "groups nest and sit beside plain conditions", %{apple: a, pear: p} do
      where = [
        %{"name" => "price", "float" => %{"lt" => 10.5}},
        %{
          "_or" => [
            %{"_not" => %{"_or" => [cond_count(5), cond_count(10)]}},
            %{"_and" => [cond_count(5), %{"name" => "price", "float" => %{"gt" => 9}}]}
          ]
        }
      ]

      assert ids!(where) == sorted([a, p])
    end

    test "agrees with customFilter's groups", %{apple: a, pear: p, plum: l, bare: b} do
      typed = ids!([%{"_or" => [cond_count(1), %{"_not" => cond_count(5)}]}])

      filter =
        filter_ids!(%{
          "_or" => [%{"count" => %{"eq" => 1}}, %{"_not" => %{"count" => %{"eq" => 5}}}]
        })

      assert typed == filter
      assert typed == sorted([a, l, b])
      refute p.id in typed
    end

    test "private fields answer as an unknown field inside a group, for every actor" do
      private = %{"name" => "secret", "string" => %{"eq" => "classified"}}
      where = [%{"_or" => [cond_count(1), %{"_not" => private}]}]

      for actor <- [nil, user(:viewer)] do
        assert error!(where, actor) == error!([private], actor)
      end

      assert is_list(ids!(where, user(:admin)))
    end

    test "a wrong kind inside a group is refused as outside one" do
      assert error!([%{"_or" => [%{"name" => "count", "string" => %{"eq" => "1"}}]}]) =~
               "int field"
    end

    test "a group takes nothing beside it, and a condition one group" do
      assert error!([%{"_or" => [cond_count(1)], "name" => "count"}]) =~ "cannot be combined"

      assert error!([%{"_or" => [cond_count(1)], "_and" => [cond_count(1)]}]) =~
               "takes one of _or, _and, _not"
    end

    test "a condition with neither a name nor a group is refused by the read" do
      assert error!([%{}]) =~ "needs a name"
      assert error!([%{"string" => %{"eq" => "x"}}]) =~ "needs a name"
    end

    test "string-keyed and position-keyed groups work, as MCP and JSON:API send them", %{
      apple: a,
      plum: l
    } do
      query =
        KilnCMS.CMS.Post
        |> Ash.Query.for_read(:published, %{
          custom_where: [%{"_or" => %{"1" => cond_count(10), "0" => cond_count(1)}}]
        })

      assert query.valid?
      assert query |> Ash.read!(authorize?: false) |> sorted() == sorted([a, l])
    end

    test "an empty group is refused" do
      assert error!([%{"_or" => []}]) =~ "non-empty list"
      assert error!([%{"_and" => []}]) =~ "non-empty list"
    end

    test "nests at most as deep as customFilter's groups" do
      deep = fn levels ->
        Enum.reduce(1..levels, cond_count(1), fn _, inner -> %{"_not" => inner} end)
      end

      assert is_list(ids!([deep.(4)]))
      assert error!([deep.(5)]) =~ "nest at most 4 deep"
    end

    test "holds at most as many members as customFilter's groups" do
      max = 50
      members = fn n -> %{"_or" => List.duplicate(cond_count(1), n)} end

      assert is_list(ids!([members.(max)]))
      assert error!([members.(max + 1)]) =~ "at most #{max} conditions in all"
    end

    test "each leaf in a group is priced" do
      none = KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{}, 3, nil)

      group = %{_or: [%{name: "a"}, %{_not: %{name: "b"}}]}

      priced = KilnCMSWeb.GraphqlLimits.custom_where_complexity(%{custom_where: [group]}, 3, nil)
      assert priced - none == 2 * 5
    end

    test "the schema names the group fields" do
      assert {:ok, %{data: %{"__type" => %{"inputFields" => fields}}}} =
               Absinthe.run(
                 ~s|{ __type(name: "CustomFieldCondition") { inputFields { name } } }|,
                 @schema
               )

      names = Enum.map(fields, & &1["name"])
      assert Enum.all?(~w(_or _and _not), &(&1 in names)), inspect(names)
    end
  end

  describe "the schema" do
    test "every query that takes customFilter takes customWhere" do
      {:ok, %{data: data}} =
        Absinthe.run(
          "{ __schema { queryType { fields { name args { name } } } } }",
          @schema
        )

      with_filter =
        for %{"name" => name, "args" => args} <- data["__schema"]["queryType"]["fields"],
            Enum.any?(args, &(&1["name"] == "customFilter")),
            do: {name, Enum.any?(args, &(&1["name"] == "customWhere"))}

      assert with_filter != []
      assert Enum.all?(with_filter, &elem(&1, 1)), inspect(with_filter)
    end
  end
end
