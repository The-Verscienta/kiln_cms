defmodule KilnCMS.CMS.CustomFilterGroupsTest do
  @moduledoc """
  Boolean groups over custom fields (#2355) — `custom_filter[_or]` / `[_and]` /
  `[_not]` with `_native` for built-in columns — the mixed order that puts a
  custom sort before a built-in one (`_native:` in `custom_sort`, #2356), and the
  sort of a single reference / media field (#2444; a multiple one is refused).
  """
  use KilnCMS.DataCase, async: true

  require Ash.Query

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "cfg-admin-#{System.unique_integer([:positive])}@example.com",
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

  defp name(base), do: "#{base}#{System.unique_integer([:positive])}"

  defp page!(title, fields, actor) do
    CMS.create_page!(
      %{title: title, slug: "cfg-#{System.unique_integer([:positive])}", custom_fields: fields},
      actor: actor
    )
  end

  defp ids(inputs, actor), do: inputs |> CMS.list_pages!(actor: actor) |> Enum.map(& &1.id)

  defp sorted_ids(inputs, actor), do: ids(inputs, actor)

  defp message(inputs, actor) do
    assert {:error, %Ash.Error.Invalid{} = error} = CMS.list_pages(inputs, actor: actor)
    Exception.message(error)
  end

  setup do
    admin = admin()
    price = name("price")
    color = name("color")
    define!(%{name: price, field_type: :integer}, admin)
    define!(%{name: color, field_type: :string}, admin)

    # A tag value ties every row to this test; the filters below scope on it.
    tag = name("grp")
    scope = name("scope")
    define!(%{name: scope, field_type: :string}, admin)

    mk = fn title, p, c ->
      page!(title, %{scope => tag, price => p, color => c}, admin)
    end

    rows = %{
      cheap_red: mk.("Cheap red", 5, "red"),
      cheap_blue: mk.("Cheap blue", 5, "blue"),
      dear_red: mk.("Dear red", 50, "red"),
      dear_blue: mk.("Dear blue", 50, "blue")
    }

    %{admin: admin, price: price, color: color, scope: scope, tag: tag, rows: rows}
  end

  defp scoped(ctx, filter), do: %{custom_filter: Map.merge(%{ctx.scope => ctx.tag}, filter)}

  describe "custom_filter groups" do
    test "_or over two custom fields", ctx do
      %{rows: r, admin: admin} = ctx

      filter = %{"_or" => [%{ctx.price => %{"gt" => "10"}}, %{ctx.color => "blue"}]}

      assert Enum.sort(ids(scoped(ctx, filter), admin)) ==
               Enum.sort([r.dear_red.id, r.dear_blue.id, r.cheap_blue.id])
    end

    test "_and, _not and nesting", ctx do
      %{rows: r, admin: admin} = ctx

      assert ids(
               scoped(ctx, %{"_and" => [%{ctx.price => "50"}, %{ctx.color => "red"}]}),
               admin
             ) == [r.dear_red.id]

      assert Enum.sort(ids(scoped(ctx, %{"_not" => %{ctx.color => "red"}}), admin)) ==
               Enum.sort([r.cheap_blue.id, r.dear_blue.id])

      nested = %{
        "_or" => [
          %{"_and" => [%{ctx.price => "5"}, %{ctx.color => "red"}]},
          %{"_not" => %{"_or" => [%{ctx.price => "5"}, %{ctx.color => "red"}]}}
        ]
      }

      assert Enum.sort(ids(scoped(ctx, nested), admin)) ==
               Enum.sort([r.cheap_red.id, r.dear_blue.id])
    end

    test "a position-keyed map is a list (the query-string spelling)", ctx do
      %{rows: r, admin: admin} = ctx

      filter = %{"_or" => %{"0" => %{ctx.price => "5"}, "1" => %{ctx.color => "never"}}}

      assert Enum.sort(ids(scoped(ctx, filter), admin)) ==
               Enum.sort([r.cheap_red.id, r.cheap_blue.id])
    end

    test "_native mixes built-in columns with custom ones", ctx do
      %{rows: r, admin: admin} = ctx

      filter = %{
        "_or" => [
          %{"_native" => %{"title" => "Dear red"}},
          %{ctx.price => "5", "_native" => %{"title" => "Cheap blue"}}
        ]
      }

      assert Enum.sort(ids(scoped(ctx, filter), admin)) ==
               Enum.sort([r.dear_red.id, r.cheap_blue.id])

      assert ids(scoped(ctx, %{"_native" => %{"title" => "Dear blue"}}), admin) ==
               [r.dear_blue.id]
    end

    test "_native only reaches public built-ins", ctx do
      assert message(scoped(ctx, %{"_native" => %{"no_such_column" => "x"}}), ctx.admin) =~
               "_native"
    end

    test "a custom field named or/and/not is untouched by the group keys", ctx do
      %{admin: admin} = ctx
      field = "or"
      define!(%{name: field, field_type: :string}, admin)
      page = page!("Or page", %{field => "yes"}, admin)

      assert ids(%{custom_filter: %{field => "yes"}}, admin) == [page.id]
    end

    test "shape errors name the problem", ctx do
      assert message(scoped(ctx, %{"_or" => []}), ctx.admin) =~ "non-empty list"
      assert message(scoped(ctx, %{"_or" => "x"}), ctx.admin) =~ "non-empty list"
      assert message(scoped(ctx, %{"_not" => []}), ctx.admin) =~ "_not must hold a condition"
      assert message(scoped(ctx, %{"_native" => "x"}), ctx.admin) =~ "_native must be a map"

      assert message(scoped(ctx, %{"_or" => [%{"ghost#{ctx.price}" => "1"}]}), ctx.admin) =~
               "unknown custom field"
    end

    test "groups are bounded", ctx do
      deep = Enum.reduce(1..6, %{ctx.price => "5"}, fn _, acc -> %{"_not" => acc} end)
      assert message(scoped(ctx, deep), ctx.admin) =~ "nest at most"

      wide = %{"_or" => List.duplicate(%{ctx.price => "5"}, 51)}
      assert message(scoped(ctx, wide), ctx.admin) =~ "at most"
    end

    test "a private field is unknown inside a group, as everywhere", ctx do
      %{admin: admin} = ctx
      secret = name("secret")
      define!(%{name: secret, field_type: :string, private: true}, admin)
      page = page!("Hush", %{secret => "x"}, admin)

      filter = %{custom_filter: %{"_or" => [%{secret => "x"}, %{ctx.color => "red"}]}}

      # Below editor (a delivery read: no actor, authorization off) it is the
      # same answer as for a name that was never defined.
      assert {:error, %Ash.Error.Invalid{} = anon} =
               CMS.list_pages(filter, authorize?: false)

      assert {:error, %Ash.Error.Invalid{} = ghost} =
               CMS.list_pages(
                 %{custom_filter: %{"_or" => [%{(secret <> "z") => "x"}]}},
                 authorize?: false
               )

      assert Exception.message(anon) =~ "unknown custom field"
      assert Exception.message(ghost) =~ "unknown custom field"

      # An admin sees it.
      assert page.id in ids(filter, admin)
    end
  end

  describe "two organisations (#2447)" do
    # The same names, defined differently in each site: `shared` is a public
    # integer in A and a private string in B; `flip` is private in A and public
    # in B; `only_b` exists in B alone. A group read in A must resolve every name
    # against A's definitions, whatever B defined.
    setup %{admin: admin} do
      org_a = KilnCMS.Accounts.default_org_id()
      org_b = KilnCMS.OrgFixtures.org("cfg").id
      shared = name("shared")
      flip = name("flip")
      only_b = name("onlyb")
      tag = name("orgs")
      scope = name("orgscope")

      for {org, defs} <- [
            {org_a,
             [
               %{name: shared, field_type: :integer},
               %{name: flip, field_type: :string, private: true},
               %{name: scope, field_type: :string}
             ]},
            {org_b,
             [
               %{name: shared, field_type: :string, private: true},
               %{name: flip, field_type: :string},
               %{name: only_b, field_type: :string},
               %{name: scope, field_type: :string}
             ]}
          ],
          attrs <- defs do
        CMS.create_field_definition!(Map.merge(%{content_type: :page, label: "Field"}, attrs),
          actor: admin,
          tenant: org
        )
      end

      page = fn org, title, fields ->
        CMS.create_page!(
          %{
            title: title,
            slug: "cfg-#{System.unique_integer([:positive])}",
            custom_fields: Map.put(fields, scope, tag)
          },
          actor: admin,
          tenant: org
        )
      end

      rows = %{
        a_low: page.(org_a, "A low", %{shared => 9, flip => "x"}),
        a_high: page.(org_a, "A high", %{shared => 50, flip => "x"}),
        b_text: page.(org_b, "B text", %{shared => "abc", flip => "x", only_b => "x"})
      }

      %{
        org_a: org_a,
        org_b: org_b,
        shared: shared,
        flip: flip,
        only_b: only_b,
        org_tag: tag,
        org_scope: scope,
        org_rows: rows
      }
    end

    defp in_org(ctx, filter), do: %{custom_filter: Map.put(filter, ctx.org_scope, ctx.org_tag)}

    # A delivery read (no actor, authorization off) and an admin's read.
    defp org_read(ctx, org, filter, :delivery),
      do: CMS.list_pages(in_org(ctx, filter), authorize?: false, tenant: org)

    defp org_read(ctx, org, filter, :admin),
      do: CMS.list_pages(in_org(ctx, filter), actor: ctx.admin, tenant: org)

    defp org_ids!(ctx, org, filter, who) do
      assert {:ok, rows} = org_read(ctx, org, filter, who)
      rows |> Enum.map(& &1.id) |> Enum.sort()
    end

    defp org_error!(ctx, org, filter, who) do
      assert {:error, %Ash.Error.Invalid{} = error} = org_read(ctx, org, filter, who)
      Exception.message(error)
    end

    # Wrap a condition in every kind of group, nested too.
    defp grouped(condition, other) do
      [
        %{"_or" => [condition, other]},
        %{"_and" => [other, condition]},
        %{"_not" => condition},
        %{"_or" => %{"0" => other, "1" => %{"_not" => %{"_and" => [condition]}}}}
      ]
    end

    test "a group in A reads A's type for a name B types differently", ctx do
      %{org_a: a, org_b: b, shared: shared, org_rows: r} = ctx
      never = %{ctx.org_scope => "no-such-tag"}

      # A's `shared` is an integer: compared as a number (a string compare
      # would put "9" above "10"), and "abc" is not one.
      for who <- [:delivery, :admin] do
        assert org_ids!(ctx, a, %{"_or" => [%{shared => %{"gt" => "10"}}, never]}, who) ==
                 [r.a_high.id]

        for filter <- grouped(%{shared => "abc"}, never) do
          assert org_error!(ctx, a, filter, who) =~ shared
          refute org_error!(ctx, a, filter, who) =~ "unknown custom field"
        end
      end

      # B's own admin reads its private string, in a group, under B's type.
      assert org_ids!(ctx, b, %{"_or" => [%{shared => "abc"}, never]}, :admin) == [r.b_text.id]
    end

    test "privacy inside a group is the reading site's", ctx do
      %{org_a: a, org_b: b, shared: shared, flip: flip, org_rows: r} = ctx
      never = %{ctx.org_scope => "no-such-tag"}

      # `flip` is private in A, public in B: a delivery read in A may not name
      # it, though B's would.
      for filter <- grouped(%{flip => "x"}, never) do
        assert org_error!(ctx, a, filter, :delivery) =~ "unknown custom field"
        assert is_list(org_ids!(ctx, b, filter, :delivery))
      end

      # `shared` is public in A, private in B: the reverse.
      for filter <- grouped(%{shared => "9"}, never) do
        assert is_list(org_ids!(ctx, a, filter, :delivery))
        assert org_error!(ctx, b, filter, :delivery) =~ "unknown custom field"
      end

      assert org_ids!(ctx, a, %{"_or" => [%{shared => "9"}, never]}, :delivery) == [r.a_low.id]
      assert org_ids!(ctx, b, %{"_or" => [%{flip => "x"}, never]}, :delivery) == [r.b_text.id]
    end

    test "a name defined only in B is unknown in A, at every depth", ctx do
      %{org_a: a, org_b: b, only_b: only_b, org_rows: r} = ctx
      never = %{ctx.org_scope => "no-such-tag"}

      for who <- [:delivery, :admin], filter <- grouped(%{only_b => "x"}, never) do
        assert org_error!(ctx, a, filter, who) =~ "unknown custom field"
      end

      assert org_ids!(ctx, b, %{"_or" => [%{only_b => "x"}, never]}, :delivery) == [r.b_text.id]
    end

    test "an entry read in A scoped to B's type id never reaches B's fields", ctx do
      %{org_a: a, org_b: b, admin: admin} = ctx
      rank = name("rank")

      type_in = fn org, field_type, value ->
        type =
          CMS.create_type_definition!(
            %{name: name("cfgtype"), label: "T"},
            actor: admin,
            tenant: org
          )

        CMS.create_field_definition!(
          %{type_definition_id: type.id, name: rank, label: "Rank", field_type: field_type},
          actor: admin,
          tenant: org
        )

        entry =
          CMS.create_entry!(
            %{
              title: "E",
              slug: "cfg-#{System.unique_integer([:positive])}",
              type_definition_id: type.id,
              custom_fields: %{rank => value}
            },
            actor: admin,
            tenant: org
          )

        {type, entry}
      end

      # B's `rank` is an integer.
      {b_type, b_entry} = type_in.(b, :integer, 1)

      filter = %{
        custom_filter: %{"_or" => [%{rank => %{"gte" => "1"}}, %{"_not" => %{rank => "2"}}]}
      }

      scoped = fn type_id ->
        Ash.Query.filter(KilnCMS.CMS.Entry, type_definition_id == ^type_id)
      end

      unknown! = fn filter, opts ->
        assert {:error, %Ash.Error.Invalid{} = error} = CMS.list_entries(filter, opts)
        assert Exception.message(error) =~ "unknown custom field"
      end

      # In A the name is defined nowhere: by B's type id, or across every
      # dynamic type. B's own read finds it.
      for opts <- [[actor: admin, tenant: a], [authorize?: false, tenant: a]],
          query <- [scoped.(b_type.id), KilnCMS.CMS.Entry] do
        unknown!.(filter, Keyword.put(opts, :query, query))
      end

      assert [b_entry.id] ==
               filter
               |> CMS.list_entries!(authorize?: false, tenant: b, query: scoped.(b_type.id))
               |> Enum.map(& &1.id)

      # Now A defines `rank` as a string. Under B's integer definition "x"
      # would be a cast error; under A's it matches A's entry.
      {a_type, a_entry} = type_in.(a, :string, "x")

      text = %{
        custom_filter: %{"_or" => [%{rank => "x"}, %{"_not" => %{"_and" => [%{rank => "z"}]}}]}
      }

      for query <- [KilnCMS.CMS.Entry, scoped.(a_type.id)] do
        ids =
          text
          |> CMS.list_entries!(authorize?: false, tenant: a, query: query)
          |> Enum.map(& &1.id)

        assert a_entry.id in ids
        refute b_entry.id in ids
      end

      # Scoped to B's type id, an A read has no definitions at all: unknown,
      # never B's integer (which would fail to cast "x" instead).
      unknown!.(text, authorize?: false, tenant: a, query: scoped.(b_type.id))
    end

    test "a group never returns the other site's rows", ctx do
      %{org_a: a, org_b: b, flip: flip, org_rows: r} = ctx

      # Both sites hold `flip => "x"`; each admin sees only its own.
      filter = %{"_or" => [%{flip => "x"}, %{"_not" => %{flip => "x"}}]}

      assert org_ids!(ctx, a, filter, :admin) == Enum.sort([r.a_low.id, r.a_high.id])
      assert org_ids!(ctx, b, filter, :admin) == [r.b_text.id]
    end
  end

  describe "mixed order (#2356)" do
    test "_native: lets a built-in token follow a custom one", ctx do
      %{rows: r, admin: admin} = ctx

      sort = "#{ctx.price},_native:title"

      assert sorted_ids(scoped(ctx, %{}) |> Map.put(:custom_sort, sort), admin) ==
               [r.cheap_blue.id, r.cheap_red.id, r.dear_blue.id, r.dear_red.id]

      desc = "-#{ctx.price},-_native:title"

      assert sorted_ids(scoped(ctx, %{}) |> Map.put(:custom_sort, desc), admin) ==
               [r.dear_red.id, r.dear_blue.id, r.cheap_red.id, r.cheap_blue.id]
    end

    test "an unknown built-in is refused", ctx do
      assert message(Map.put(scoped(ctx, %{}), :custom_sort, "_native:nope"), ctx.admin) =~
               "cannot sort by"
    end
  end

  describe "reference and media sorts (#2444)" do
    test "a multiple one is refused with the reason", ctx do
      %{admin: admin} = ctx
      ref = name("ref")
      media = name("media")
      define!(%{name: ref, field_type: :reference, target_type: "page", multiple: true}, admin)
      define!(%{name: media, field_type: :media, multiple: true}, admin)

      assert message(%{custom_sort: ref}, admin) =~ "holds a list and is not sortable"
      assert message(%{custom_sort: media}, admin) =~ "holds a list and is not sortable"
    end
  end
end
