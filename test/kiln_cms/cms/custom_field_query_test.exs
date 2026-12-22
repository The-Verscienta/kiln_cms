defmodule KilnCMS.CMS.CustomFieldQueryTest do
  @moduledoc """
  Filtering and sorting by admin-defined custom fields
  (`Preparations.CustomFieldQuery`): the `custom_filter`/`custom_sort` read
  arguments over the `custom_fields` JSONB map, typed per the FieldDefinition
  registry.

  Field names are unique per test, so predicates on them only ever match
  records seeded here (shared-sandbox safety) — except `null: true`, which
  matches records *lacking* the key and is asserted via membership only.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "cfq-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp define!(attrs, actor) do
    CMS.create_field_definition!(
      Map.merge(%{content_type: :page, label: "Field"}, attrs),
      actor: actor
    )
  end

  defp field_name(base), do: "#{base}#{System.unique_integer([:positive])}"

  defp slug, do: "cfq-#{System.unique_integer([:positive])}"

  defp page!(fields, actor) do
    CMS.create_page!(%{title: "P", slug: slug(), custom_fields: fields}, actor: actor)
  end

  # A value written past the content actions, as an older release left it.
  defp store!(page, name, value) do
    KilnCMS.Repo.query!(
      "UPDATE pages SET custom_fields = jsonb_set(custom_fields, ARRAY[$1::text], $2) WHERE id = $3",
      [name, value, Ecto.UUID.dump!(page.id)]
    )
  end

  defp list_ids!(inputs, actor) do
    inputs |> CMS.list_pages!(actor: actor) |> Enum.map(& &1.id)
  end

  defp assert_invalid(inputs, actor, expected_message) do
    assert {:error, %Ash.Error.Invalid{} = error} = CMS.list_pages(inputs, actor: actor)
    assert Exception.message(error) =~ expected_message
  end

  describe "custom_filter on compiled types" do
    test "integer comparisons are numeric, not lexical" do
      admin = admin()
      price = field_name("price")
      define!(%{name: price, field_type: :integer}, admin)

      # Lexically "9" > "10"; numerically it isn't — the cast is the test.
      _nine = page!(%{price => 9}, admin)
      _ten = page!(%{price => 10}, admin)
      thirty = page!(%{price => 30}, admin)

      assert list_ids!(%{custom_filter: %{price => %{"gt" => "10"}}}, admin) == [thirty.id]
    end

    test "a bare value means equality; in matches any of a list" do
      admin = admin()
      color = field_name("color")
      define!(%{name: color, field_type: :string}, admin)

      red = page!(%{color => "red"}, admin)
      blue = page!(%{color => "blue"}, admin)
      _green = page!(%{color => "green"}, admin)

      assert list_ids!(%{custom_filter: %{color => "red"}}, admin) == [red.id]

      assert %{custom_filter: %{color => %{"in" => ["red", "blue"]}}}
             |> list_ids!(admin)
             |> Enum.sort() == Enum.sort([red.id, blue.id])
    end

    test "a media gallery matches by containment" do
      admin = admin()
      shots = field_name("shots")
      define!(%{name: shots, field_type: :media, multiple: true}, admin)

      [a, b, c] =
        for n <- 1..3 do
          Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
            filename: "cfq-#{n}-#{System.unique_integer([:positive])}.png",
            url: "/uploads/cfq.png"
          })
        end

      ab = page!(%{shots => [a.id, b.id]}, admin)
      bc = page!(%{shots => [b.id, c.id]}, admin)

      assert list_ids!(%{custom_filter: %{shots => a.id}}, admin) == [ab.id]

      assert %{custom_filter: %{shots => b.id}} |> list_ids!(admin) |> Enum.sort() ==
               Enum.sort([ab.id, bc.id])

      assert %{custom_filter: %{shots => %{"in" => [a.id, c.id]}}}
             |> list_ids!(admin)
             |> Enum.sort() == Enum.sort([ab.id, bc.id])

      assert %{custom_filter: %{shots => %{"not_eq" => c.id, "null" => false}}}
             |> list_ids!(admin) == [ab.id]
    end

    test "ilike matches text fields case-insensitively" do
      admin = admin()
      subtitle = field_name("subtitle")
      define!(%{name: subtitle, field_type: :string}, admin)

      match = page!(%{subtitle => "Sweet Bread Guide"}, admin)
      _other = page!(%{subtitle => "Bitter Lemon"}, admin)

      assert list_ids!(%{custom_filter: %{subtitle => %{"ilike" => "%bread%"}}}, admin) ==
               [match.id]
    end

    test "boolean and date values cast to their declared types" do
      admin = admin()
      organic = field_name("organic")
      harvested = field_name("harvested")
      define!(%{name: organic, field_type: :boolean}, admin)
      define!(%{name: harvested, field_type: :date}, admin)

      yes = page!(%{organic => true, harvested => "2026-05-01"}, admin)
      _no = page!(%{organic => false, harvested => "2026-03-01"}, admin)

      assert list_ids!(%{custom_filter: %{organic => "true"}}, admin) == [yes.id]

      assert list_ids!(%{custom_filter: %{harvested => %{"gte" => "2026-04-01"}}}, admin) ==
               [yes.id]
    end

    test "null tests key presence" do
      admin = admin()
      rare = field_name("rare")
      define!(%{name: rare, field_type: :string}, admin)

      set = page!(%{rare => "yes"}, admin)
      unset = page!(%{}, admin)

      with_value = list_ids!(%{custom_filter: %{rare => %{"null" => "false"}}}, admin)
      assert with_value == [set.id]

      # Every record without the key matches null: true, including ones from
      # concurrent tests — membership only.
      without_value = list_ids!(%{custom_filter: %{rare => %{"null" => "true"}}}, admin)
      assert unset.id in without_value
      refute set.id in without_value
    end

    test "media/reference fields match on the snapshot id, equality-shaped only" do
      admin = admin()
      related = field_name("related")
      define!(%{name: related, field_type: :reference, target_type: "page"}, admin)

      target = page!(%{}, admin)
      linked = page!(%{related => target.id}, admin)
      _unlinked = page!(%{}, admin)

      assert list_ids!(%{custom_filter: %{related => target.id}}, admin) == [linked.id]

      assert_invalid(
        %{custom_filter: %{related => %{"gt" => target.id}}},
        admin,
        "only supports eq/not_eq/in/null"
      )
    end

    # #3355: the stored id is in lower case; a query may name it in upper case.
    test "a reference id in upper case finds the record, single and listed" do
      admin = admin()
      single = field_name("hero")
      list = field_name("related")
      define!(%{name: single, field_type: :reference, target_type: "page"}, admin)

      define!(
        %{name: list, field_type: :reference, target_type: "page", multiple: true},
        admin
      )

      target = page!(%{}, admin)
      linked = page!(%{single => target.id, list => [target.id]}, admin)
      other = page!(%{single => page!(%{}, admin).id}, admin)
      upper = String.upcase(target.id)

      for name <- [single, list] do
        assert list_ids!(%{custom_filter: %{name => upper}}, admin) == [linked.id]
        assert list_ids!(%{custom_filter: %{name => %{"in" => [upper]}}}, admin) == [linked.id]
      end

      not_eq = list_ids!(%{custom_filter: %{single => %{"not_eq" => upper}}}, admin)
      assert other.id in not_eq
      refute linked.id in not_eq

      list_not_eq = list_ids!(%{custom_filter: %{list => %{"not_eq" => upper}}}, admin)
      refute linked.id in list_not_eq
    end

    # #3627: a row written around the write path (a seed, raw SQL, a restored
    # backup) may store the id in upper case; a query in either case finds it.
    test "a reference id stored in upper case is found, single and listed" do
      admin = admin()
      single = field_name("hero")
      list = field_name("related")
      define!(%{name: single, field_type: :reference, target_type: "page"}, admin)

      define!(
        %{name: list, field_type: :reference, target_type: "page", multiple: true},
        admin
      )

      target = page!(%{}, admin)
      linked = page!(%{single => target.id, list => [target.id]}, admin)
      other = page!(%{single => page!(%{}, admin).id}, admin)
      upcase_stored_ids!(linked, [[single, "id"], [list, "0", "id"]])

      for query <- [target.id, String.upcase(target.id)], name <- [single, list] do
        assert list_ids!(%{custom_filter: %{name => query}}, admin) == [linked.id]
        assert list_ids!(%{custom_filter: %{name => %{"in" => [query]}}}, admin) == [linked.id]

        not_eq = list_ids!(%{custom_filter: %{name => %{"not_eq" => query}}}, admin)
        refute linked.id in not_eq
      end

      assert other.id in list_ids!(%{custom_filter: %{single => %{"not_eq" => target.id}}}, admin)
    end
  end

  # Rewrites the stored snapshot ids at `paths` (each a path into
  # `custom_fields` that ends at an `"id"`) on `page` in upper case, around the
  # write path, which stores lower case.
  defp upcase_stored_ids!(page, paths) do
    for path <- paths do
      KilnCMS.Repo.query!(
        """
        UPDATE pages
        SET custom_fields = jsonb_set(custom_fields, $1::text[], to_jsonb(upper(custom_fields #>> $1::text[])))
        WHERE id = $2
        RETURNING custom_fields #>> $1::text[]
        """,
        [path, Ecto.UUID.dump!(page.id)]
      )
      |> then(fn %{rows: [[stored]]} -> assert stored =~ ~r/\A[^a-z]+\z/ end)
    end
  end

  describe "custom_sort on compiled types" do
    test "sorts numerically by a typed field, ascending and descending" do
      admin = admin()
      price = field_name("price")
      define!(%{name: price, field_type: :integer}, admin)

      nine = page!(%{price => 9}, admin)
      ten = page!(%{price => 10}, admin)
      thirty = page!(%{price => 30}, admin)

      # The null: false predicate scopes the list to this test's rows.
      scope = %{custom_filter: %{price => %{"null" => "false"}}}

      assert list_ids!(Map.put(scope, :custom_sort, price), admin) ==
               [nine.id, ten.id, thirty.id]

      assert list_ids!(Map.put(scope, :custom_sort, "-#{price}"), admin) ==
               [thirty.id, ten.id, nine.id]
    end

    test "a multiple media/reference field is not sortable" do
      admin = admin()
      related = field_name("related")

      define!(
        %{name: related, field_type: :reference, target_type: "page", multiple: true},
        admin
      )

      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.list_pages(%{custom_sort: related}, actor: admin)

      assert Exception.message(error) =~ "is not sortable"
    end
  end

  describe "validation errors" do
    test "rejects unknown field names, unknown operators and uncastable values" do
      admin = admin()
      price = field_name("price")
      define!(%{name: price, field_type: :integer}, admin)

      assert_invalid(
        %{custom_filter: %{field_name("ghost") => "x"}},
        admin,
        "unknown custom field"
      )

      assert_invalid(
        %{custom_filter: %{price => %{"between" => "1"}}},
        admin,
        "unknown operator"
      )

      assert_invalid(
        %{custom_filter: %{price => %{"gt" => "not-a-number"}}},
        admin,
        "invalid integer value"
      )

      assert_invalid(
        %{custom_filter: %{price => %{"ilike" => "%x%"}}},
        admin,
        "only supported on text-like custom fields"
      )
    end
  end

  # #2739: an operand of a shape no operator takes — an object from
  # `custom_filter[x][op][y]=1` or JSON, a list beside anything but `in` — is
  # the argument's 400, never a raise out of `to_string/1` (a 500).
  describe "operand shapes" do
    defp shape_error(filter, admin) do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.InvalidArgument{} = error]}} =
               CMS.list_pages(%{custom_filter: filter}, actor: admin)

      assert error.field == :custom_filter
      error.message
    end

    defp media_item! do
      Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
        filename: "cfq-shape-#{System.unique_integer([:positive])}.png",
        url: "/uploads/cfq.png"
      })
    end

    test "an object operand on a scalar field is refused for every operator" do
      admin = admin()
      name = field_name("subtitle")
      define!(%{name: name, field_type: :string}, admin)

      for op <- ~w(eq not_eq gt ilike contains starts_with) do
        assert shape_error(%{name => %{op => %{"x" => "1"}}}, admin) ==
                 ~s(#{op} on custom field "#{name}" takes a value, not a nested filter)
      end
    end

    test "a list operand beside one-value operators is refused, not joined" do
      admin = admin()
      name = field_name("subtitle")
      define!(%{name: name, field_type: :string}, admin)

      for operand <- [[%{}], ["a"]], op <- ~w(ilike eq not_eq gte) do
        assert shape_error(%{name => %{op => operand}}, admin) ==
                 ~s(#{op} on custom field "#{name}" takes one value, not a list)
      end

      assert shape_error(%{name => %{"in" => [%{"x" => 1}]}}, admin) ==
               ~s(in on custom field "#{name}" takes a value, not a nested filter)
    end

    test "a media or reference field refuses an object or a list where it takes an id" do
      admin = admin()
      cover = field_name("cover")
      shots = field_name("shots")
      refs = field_name("refs")
      define!(%{name: cover, field_type: :media}, admin)
      define!(%{name: shots, field_type: :media, multiple: true}, admin)
      define!(%{name: refs, field_type: :reference, target_type: "page"}, admin)

      assert shape_error(%{cover => %{"not_eq" => [%{}]}}, admin) =~ "takes one value, not a list"

      assert shape_error(%{cover => %{"eq" => ["a", "b"]}}, admin) =~
               "takes one value, not a list"

      assert shape_error(%{shots => %{"eq" => [%{}]}}, admin) =~ "takes one value, not a list"
      assert shape_error(%{shots => %{"not_eq" => %{"id" => "x"}}}, admin) =~ "nested filter"
      assert shape_error(%{refs => %{"in" => [%{}]}}, admin) =~ "nested filter"

      # A bare id still matches, alone or in a list for `in`.
      item = media_item!()
      page = page!(%{shots => [item.id]}, admin)
      assert list_ids!(%{custom_filter: %{shots => %{"in" => [item.id]}}}, admin) == [page.id]
      assert list_ids!(%{custom_filter: %{shots => item.id}}, admin) == [page.id]
    end

    test "a number or a boolean is still read as its text by ilike and eq" do
      admin = admin()
      name = field_name("code")
      define!(%{name: name, field_type: :string}, admin)

      forty_two = page!(%{name => "42"}, admin)
      yes = page!(%{name => "true"}, admin)

      assert list_ids!(%{custom_filter: %{name => %{"ilike" => 42}}}, admin) == [forty_two.id]
      assert list_ids!(%{custom_filter: %{name => %{"eq" => 42}}}, admin) == [forty_two.id]
      assert list_ids!(%{custom_filter: %{name => true}}, admin) == [yes.id]
    end

    test "nil is not a pattern, and null takes true or false, not a list" do
      admin = admin()
      name = field_name("subtitle")
      define!(%{name: name, field_type: :string}, admin)

      assert shape_error(%{name => %{"ilike" => nil}}, admin) ==
               ~s(invalid value for custom field "#{name}")

      assert shape_error(%{name => %{"null" => ["true"]}}, admin) ==
               ~s(null for custom field "#{name}" must be true or false)
    end
  end

  # #2677: a write tidies what it stores (a color's case, an email's domain, a
  # phone number's spacing, a time's padding, a slug, a select's label), so an
  # equality operand is matched both as sent and as a write would have stored
  # it. Range operators and text matching take the operand as sent.
  describe "operands are tidied as the write tidied the value" do
    defp ids_for(filter, admin),
      do: %{custom_filter: filter} |> list_ids!(admin) |> Enum.sort()

    defp store_raw!(page, name, value) do
      KilnCMS.Repo.query!(
        "UPDATE pages SET custom_fields = jsonb_set(custom_fields, ARRAY[$2::text], $3::text::jsonb) WHERE id = $1",
        [Ecto.UUID.dump!(page.id), name, Jason.encode!(value)]
      )
    end

    test "eq, not_eq and in find what the write stored, for each tidying type" do
      admin = admin()

      for {type, extra, written, operand} <- [
            {:color, %{}, "#FFF", "#FFF"},
            {:email, %{}, "a@Example.com", "a@Example.com"},
            {:telephone, %{}, "+442079460958", "+44 20 7946 0958"},
            {:time, %{}, "09:30", "9:30"},
            {:slug, %{}, "hello-world", "Hello World"},
            {:url, %{}, "https://x.example", " https://x.example "},
            {:string, %{}, "plain", "  plain "},
            {:select, %{options: ["ny"], option_labels: %{"ny" => "New York"}}, "ny", "New York"}
          ] do
        name = field_name("tidy")
        define!(Map.merge(%{name: name, field_type: type}, extra), admin)
        match = page!(%{name => written}, admin)
        # Another value, stored as is: `not_eq` keeps it.
        other = page!(%{name => written}, admin)
        store_raw!(other, name, "zz")

        assert {type, ids_for(%{name => operand}, admin)} == {type, [match.id]}

        assert {type, ids_for(%{name => %{"in" => ["nothing", operand]}}, admin)} ==
                 {type, [match.id]}

        assert {type, ids_for(%{name => %{"not_eq" => operand, "null" => false}}, admin)} ==
                 {type, [other.id]}
      end
    end

    test "customWhere's string condition tidies its operand the same way" do
      admin = admin()
      name = field_name("accent")
      define!(%{name: name, field_type: :color}, admin)
      match = page!(%{name => "#ffffff"}, admin)

      assert %{custom_where: [%{name: name, string: %{eq: "#FFF"}}]} |> list_ids!(admin) ==
               [match.id]

      assert %{custom_where: [%{name: name, string: %{in: ["#FFF"]}}]} |> list_ids!(admin) ==
               [match.id]
    end

    test "a value stored before a retype is still found by its own spelling" do
      admin = admin()

      for {type, raw, canonical} <- [
            {:color, "#FFF", "#ffffff"},
            {:email, "a@Example.com", "a@example.com"}
          ] do
        name = field_name("retyped")
        definition = define!(%{name: name, field_type: :string}, admin)
        before = page!(%{name => raw}, admin)

        CMS.update_field_definition!(definition, %{field_type: type, rewrite_at_most: 1},
          actor: admin
        )

        # A retype converts the value (#3881). One that ran before it did not.
        store!(before, name, raw)
        since = page!(%{name => raw}, admin)

        assert CMS.get_page!(before.id, actor: admin).custom_fields[name] == raw
        assert since.custom_fields[name] == canonical

        assert {type, ids_for(%{name => raw}, admin)} == {type, Enum.sort([before.id, since.id])}
        assert {type, ids_for(%{name => canonical}, admin)} == {type, [since.id]}

        assert {type, ids_for(%{name => %{"in" => [raw]}}, admin)} ==
                 {type, Enum.sort([before.id, since.id])}

        assert {type, ids_for(%{name => %{"not_eq" => raw}}, admin)} == {type, []}
      end
    end

    test "a select is matched by the option's value and by its label as stored" do
      admin = admin()
      name = field_name("city")
      definition = define!(%{name: name, field_type: :string}, admin)
      typed_label = page!(%{name => "New York"}, admin)

      CMS.update_field_definition!(
        definition,
        %{
          field_type: :select,
          options: ["ny"],
          option_labels: %{"ny" => "New York"},
          rewrite_at_most: 1
        },
        actor: admin
      )

      # A retype stores the option (#3881). One that ran before it kept the label.
      store!(typed_label, name, "New York")

      by_value = page!(%{name => "ny"}, admin)

      assert ids_for(%{name => "New York"}, admin) == Enum.sort([typed_label.id, by_value.id])
      assert ids_for(%{name => "ny"}, admin) == [by_value.id]
    end

    test "an operand the field could never hold matches nothing, it is not a 400" do
      admin = admin()

      for type <- [:email, :telephone, :slug, :color, :time] do
        name = field_name("never")
        define!(%{name: name, field_type: type}, admin)

        assert {type, ids_for(%{name => "not a value of this type!"}, admin)} == {type, []}
        assert {type, ids_for(%{name => String.duplicate("a", 100_000)}, admin)} == {type, []}
      end
    end

    test "text matching takes its pattern as sent" do
      admin = admin()
      name = field_name("handle")
      define!(%{name: name, field_type: :slug}, admin)
      match = page!(%{name => "Hello World"}, admin)

      assert ids_for(%{name => "Hello World"}, admin) == [match.id]
      assert ids_for(%{name => %{"ilike" => "Hello World"}}, admin) == []
      assert ids_for(%{name => %{"contains" => "Hello World"}}, admin) == []
      assert ids_for(%{name => %{"ilike" => "hello-%"}}, admin) == [match.id]
    end

    # A time's tidy drops its seconds, so tidying a range operand would move it.
    test "range operators take the operand as sent" do
      admin = admin()
      name = field_name("opens")
      define!(%{name: name, field_type: :time}, admin)
      match = page!(%{name => "09:30"}, admin)

      assert ids_for(%{name => %{"lt" => "09:30:15"}}, admin) == [match.id]
      assert ids_for(%{name => %{"gte" => "09:30:15"}}, admin) == []
    end
  end

  describe "the entry tier (dynamic types)" do
    defp define_type!(actor) do
      CMS.create_type_definition!(
        %{name: "cfqdyn#{System.unique_integer([:positive])}", label: "Dyn"},
        actor: actor
      )
    end

    defp entry_field!(type, attrs, actor) do
      CMS.create_field_definition!(
        Map.merge(%{type_definition_id: type.id, label: "Field"}, attrs),
        actor: actor
      )
    end

    defp entry!(type, fields, actor) do
      KilnCMS.CMS.ContentTypes.create!(
        type.name,
        %{title: "E", slug: slug(), custom_fields: fields},
        actor: actor
      )
    end

    test "resolves definitions through the query's type scope" do
      admin = admin()
      rating = field_name("rating")

      recipes = define_type!(admin)
      guides = define_type!(admin)
      entry_field!(recipes, %{name: rating, field_type: :integer}, admin)
      entry_field!(guides, %{name: rating, field_type: :string}, admin)

      _low = entry!(recipes, %{rating => 2}, admin)
      high = entry!(recipes, %{rating => 5}, admin)
      _guide = entry!(guides, %{rating => "excellent"}, admin)

      by_name =
        CMS.list_entries!(
          %{custom_filter: %{rating => %{"gt" => "3"}}},
          query: [filter: [type_name: recipes.name]],
          actor: admin
        )

      assert Enum.map(by_name, & &1.id) == [high.id]

      by_id =
        CMS.list_entries!(
          %{custom_filter: %{rating => %{"gt" => "3"}}},
          query: [filter: [type_definition_id: recipes.id]],
          actor: admin
        )

      assert Enum.map(by_id, & &1.id) == [high.id]
    end

    test "unscoped queries work when owners agree on the type, else reject" do
      admin = admin()
      featured = field_name("featured")
      rating = field_name("rating")

      recipes = define_type!(admin)
      guides = define_type!(admin)
      entry_field!(recipes, %{name: featured, field_type: :boolean}, admin)
      entry_field!(guides, %{name: featured, field_type: :boolean}, admin)
      entry_field!(recipes, %{name: rating, field_type: :integer}, admin)
      entry_field!(guides, %{name: rating, field_type: :string}, admin)

      starred_recipe = entry!(recipes, %{featured => true, rating => 4}, admin)
      starred_guide = entry!(guides, %{featured => true, rating => "good"}, admin)
      _plain = entry!(recipes, %{featured => false, rating => 1}, admin)

      # Same type under every owner: the unscoped filter spans dynamic types.
      featured_ids =
        CMS.list_entries!(%{custom_filter: %{featured => "true"}}, actor: admin)
        |> Enum.map(& &1.id)
        |> Enum.sort()

      assert featured_ids == Enum.sort([starred_recipe.id, starred_guide.id])

      # Divergent types: refuse to guess which cast applies.
      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.list_entries(%{custom_filter: %{rating => %{"gt" => "3"}}}, actor: admin)

      assert Exception.message(error) =~ "different type per content type"
    end
  end

  describe "is_nil operator" do
    test "is a synonym of null, on a field and on a link field" do
      admin = admin()
      rare = field_name("rare")
      define!(%{name: rare, field_type: :string}, admin)

      with_value = page!(%{rare => "x"}, admin)
      without_value = page!(%{}, admin)

      present = list_ids!(%{custom_filter: %{rare => %{"is_nil" => "false"}}}, admin)
      assert with_value.id in present
      refute without_value.id in present

      absent = list_ids!(%{custom_filter: %{rare => %{"is_nil" => "true"}}}, admin)
      assert without_value.id in absent
      refute with_value.id in absent

      assert_invalid(
        %{custom_filter: %{rare => %{"is_nil" => "maybe"}}},
        admin,
        "must be true or false"
      )
    end
  end

  describe "custom_sort on keyset-paginated reads" do
    defp keyset_walk(read, admin, limit) do
      Stream.unfold(nil, fn
        :done ->
          nil

        cursor ->
          page_opts = [limit: limit] ++ if(cursor, do: [after: cursor], else: [])
          page = read.(page_opts, admin)

          case page.results do
            [] ->
              nil

            results ->
              {Enum.map(results, & &1.id),
               if(page.more?, do: List.last(results).__metadata__.keyset, else: :done)}
          end
      end)
      |> Enum.to_list()
    end

    test "page 2 continues a custom sort on :read and :published" do
      admin = admin()
      price = field_name("price")
      define!(%{name: price, field_type: :integer}, admin)

      published =
        for p <- [40, 10, 30, 20, 50] do
          page = page!(%{price => p}, admin)
          {p, CMS.publish_page!(page, %{}, actor: admin)}
        end

      expected = published |> Enum.sort() |> Enum.map(fn {_, page} -> page.id end)
      inputs = %{custom_filter: %{price => %{"null" => "false"}}, custom_sort: price}

      assert keyset_walk(&CMS.list_pages!(inputs, page: &1, actor: &2), admin, 2)
             |> List.flatten() == expected

      assert keyset_walk(&CMS.list_published_pages!(inputs, page: &1, actor: &2), admin, 2)
             |> List.flatten() == expected
    end
  end

  describe "custom_sort on search" do
    test "sorts keyword search results; an explicit sort still wins; relevance is the fallback" do
      admin = admin()
      price = field_name("price")
      define!(%{name: price, field_type: :integer}, admin)
      term = "cfsearch#{System.unique_integer([:positive])}"

      mk = fn title, p ->
        CMS.create_page!(%{title: title, slug: slug(), custom_fields: %{price => p}},
          actor: admin
        )
        |> then(&CMS.publish_page!(&1, %{}, actor: admin))
      end

      # Same title shape, so equal relevance: the default order is newest first.
      pricey = mk.("Aaa #{term}", 30)
      cheap = mk.("Zzz #{term}", 10)
      mid = mk.("Mmm #{term}", 20)

      args = fn extra -> Map.merge(%{locale: "en"}, extra) end
      ids = fn results -> Enum.map(results, & &1.id) end

      for read <- [&CMS.search_pages!/3, &CMS.search_published_pages!/3] do
        assert read.(term, args.(%{}), actor: admin) |> ids.() == [mid.id, cheap.id, pricey.id]

        assert read.(term, args.(%{custom_sort: price}), actor: admin) |> ids.() ==
                 [cheap.id, mid.id, pricey.id]

        assert read.(term, args.(%{custom_sort: "-#{price}"}), actor: admin) |> ids.() ==
                 [pricey.id, mid.id, cheap.id]

        # explicit sort > custom_sort
        assert read.(term, args.(%{custom_sort: price}),
                 actor: admin,
                 query: [sort: [title: :asc]]
               )
               |> ids.() == [pricey.id, mid.id, cheap.id]
      end

      # Keyset page 2 with a jsonb sort key on a search action.
      first =
        CMS.search_pages!(term, args.(%{custom_sort: price}), actor: admin, page: [limit: 2])

      assert ids.(first.results) == [cheap.id, mid.id]
      cursor = List.last(first.results).__metadata__.keyset

      second =
        CMS.search_pages!(term, args.(%{custom_sort: price}),
          actor: admin,
          page: [limit: 2, after: cursor]
        )

      assert ids.(second.results) == [pricey.id]
    end

    test "the internal search legs do not take custom_sort" do
      resource = KilnCMS.CMS.Page

      for leg <- [:search_title, :search_alias, :search_han, :search_compound, :search_any] do
        action = Ash.Resource.Info.action(resource, leg)
        refute Enum.any?(action.arguments, &(&1.name == :custom_sort)), "#{leg} takes custom_sort"
      end

      for action <- [:search, :search_published, :search_semantic, :search_semantic_published] do
        action = Ash.Resource.Info.action(resource, action)
        assert Enum.any?(action.arguments, &(&1.name == :custom_sort))
      end
    end
  end
end
