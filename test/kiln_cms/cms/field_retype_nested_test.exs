defmodule KilnCMS.CMS.FieldRetypeNestedTest do
  @moduledoc """
  Changing the type of a field inside another one (#3881): a group's sub-field,
  a connection's link field and a sub-field or setting of an item type convert
  where they are, under the rules of a top-level field
  (`field_retype_values_test.exs`).
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.FieldValuesNotSynced
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.OrgFixtures

  @all %{remove_at_most: 1_000, rewrite_at_most: 1_000}

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp slug, do: "frn-#{System.unique_integer([:positive])}"

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "#{uniq("frn")}@example.com",
      hashed_password: "x",
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp field!(ctx, attrs),
    do:
      CMS.create_field_definition!(
        Map.merge(%{label: "Field", field_type: :string}, attrs),
        ctx.opts
      )

  defp top!(ctx, type, attrs \\ %{}) do
    base = %{content_type: :post, name: uniq("field"), field_type: type}
    field!(ctx, Map.merge(base, attrs))
  end

  defp sub!(ctx, parent, name, attrs \\ %{}),
    do: field!(ctx, Map.merge(%{group_of_id: parent.id, name: name}, attrs))

  defp item_type!(ctx, flexible, name),
    do: field!(ctx, %{flex_of_id: flexible.id, name: name, field_type: :group})

  defp post!(ctx, fields),
    do: CMS.create_post!(%{title: "Post", slug: slug(), custom_fields: fields}, ctx.opts)

  defp page!(ctx), do: CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)

  defp retype(ctx, definition, type, attrs \\ %{}),
    do: CMS.update_field_definition(definition, Map.put(attrs, :field_type, type), ctx.opts)

  defp reload(%{id: id, org_id: org}), do: CMS.get_post!(id, authorize?: false, tenant: org)
  defp value(post, definition), do: reload(post).custom_fields[definition.name]
  defp held(post, definition), do: reload(post).working_fields["custom_fields"][definition.name]

  defp type_of(definition),
    do:
      CMS.get_field_definition!(definition.id, authorize?: false, tenant: definition.org_id).field_type

  # Everything the change may touch, as the database holds it.
  defp stored(post) do
    id = Ecto.UUID.dump!(post.id)

    %{rows: rows} =
      KilnCMS.Repo.query!(
        "SELECT custom_fields, working_fields, working_base, lock_version FROM posts WHERE id = $1",
        [id]
      )

    {rows, edges(post)}
  end

  defp edges(post) do
    %{rows: rows} =
      KilnCMS.Repo.query!(
        "SELECT field, target_id, metadata FROM content_links " <>
          "WHERE kind = 'reference' AND source_id = $1 ORDER BY field, position, target_id",
        [Ecto.UUID.dump!(post.id)]
      )

    for [field, target, metadata] <- rows, do: {field, Ecto.UUID.load!(target), metadata}
  end

  defp lost({:error, %{errors: [%FieldValuesWouldBeLost{} = error]}}),
    do: {error.removed, error.rewritten, error.documents, error.trashed}

  # Items without the ids a save gives them.
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)

  defp plain(%{} = map),
    do: map |> Map.delete("_id") |> Map.new(fn {key, value} -> {key, plain(value)} end)

  defp plain(value), do: value

  setup do
    org = OrgFixtures.org("frn")
    admin = user(:admin)
    %{org: org, admin: admin, opts: [actor: admin, tenant: org.id]}
  end

  describe "a group's sub-field" do
    setup ctx do
      box = top!(ctx, :group, %{multiple: true})
      size = sub!(ctx, box, "size")
      sub!(ctx, box, "unit")
      %{box: box, size: size}
    end

    test "converts in every row, or refuses with exact numbers", ctx do
      rows = [
        %{"size" => "5", "unit" => "m"},
        %{"size" => "five", "unit" => "m"},
        %{"size" => "six"},
        %{"unit" => "007"}
      ]

      post = post!(ctx, %{ctx.box.name => rows})
      other = post!(ctx, %{ctx.box.name => [%{"unit" => "m"}]})
      before = {stored(post), stored(other)}

      assert lost(retype(ctx, ctx.size, :integer)) == {2, 0, 1, 0}
      assert lost(retype(ctx, ctx.size, :integer, %{remove_at_most: 1})) == {2, 0, 1, 0}
      assert {stored(post), stored(other)} == before
      assert type_of(ctx.size) == :string

      assert {:ok, _size} = retype(ctx, ctx.size, :integer, %{remove_at_most: 2})

      # The row that held nothing else is gone.
      assert value(post, ctx.box) == [
               %{"size" => 5, "unit" => "m"},
               %{"unit" => "m"},
               %{"unit" => "007"}
             ]

      assert reload(post).lock_version == post.lock_version + 1
      # It holds a row, but no value of the field.
      assert stored(other) == elem(before, 1)
    end

    test "leaves no empty group behind", ctx do
      post = post!(ctx, %{ctx.box.name => [%{"size" => "five"}]})
      assert {:ok, _size} = retype(ctx, ctx.size, :integer, @all)
      refute Map.has_key?(reload(post).custom_fields, ctx.box.name)
    end

    test "converts in a group of one row, under a new name", ctx do
      box = top!(ctx, :group)
      size = sub!(ctx, box, "size")
      post = post!(ctx, %{box.name => %{"size" => "5"}})

      assert {:ok, _size} = retype(ctx, size, :integer, %{name: "width"})
      assert value(post, box) == %{"width" => 5}
    end

    test "counts a value both copies hold once, wherever its row is", ctx do
      live = [%{"size" => "five", "unit" => "a"}, %{"size" => "6", "unit" => "b"}]
      post = ctx |> post!(%{ctx.box.name => live}) |> CMS.publish_post!(%{}, ctx.opts) |> reload()

      draft = Enum.reverse(live) ++ [%{"size" => "seven", "unit" => "c"}]
      fields = %{"custom_fields" => %{ctx.box.name => draft}}
      {:ok, _draft} = CMS.save_post_working_copy(post, %{fields: fields}, ctx.opts)

      assert lost(retype(ctx, ctx.size, :integer)) == {2, 0, 1, 0}
      assert {:ok, _size} = retype(ctx, ctx.size, :integer, %{remove_at_most: 2})

      assert value(post, ctx.box) == [%{"unit" => "a"}, %{"size" => 6, "unit" => "b"}]

      assert held(post, ctx.box) ==
               [%{"size" => 6, "unit" => "b"}, %{"unit" => "a"}, %{"unit" => "c"}]

      assert WorkingCopy.reconcile(reload(post)).conflicts == []
    end

    test "counts a value two rows hold twice", ctx do
      rows = [%{"size" => "five", "unit" => "a"}, %{"size" => "five", "unit" => "b"}]
      post!(ctx, %{ctx.box.name => rows})
      assert lost(retype(ctx, ctx.size, :integer)) == {2, 0, 1, 0}
    end

    test "passes over a group that holds something else", ctx do
      post = post!(ctx, %{ctx.box.name => [%{"size" => "5"}]})
      odd = post!(ctx, %{})

      KilnCMS.Repo.query!("UPDATE posts SET custom_fields = $1 WHERE id = $2", [
        %{ctx.box.name => "text"},
        Ecto.UUID.dump!(odd.id)
      ])

      assert {:ok, _size} = retype(ctx, ctx.size, :integer)
      assert value(post, ctx.box) == [%{"size" => 5}]
      assert value(odd, ctx.box) == "text"
    end

    test "an editor, a viewer, nobody and another site's admin may not, limits or none", ctx do
      post = post!(ctx, %{ctx.box.name => [%{"size" => "five"}]})
      before = stored(post)

      elsewhere = OrgFixtures.org("frn-other")
      neighbour = user(:viewer)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: elsewhere.id,
        user_id: neighbour.id,
        role: :admin
      })

      for actor <- [user(:editor), user(:viewer), nil, neighbour] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.update_field_definition(ctx.size, Map.put(@all, :field_type, :integer),
                   actor: actor,
                   tenant: ctx.org.id
                 )
      end

      assert stored(post) == before
    end

    test "another site's records are not touched", ctx do
      other_org = OrgFixtures.org("frn-other")
      theirs = %{ctx | opts: [actor: ctx.admin, tenant: other_org.id]}
      box = top!(theirs, :group, %{name: ctx.box.name, multiple: true})
      sub!(theirs, box, "size")
      post = post!(theirs, %{box.name => [%{"size" => "five"}]})
      before = stored(post)

      post!(ctx, %{ctx.box.name => [%{"size" => "five"}]})
      assert lost(retype(ctx, ctx.size, :integer)) == {1, 0, 1, 0}
      assert {:ok, _size} = retype(ctx, ctx.size, :integer, @all)
      assert stored(post) == before
    end
  end

  describe "a link field" do
    setup ctx do
      refs = top!(ctx, :reference, %{target_type: "page", multiple: true})
      dose = field!(ctx, %{link_of_id: refs.id, name: "dose"})
      field!(ctx, %{link_of_id: refs.id, name: "note"})
      [a, b, c] = for _ <- 1..3, do: page!(ctx)

      post =
        post!(ctx, %{
          refs.name => [
            %{"id" => a.id, "link" => %{"dose" => "5", "note" => "n"}},
            %{"id" => b.id, "link" => %{"dose" => "five"}},
            %{"id" => c.id}
          ]
        })

      %{refs: refs, dose: dose, post: post, targets: {a.id, b.id, c.id}}
    end

    test "converts on the connections and on their edges alike", ctx do
      %{refs: refs, post: post, targets: {a, b, c}} = ctx
      before = stored(post)

      # An edge says what its connection says, so neither counts it again.
      assert lost(retype(ctx, ctx.dose, :integer)) == {1, 0, 1, 0}
      assert stored(post) == before

      assert {:ok, _dose} = retype(ctx, ctx.dose, :integer, %{remove_at_most: 1})

      assert [
               %{"id" => ^a, "link" => %{"dose" => 5, "note" => "n"}},
               %{"id" => ^b} = emptied,
               %{"id" => ^c}
             ] = value(post, refs)

      refute Map.has_key?(emptied, "link")

      assert edges(post) == [
               {refs.name, a, %{"dose" => 5, "note" => "n"}},
               {refs.name, b, %{}},
               {refs.name, c, %{}}
             ]
    end

    test "converts under a new name", ctx do
      %{refs: refs, post: post, targets: {a, _b, _c}} = ctx

      assert {:ok, _dose} =
               retype(ctx, ctx.dose, :integer, %{name: "amount", remove_at_most: 1})

      assert [%{"link" => link} | _rest] = value(post, refs)
      assert link == %{"amount" => 5, "note" => "n"}
      assert {refs.name, a, link} in edges(post)
    end

    test "an edge that is behind its record is brought in line", ctx do
      gone = post!(ctx, %{ctx.refs.name => [elem(ctx.targets, 0)]})

      KilnCMS.Repo.query!(
        "UPDATE content_links SET metadata = $1 WHERE source_id = ANY($2)",
        [%{"dose" => "8"}, Enum.map([gone.id, ctx.post.id], &Ecto.UUID.dump!/1)]
      )

      assert {:ok, _dose} = retype(ctx, ctx.dose, :integer, @all)
      assert [{_field, _target, %{}}] = edges(gone)
      refute Enum.any?(edges(gone), fn {_, _, metadata} -> Map.has_key?(metadata, "dose") end)
      assert Enum.all?(edges(ctx.post), fn {_, _, metadata} -> metadata == %{"dose" => 8} end)
    end

    test "of a reference that can have none is refused, and may still be renamed", ctx do
      sections = top!(ctx, :flexible)
      hero = item_type!(ctx, sections, "hero")

      cta = sub!(ctx, hero, "cta", %{field_type: :reference, target_type: "page"})

      stray =
        Ash.Seed.seed!(
          FieldDefinition,
          %{
            link_of_id: cta.id,
            name: "dose",
            label: "D",
            field_type: :string,
            org_id: ctx.org.id
          },
          tenant: ctx.org.id
        )

      log =
        capture_log(fn ->
          assert {:error, %{errors: [%FieldValuesNotSynced{reason: :unresolved}]}} =
                   retype(ctx, stray, :integer, @all)
        end)

      assert log =~ "the content type no longer resolves"
      assert type_of(stray) == :string
      assert {:ok, _stray} = CMS.update_field_definition(stray, %{name: "amount"}, ctx.opts)
    end
  end

  describe "a sub-field of an item type" do
    setup ctx do
      sections = top!(ctx, :flexible)
      hero = item_type!(ctx, sections, "hero")
      width = sub!(ctx, hero, "width")
      quote_type = item_type!(ctx, sections, "quote")
      sub!(ctx, quote_type, "width")
      %{sections: sections, hero: hero, width: width}
    end

    test "converts in the items of its type only", ctx do
      items = [
        %{"_type" => "hero", "width" => "5"},
        %{"_type" => "quote", "width" => "five"},
        %{"_type" => "hero", "width" => "five"}
      ]

      post = post!(ctx, %{ctx.sections.name => items})
      before = stored(post)

      assert lost(retype(ctx, ctx.width, :integer)) == {1, 0, 1, 0}
      assert stored(post) == before
      assert {:ok, _width} = retype(ctx, ctx.width, :integer, %{remove_at_most: 1})

      # The hero with nothing in it any more is gone.
      assert plain(value(post, ctx.sections)) == [
               %{"_type" => "hero", "width" => 5},
               %{"_type" => "quote", "width" => "five"}
             ]
    end

    test "converts at every level, and as a setting", ctx do
      rows = sub!(ctx, ctx.hero, "rows", %{field_type: :flexible})
      row = item_type!(ctx, rows, "row")
      cells = sub!(ctx, row, "cells", %{field_type: :flexible})
      cell = item_type!(ctx, cells, "cell")
      depth = sub!(ctx, cell, "depth")
      span = sub!(ctx, cell, "span", %{item_setting: true})

      tree = fn cells ->
        [%{"_type" => "hero", "rows" => [%{"_type" => "row", "cells" => cells}]}]
      end

      cell = fn depth, span ->
        %{"_type" => "cell", "depth" => depth, "_settings" => %{"span" => span}}
      end

      post = post!(ctx, %{ctx.sections.name => tree.([cell.("5", "2"), cell.("6", "two")])})

      assert {:ok, _depth} = retype(ctx, depth, :integer)
      assert plain(value(post, ctx.sections)) == tree.([cell.(5, "2"), cell.(6, "two")])

      assert lost(retype(ctx, span, :integer)) == {1, 0, 1, 0}
      assert {:ok, _span} = retype(ctx, span, :integer, %{name: "cols", remove_at_most: 1})

      assert plain(value(post, ctx.sections)) ==
               tree.([
                 %{"_type" => "cell", "depth" => 5, "_settings" => %{"cols" => 2}},
                 %{"_type" => "cell", "depth" => 6}
               ])
    end

    test "leaving a reference takes its links along, and no others", ctx do
      cta = sub!(ctx, ctx.hero, "cta", %{field_type: :reference, target_type: "page"})
      sub!(ctx, ctx.hero, "ctb", %{field_type: :reference, target_type: "page"})
      [a, b] = for _ <- 1..2, do: page!(ctx)

      item = %{"_type" => "hero", "cta" => a.id, "ctb" => b.id}
      post = post!(ctx, %{ctx.sections.name => [item]})
      path = "#{ctx.sections.name}.hero"
      assert [{_cta, _, _}, {_ctb, _, _}] = edges(post)

      assert lost(retype(ctx, cta, :string, %{target_type: nil})) == {1, 0, 1, 0}
      assert length(edges(post)) == 2

      assert {:ok, _cta} = retype(ctx, cta, :string, %{target_type: nil, remove_at_most: 1})
      assert edges(post) == [{path <> ".ctb", b.id, %{}}]
      assert [%{"ctb" => %{}} = kept] = value(post, ctx.sections)
      refute Map.has_key?(kept, "cta")
    end

    test "converts in a draft that alone holds the item", ctx do
      post = ctx |> post!(%{}) |> CMS.publish_post!(%{}, ctx.opts) |> reload()
      items = [%{"_type" => "hero", "width" => "5"}]
      fields = %{"custom_fields" => %{ctx.sections.name => items}}
      {:ok, _draft} = CMS.save_post_working_copy(post, %{fields: fields}, ctx.opts)

      assert {:ok, _width} = retype(ctx, ctx.width, :integer)
      assert plain(held(post, ctx.sections)) == [%{"_type" => "hero", "width" => 5}]
      refute Map.has_key?(reload(post).custom_fields, ctx.sections.name)
    end

    test "nested deeper than items can be is refused, and may still be renamed", ctx do
      seed = fn attrs ->
        Ash.Seed.seed!(
          FieldDefinition,
          Map.merge(%{label: "F", field_type: :group, org_id: ctx.org.id}, attrs),
          tenant: ctx.org.id
        )
      end

      deepest =
        Enum.reduce(1..3, ctx.hero, fn level, item_type ->
          list = seed.(%{group_of_id: item_type.id, name: "l#{level}", field_type: :flexible})
          seed.(%{flex_of_id: list.id, name: "i#{level}", multiple: true})
        end)

      leaf = seed.(%{group_of_id: deepest.id, name: "leaf", field_type: :string})

      log =
        capture_log(fn ->
          assert {:error, %{errors: [%FieldValuesNotSynced{reason: :too_deep}]}} =
                   retype(ctx, leaf, :integer, @all)

          assert type_of(leaf) == :string
          assert {:ok, _leaf} = CMS.update_field_definition(leaf, %{name: "twig"}, ctx.opts)
        end)

      assert log =~ "deeper than"
    end
  end

  test "a sub-field whose content type is gone has nothing to convert", ctx do
    box = top!(ctx, :group)
    size = sub!(ctx, box, "size")

    KilnCMS.Repo.query!("UPDATE field_definitions SET content_type = 'gone_type' WHERE id = $1", [
      Ecto.UUID.dump!(box.id)
    ])

    assert {:ok, %{field_type: :integer}} = retype(ctx, size, :integer)
  end
end
