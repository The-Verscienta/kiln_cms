defmodule KilnCMS.CMS.FieldRetypeValuesTest do
  @moduledoc """
  Changing a top-level field's type converts the values its records hold, in
  the definition's own transaction, or refuses with exact numbers and changes
  nothing (#3881). What one value becomes is `field_retype_test.exs`; the
  change against saves running at the same time is
  `field_retype_race_test.exs`.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.Errors.FieldValuesNotSynced
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.FixturePlugin.FieldTypes.Exploding
  alias KilnCMS.OrgFixtures

  @all %{remove_at_most: 1_000, rewrite_at_most: 1_000}

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp slug, do: "frv-#{System.unique_integer([:positive])}"

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "#{uniq("frv")}@example.com",
      hashed_password: "x",
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp field!(ctx, attrs) do
    defaults = %{content_type: :post, name: uniq("field"), label: "Field", field_type: :string}
    CMS.create_field_definition!(Map.merge(defaults, attrs), ctx.opts)
  end

  defp post!(ctx, fields, attrs \\ %{}) do
    CMS.create_post!(
      Map.merge(%{title: "Post", slug: slug(), custom_fields: fields}, attrs),
      ctx.opts
    )
  end

  defp live!(ctx, fields) do
    post = ctx |> post!(fields) |> CMS.publish_post!(%{}, ctx.opts)
    reload(post)
  end

  defp draft!(ctx, post, fields) do
    {:ok, saved} =
      CMS.save_post_working_copy(post, %{fields: %{"custom_fields" => fields}}, ctx.opts)

    saved
  end

  defp retype(ctx, definition, type, attrs \\ %{}),
    do: CMS.update_field_definition(definition, Map.put(attrs, :field_type, type), ctx.opts)

  defp reload(%{id: id, org_id: org}), do: CMS.get_post!(id, authorize?: false, tenant: org)

  defp reload_def(definition),
    do: CMS.get_field_definition!(definition.id, authorize?: false, tenant: definition.org_id)

  defp value(post, definition), do: reload(post).custom_fields[definition.name]
  defp held(post, definition), do: reload(post).working_fields["custom_fields"][definition.name]

  # Everything the change may touch, as the database holds it.
  defp stored(post) do
    %{rows: [row]} =
      KilnCMS.Repo.query!(
        "SELECT custom_fields, working_fields, working_base, lock_version, updated_at " <>
          "FROM posts WHERE id = $1",
        [Ecto.UUID.dump!(post.id)]
      )

    row
  end

  defp lost({:error, %{errors: [%FieldValuesWouldBeLost{} = error]}}),
    do: {error.removed, error.rewritten, error.documents, error.trashed}

  setup do
    org = OrgFixtures.org("frv")
    admin = user(:admin)
    %{org: org, admin: admin, opts: [actor: admin, tenant: org.id]}
  end

  describe "values that would be lost" do
    setup ctx do
      count = field!(ctx, %{})

      %{
        count: count,
        five: live!(ctx, %{count.name => "5"}),
        word: live!(ctx, %{count.name => "five"}),
        zero: post!(ctx, %{count.name => "007"})
      }
    end

    test "refuse the change with exact numbers, and nothing is changed", ctx do
      before = Enum.map([ctx.five, ctx.word, ctx.zero], &stored/1)

      assert lost(retype(ctx, ctx.count, :integer)) == {1, 1, 2, 0}

      assert Enum.map([ctx.five, ctx.word, ctx.zero], &stored/1) == before
      assert reload_def(ctx.count).field_type == :string
    end

    test "go with limits at least as high as the numbers", ctx do
      for short <- [
            %{remove_at_most: 1},
            %{rewrite_at_most: 1},
            %{remove_at_most: 0, rewrite_at_most: 5}
          ] do
        assert lost(retype(ctx, ctx.count, :integer, short)) == {1, 1, 2, 0}
      end

      assert {:ok, %{field_type: :integer}} =
               retype(ctx, ctx.count, :integer, %{remove_at_most: 1, rewrite_at_most: 1})

      assert value(ctx.five, ctx.count) == 5
      assert value(ctx.zero, ctx.count) == 7
      refute Map.has_key?(reload(ctx.word).custom_fields, ctx.count.name)
    end

    test "a limit below zero is refused as an argument", ctx do
      assert {:error, %Ash.Error.Invalid{}} =
               retype(ctx, ctx.count, :integer, %{remove_at_most: -1, rewrite_at_most: 1})

      assert reload_def(ctx.count).field_type == :string
    end

    test "are told apart for records in the trash, which are converted too", ctx do
      CMS.archive_post!(ctx.word, ctx.opts)

      KilnCMS.Repo.query!("UPDATE posts SET archived_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(ctx.word.id)
      ])

      assert lost(retype(ctx, ctx.count, :integer)) == {1, 1, 2, 1}
      assert {:ok, _definition} = retype(ctx, ctx.count, :integer, @all)
      [fields | _rest] = stored(ctx.word)
      refute Map.has_key?(fields, ctx.count.name)
    end

    test "are in the error, and in no message, inspection or log", ctx do
      secret = field!(ctx, %{})
      post!(ctx, %{secret.name => "<p>sentinel words</p>"})
      assert {:ok, secret} = retype(ctx, secret, :text)

      log =
        capture_log(fn ->
          assert {:error, %{errors: [error]} = refused} = retype(ctx, secret, :string)
          assert error.examples == [%{from: "<p>sentinel words</p>", to: "sentinel words"}]

          for text <- [Exception.message(error), Exception.message(refused), inspect(refused)],
              do: refute(text =~ "sentinel")
        end)

      refute log =~ "sentinel"
    end
  end

  test "a change that loses nothing needs no limits, and moves every lock version", ctx do
    note = field!(ctx, %{})
    keeps = post!(ctx, %{note.name => "as it is"})
    without = post!(ctx, %{})

    assert {:ok, _definition} = retype(ctx, note, :url)
    assert value(keeps, note) == "as it is"
    # A form read under the old type must not save over the converted value.
    assert reload(keeps).lock_version == keeps.lock_version + 1
    assert reload(without).lock_version == without.lock_version
    assert reload(keeps).updated_at == keeps.updated_at

    assert {:error, error} =
             CMS.update_post(keeps, %{custom_fields: %{note.name => "late"}}, ctx.opts)

    assert Enum.any?(error.errors, &match?(%StaleRecord{}, &1))
  end

  test "rich text where every value converts still asks", ctx do
    body = field!(ctx, %{field_type: :text})
    post = post!(ctx, %{body.name => "<p>5</p>"})

    assert lost(retype(ctx, body, :integer)) == {0, 1, 1, 0}
    assert {:ok, _definition} = retype(ctx, body, :integer, %{rewrite_at_most: 1})
    assert value(post, body) == 5
  end

  test "converted rich text is sanitized like a saved one", ctx do
    body = field!(ctx, %{})
    post = post!(ctx, %{body.name => "<p>Hi<script>alert(1)</script></p>"})

    assert lost(retype(ctx, body, :text)) == {0, 1, 1, 0}
    assert {:ok, body} = retype(ctx, body, :text, @all)
    refute value(post, body) =~ "<script"

    saved = post!(ctx, %{body.name => "<p>Hi<script>alert(1)</script></p>"})
    assert value(post, body) == value(saved, body)
  end

  test "values of a private field stay private", ctx do
    secret = field!(ctx, %{private: true})
    post!(ctx, %{secret.name => "5"})
    assert {:ok, %{private: true}} = retype(ctx, secret, :integer)
  end

  describe "with other changes to the field" do
    test "a rename converts under the new name", ctx do
      field = field!(ctx, %{})
      post = post!(ctx, %{field.name => "5"})
      to = uniq("renamed")

      assert {:ok, renamed} = retype(ctx, field, :integer, %{name: to})
      assert reload(post).custom_fields == %{to => 5}
      assert renamed.name == to
    end

    test "becoming a list, or one value, converts in one go", ctx do
      field = field!(ctx, %{})
      post = post!(ctx, %{field.name => "5"})
      several = post!(ctx, %{field.name => "6\n7"})

      assert {:ok, field} = retype(ctx, field, :integer, %{multiple: true, name: uniq("list")})
      assert value(post, field) == [5]
      assert value(several, field) == [6, 7]

      assert lost(retype(ctx, field, :string, %{multiple: false})) == {1, 0, 1, 0}
      assert {:ok, field} = retype(ctx, field, :string, %{multiple: false, remove_at_most: 1})
      assert value(post, field) == "5"
      assert value(several, field) == "6"
    end

    test "one refused leaves the rename undone too", ctx do
      field = field!(ctx, %{})
      post = post!(ctx, %{field.name => "five"})
      before = stored(post)

      assert lost(retype(ctx, field, :integer, %{name: uniq("renamed")})) == {1, 0, 1, 0}
      assert stored(post) == before
      assert reload_def(field).name == field.name
    end
  end

  describe "a working copy" do
    setup ctx, do: %{count: field!(ctx, %{})}

    test "is converted with the live value, and nobody meets a conflict", ctx do
      post = live!(ctx, %{ctx.count.name => "5"})
      draft!(ctx, post, %{ctx.count.name => "6"})

      assert {:ok, count} = retype(ctx, ctx.count, :integer)
      assert {value(post, count), held(post, count)} == {5, 6}
      assert WorkingCopy.reconcile(reload(post)).conflicts == []

      assert {:ok, published} = CMS.publish_post_changes(reload(post), %{}, ctx.opts)
      assert published.custom_fields[count.name] == 6
    end

    test "counts the value once where both hold the same", ctx do
      other = field!(ctx, %{})
      same = live!(ctx, %{ctx.count.name => "five", other.name => "a"})
      draft!(ctx, same, %{ctx.count.name => "five", other.name => "b"})
      apart = live!(ctx, %{ctx.count.name => "six"})
      draft!(ctx, apart, %{ctx.count.name => "seven"})

      assert lost(retype(ctx, ctx.count, :integer)) == {3, 0, 2, 0}
      assert {:ok, _count} = retype(ctx, ctx.count, :integer, @all)

      for post <- [same, apart] do
        refute Map.has_key?(reload(post).custom_fields, ctx.count.name)
        refute get_in(reload(post).working_fields, ["custom_fields", ctx.count.name])
      end
    end

    test "is converted where only it holds a value", ctx do
      post = live!(ctx, %{})
      draft!(ctx, post, %{ctx.count.name => "5"})

      assert {:ok, count} = retype(ctx, ctx.count, :integer)
      assert held(post, count) == 5
      refute Map.has_key?(reload(post).custom_fields, count.name)
    end
  end

  describe "a reference" do
    test "loses its values and their links, and only its own", ctx do
      refs = field!(ctx, %{field_type: :reference, target_type: "page", multiple: true})
      other = field!(ctx, %{field_type: :reference, target_type: "page"})

      [a, b] = for _ <- 1..2, do: CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)
      post = post!(ctx, %{refs.name => [a.id, b.id], other.name => a.id})

      links = fn ->
        %{rows: rows} =
          KilnCMS.Repo.query!(
            "SELECT field FROM content_links WHERE kind = 'reference' AND source_id = $1",
            [Ecto.UUID.dump!(post.id)]
          )

        rows |> List.flatten() |> Enum.sort()
      end

      assert links.() == Enum.sort([refs.name, refs.name, other.name])

      assert lost(retype(ctx, refs, :string, %{target_type: nil})) == {2, 0, 1, 0}
      assert length(links.()) == 3

      assert {:ok, _definition} =
               retype(ctx, refs, :string, %{target_type: nil, remove_at_most: 2})

      assert links.() == [other.name]
      assert Map.keys(reload(post).custom_fields) == [other.name]
    end
  end

  describe "who may" do
    test "an editor, a viewer, nobody and another site's admin may not, limits or none", ctx do
      count = field!(ctx, %{})
      post = post!(ctx, %{count.name => "five"})
      before = stored(post)

      elsewhere = OrgFixtures.org("frv-other")
      neighbour = user(:viewer)

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: elsewhere.id,
        user_id: neighbour.id,
        role: :admin
      })

      # That site's admin indeed: only not of this one.
      assert %{} =
               CMS.create_field_definition!(
                 %{content_type: :post, name: uniq("own"), label: "Own"},
                 actor: neighbour,
                 tenant: elsewhere.id
               )

      for actor <- [user(:editor), user(:viewer), nil, neighbour] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.update_field_definition(
                   count,
                   Map.put(@all, :field_type, :integer),
                   actor: actor,
                   tenant: ctx.org.id
                 )
      end

      assert {:error, _not_theirs} =
               CMS.update_field_definition(count, Map.put(@all, :field_type, :integer),
                 actor: neighbour,
                 tenant: elsewhere.id
               )

      assert stored(post) == before
      assert reload_def(count).field_type == :string
    end

    test "another site's records, and another type's, are not touched", ctx do
      other_org = OrgFixtures.org("frv-other")
      theirs = %{ctx | opts: [actor: ctx.admin, tenant: other_org.id]}
      name = uniq("count")

      mine = field!(ctx, %{name: name})
      field!(theirs, %{name: name})
      post = post!(ctx, %{name => "five"})
      their_post = post!(theirs, %{name => "five"})

      [type_a, type_b] =
        for _ <- 1..2,
            do: CMS.create_type_definition!(%{name: uniq("type"), label: "T"}, ctx.opts)

      [field_a, _field_b] =
        for type <- [type_a, type_b],
            do: field!(ctx, %{content_type: nil, type_definition_id: type.id, name: "count"})

      [entry_a, entry_b] =
        for type <- [type_a, type_b] do
          CMS.create_entry!(
            %{
              type_definition_id: type.id,
              title: "E",
              slug: slug(),
              custom_fields: %{"count" => "5"}
            },
            ctx.opts
          )
        end

      before = stored(their_post)
      assert lost(retype(ctx, mine, :integer)) == {1, 0, 1, 0}
      assert {:ok, _definition} = retype(ctx, mine, :integer, @all)
      assert stored(their_post) == before
      refute Map.has_key?(reload(post).custom_fields, name)

      assert {:ok, _definition} = retype(ctx, field_a, :integer)
      assert CMS.get_entry!(entry_a.id, ctx.opts).custom_fields["count"] == 5
      reloaded = CMS.get_entry!(entry_b.id, ctx.opts)
      assert reloaded.custom_fields["count"] == "5"
      assert reloaded.lock_version == entry_b.lock_version
    end
  end

  describe "a plugin type's cast" do
    setup ctx do
      note = field!(ctx, %{})
      %{note: note, post: post!(ctx, %{note.name => "sentinel words"})}
    end

    test "that raises, throws or exits rolls the change back, whatever the limits", ctx do
      before = stored(ctx.post)

      for {cast, what} <- [
            {fn value -> raise ArgumentError, "bad #{value}" end, "raised ArgumentError"},
            {fn value -> throw(value) end, "threw a value"},
            {fn value -> exit(value) end, "exited"}
          ] do
        Process.put(Exploding.cast_key(), cast)

        log =
          capture_log(fn ->
            assert {:error, %{errors: [%FieldValuesNotSynced{} = error]}} =
                     retype(ctx, ctx.note, :exploding, @all)

            refute Exception.message(error) =~ "sentinel"
            refute inspect(error) =~ "sentinel"
          end)

        assert log =~ "#{inspect(Exploding)}) #{what}"
        refute log =~ "sentinel"
        assert stored(ctx.post) == before
        assert reload_def(ctx.note).field_type == :string
      end
    end

    test "answering what the database can't store is refused without quoting it", ctx do
      Process.put(Exploding.cast_key(), fn value -> {:ok, value <> <<0>>} end)

      log =
        capture_log(fn ->
          assert {:error, %{errors: [%FieldValuesNotSynced{}]}} =
                   retype(ctx, ctx.note, :exploding, @all)
        end)

      assert log =~ "the database refused a statement"
      refute log =~ "sentinel"
    end

    test "is asked once per value, and a changed answer is counted again", ctx do
      post!(ctx, %{ctx.note.name => "second"})
      test = self()

      accepting = fn accepted ->
        fn value ->
          send(test, {:cast, value})
          if value in accepted, do: {:ok, value}, else: {:error, "no"}
        end
      end

      Process.put(Exploding.cast_key(), accepting.(["second"]))
      assert lost(retype(ctx, ctx.note, :exploding)) == {1, 0, 1, 0}
      assert_received {:cast, "sentinel words"}
      assert_received {:cast, "second"}
      refute_received {:cast, _value}

      # Agreed to one, but now it is two.
      Process.put(Exploding.cast_key(), accepting.([]))
      assert lost(retype(ctx, ctx.note, :exploding, %{remove_at_most: 1})) == {2, 0, 2, 0}
      assert value(ctx.post, ctx.note) == "sentinel words"
    end
  end

  describe "unique values" do
    @unique %{validation: %{"unique" => true}}

    test "that a change would make the same refuse it", ctx do
      code = field!(ctx, @unique)
      posts = for value <- ["5", " 05", "6"], do: post!(ctx, %{code.name => value})
      before = Enum.map(posts, &stored/1)

      assert {:error, error} = retype(ctx, code, :integer, @all)
      message = Exception.message(error)
      assert message =~ "1 value would be shared by several records"
      assert Enum.map(posts, &stored/1) == before
    end

    test "that repeated before may go on repeating", ctx do
      code = field!(ctx, %{})
      for value <- ["5", "5", "6"], do: post!(ctx, %{code.name => value})

      KilnCMS.Repo.query!("UPDATE field_definitions SET validation = $1 WHERE id = $2", [
        %{"unique" => true},
        Ecto.UUID.dump!(code.id)
      ])

      code = reload_def(code)
      assert {:ok, code} = retype(ctx, code, :integer)

      # So may a field that is only renamed.
      assert {:ok, _definition} =
               CMS.update_field_definition(code, %{name: uniq("renamed")}, ctx.opts)
    end

    test "are checked as converted where the same save starts to ask for them", ctx do
      code = field!(ctx, %{})
      for value <- ["5", "05"], do: post!(ctx, %{code.name => value})

      assert {:error, error} = retype(ctx, code, :integer, Map.merge(@all, @unique))
      assert Exception.message(error) =~ "shared by several records"
      assert {:ok, code} = CMS.update_field_definition(code, @unique, ctx.opts)
      assert code.field_type == :string
    end

    test "are looked up under the name the field has where the save renames it too", ctx do
      code = field!(ctx, %{})
      for _ <- 1..2, do: post!(ctx, %{code.name => "5"})

      assert {:error, error} =
               CMS.update_field_definition(
                 code,
                 Map.put(@unique, :name, uniq("renamed")),
                 ctx.opts
               )

      assert Exception.message(error) =~ "can't require unique values yet"
    end
  end

  # The sandbox holds the connection itself, so no limit can run out here: what
  # is checked is the one Ash gives the transaction.
  test "a type change is limited in time, and a rename is not", ctx do
    field = field!(ctx, %{})

    limit = fn attrs, opts ->
      Ash.Changeset.for_update(field, :update, attrs, ctx.opts ++ opts).timeout
    end

    assert limit.(%{field_type: :integer}, []) == SyncFieldValues.retype_timeout()
    assert limit.(%{field_type: :integer}, timeout: 5_000) == 5_000
    assert limit.(%{name: uniq("renamed")}, []) == nil
  end

  test "a type changed by somebody else since the field was read is refused as stale", ctx do
    field = field!(ctx, %{})
    post = post!(ctx, %{field.name => "5"})
    assert {:ok, _definition} = retype(ctx, field, :integer)

    assert {:error, error} = retype(ctx, field, :url)
    assert Enum.any?(error.errors, &match?(%StaleRecord{}, &1))
    assert value(post, field) == 5
    assert reload_def(field).field_type == :integer
  end

  # A write through the resource can't store such a row, so the change runs on
  # its own.
  test "a field whose content type can't be found is refused, one left behind is not", ctx do
    refused = fn attrs ->
      from = struct!(field!(ctx, %{}), attrs)

      changeset =
        from
        |> Ash.Changeset.new()
        |> Ash.Changeset.force_change_attribute(:field_type, :integer)
        |> Map.put(:action_type, :update)
        |> SyncFieldValues.change([], %Ash.Resource.Change.Context{actor: ctx.admin})

      Ash.Changeset.run_after_actions(%{from | field_type: :integer}, changeset, [])
    end

    log =
      capture_log(fn ->
        assert {:error, %FieldValuesNotSynced{reason: :unresolved}} =
                 refused.(%{content_type: nil})
      end)

    assert log =~ "the content type no longer resolves"

    gone = %KilnCMS.CMS.OrphanedContentType{name: "gone"}
    assert {:ok, %{field_type: :integer}, _changeset, _meta} = refused.(%{content_type: gone})
  end

  # Until nested values are converted (#3881), they are left alone.
  test "a field in a group, a connection or an item keeps its values as they are", ctx do
    group = field!(ctx, %{field_type: :group})
    size = field!(ctx, %{content_type: nil, group_of_id: group.id, name: "size"})

    refs = field!(ctx, %{field_type: :reference, target_type: "page"})
    dose = field!(ctx, %{content_type: nil, link_of_id: refs.id, name: "dose"})

    sections = field!(ctx, %{field_type: :flexible})

    hero =
      field!(ctx, %{
        content_type: nil,
        flex_of_id: sections.id,
        name: "hero",
        field_type: :group
      })

    width = field!(ctx, %{content_type: nil, group_of_id: hero.id, name: "width"})

    target = CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)

    post =
      post!(ctx, %{
        group.name => %{"size" => "five"},
        refs.name => %{"id" => target.id, "link" => %{"dose" => "five"}},
        sections.name => [%{"_type" => "hero", "width" => "five"}]
      })

    before = stored(post)

    for nested <- [size, dose, width],
        do: assert({:ok, %{field_type: :integer}} = retype(ctx, nested, :integer))

    assert stored(post) == before
  end
end
