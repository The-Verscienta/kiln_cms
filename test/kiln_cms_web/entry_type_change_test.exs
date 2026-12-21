defmodule KilnCMSWeb.EntryTypeChangeTest do
  @moduledoc """
  An entry moved to another dynamic type takes along the custom fields its old
  type publicly declares, and those private in both types
  (`Changes.LeaveOldTypeFields`): a key the two share can be private in the one
  and public in the other.
  History judges each version by the type the entry had then.

  `closed` declares `code` private, `open` declares it public.
  """
  # async: false — the reads go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers,
    only: [user: 1, mint: 2, call: 3, text: 1, decoded: 1, refused?: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  require Ash.Query

  @canary "canary7e90"

  defp uniq, do: System.unique_integer([:positive])

  defp type!(admin, label, attrs \\ %{}) do
    CMS.create_type_definition!(
      Map.merge(%{name: "#{label}#{uniq()}", label: label}, attrs),
      actor: admin
    )
  end

  defp field!(admin, type, attrs) do
    CMS.create_field_definition!(
      Map.merge(
        %{type_definition_id: type.id, label: "F", field_type: :string, searchable: false},
        attrs
      ),
      actor: admin
    )
  end

  defp entry!(admin, type, custom_fields) do
    ContentTypes.create!(
      type.name,
      %{title: "Entry", slug: "entry-#{uniq()}", custom_fields: custom_fields},
      actor: admin
    )
  end

  defp stored(id, column \\ "custom_fields") do
    %{rows: [[value]]} =
      KilnCMS.Repo.query!("SELECT #{column} FROM entries WHERE id = $1", [Ecto.UUID.dump!(id)])

    value
  end

  setup do
    admin = user(:admin)
    closed = type!(admin, "closed")
    open = type!(admin, "open")
    field!(admin, closed, %{name: "code", private: true})
    field!(admin, open, %{name: "code", searchable: true})
    for type <- [closed, open], do: field!(admin, type, %{name: "note"})

    %{admin: admin, editor: user(:editor), closed: closed, open: open}
  end

  test "an editor's move leaves the private value behind", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

    CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.editor)

    assert stored(entry.id) == %{"note" => "KEPT"}
    refute stored(entry.id, "search_text") =~ @canary
  end

  test "so does a move that also sends custom fields", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

    CMS.update_entry!(
      entry,
      %{type_definition_id: ctx.open.id, custom_fields: %{"note" => "NEW"}},
      actor: ctx.admin
    )

    assert stored(entry.id) == %{"note" => "NEW"}
    refute stored(entry.id, "search_text") =~ @canary
  end

  test "and a debounced save", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

    entry
    |> Ash.Changeset.for_update(:autosave, %{type_definition_id: ctx.open.id}, actor: ctx.admin)
    |> Ash.update!()

    assert stored(entry.id) == %{"note" => "KEPT"}
  end

  test "a value sent with the move is stored", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

    CMS.update_entry!(
      entry,
      %{type_definition_id: ctx.open.id, custom_fields: %{"code" => "MINE"}},
      actor: ctx.admin
    )

    assert stored(entry.id) == %{"note" => "KEPT", "code" => "MINE"}
  end

  test "a draft-write key's move leaves it behind, and shows nothing of it", ctx do
    key = mint(user(:viewer), :draft_write)
    slug = "mine-#{uniq()}"

    refute key
           |> call("create_entry", %{
             input: %{
               title: "Mine",
               slug: slug,
               type_definition_id: ctx.closed.id,
               custom_fields: %{note: "KEPT"}
             }
           })
           |> refused?()

    [entry] =
      KilnCMS.CMS.Entry
      |> Ash.Query.filter(slug == ^slug)
      |> Ash.read!(authorize?: false, tenant: ctx.closed.org_id)

    CMS.update_entry!(entry, %{custom_fields: %{"code" => @canary}}, actor: ctx.admin)

    for input <- [%{}, %{custom_fields: %{note: "NEW"}}] do
      input = Map.put(input, :type_definition_id, ctx.open.id)
      resp = call(key, "update_entry", %{id: entry.id, input: input})
      refute refused?(resp), inspect(resp)
      refute text(resp) =~ @canary
      refute Map.has_key?(stored(entry.id), "code")
    end

    # The versions of its `closed` days are judged by that type.
    history =
      call(key, "read_entry_versions", %{input: %{document_id: entry.id, include_changes: true}})

    refute refused?(history), inspect(history)
    assert text(history) =~ "KEPT"
    refute text(history) =~ @canary
  end

  test "titles, slugs and computed fields are derived without it", ctx do
    open = type!(ctx.admin, "derived", %{title_template: "T {{ code }} {{ note }}"})
    field!(ctx.admin, open, %{name: "code"})
    field!(ctx.admin, open, %{name: "note"})
    field!(ctx.admin, open, %{name: "shout", field_type: :computed, compute: "{{ code }}!"})
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

    CMS.update_entry!(entry, %{type_definition_id: open.id, slug: ""}, actor: ctx.admin)

    refute inspect(stored(entry.id)) =~ @canary
    refute stored(entry.id, "title") =~ @canary
    refute stored(entry.id, "slug") =~ @canary
    assert stored(entry.id, "title") =~ "KEPT"
  end

  test "the held working copy leaves it behind too, and raises no conflict", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
    {:ok, entry} = ContentTypes.transition(ctx.closed.name, "publish", entry, actor: ctx.admin)

    entry =
      CMS.save_entry_working_copy!(entry, %{fields: %{"custom_fields" => %{"note" => "HELD"}}},
        actor: ctx.admin
      )

    assert %{"custom_fields" => %{"code" => @canary, "note" => "HELD"}} =
             stored(entry.id, "working_fields")

    moved = CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.admin)

    assert stored(entry.id) == %{"note" => "KEPT"}
    assert stored(entry.id, "working_fields") == %{"custom_fields" => %{"note" => "HELD"}}

    CMS.publish_entry_changes!(moved, %{}, actor: ctx.admin)
    assert stored(entry.id) == %{"note" => "HELD"}
  end

  test "a past date still answers as the old type did", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
    {:ok, entry} = ContentTypes.transition(ctx.closed.name, "publish", entry, actor: ctx.admin)
    then = DateTime.utc_now()
    Process.sleep(5)
    CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.admin)

    for as_of <- [then, DateTime.utc_now()] do
      {:ok, body, _at} =
        KilnCMS.Firing.PointInTime.read(entry.org_id, KilnCMS.CMS.Entry, entry.id, :json, as_of)

      refute inspect(body) =~ @canary
      assert inspect(body) =~ "KEPT"
    end
  end

  test "restoring a version from before the move brings back only public values", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
    moved = CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.admin)
    moved = CMS.update_entry!(moved, %{custom_fields: %{"note" => "NEW"}}, actor: ctx.admin)

    [first | _] =
      KilnCMS.CMS.Entry.Version
      |> Ash.Query.filter(version_source_id == ^entry.id)
      |> Ash.Query.sort(version_inserted_at: :asc)
      |> Ash.read!(authorize?: false, tenant: entry.org_id)

    plan =
      KilnCMS.CMS.Changes.RestoreVersion.preview(moved, first.id,
        actor: ctx.editor,
        tenant: entry.org_id
      )

    assert plan.custom_fields == %{"note" => "KEPT"}
    assert plan.dropped == ["code"]

    CMS.restore_entry_version!(moved, %{version_id: first.id}, actor: ctx.editor)
    assert stored(entry.id) == %{"note" => "KEPT"}
  end

  describe "a field private in both types" do
    setup ctx do
      vault = type!(ctx.admin, "vault")
      field!(ctx.admin, vault, %{name: "code", private: true})
      field!(ctx.admin, vault, %{name: "ghost", private: true})
      field!(ctx.admin, vault, %{name: "note"})
      %{vault: vault}
    end

    defp versions(entry) do
      KilnCMS.CMS.Entry.Version
      |> Ash.Query.filter(version_source_id == ^entry.id)
      |> Ash.Query.sort(version_inserted_at: :asc)
      |> Ash.read!(authorize?: false, tenant: entry.org_id)
    end

    defp move!(entry, type, actor, input \\ %{}) do
      entry.id
      |> CMS.get_entry!(actor: actor)
      |> CMS.update_entry!(Map.put(input, :type_definition_id, type.id), actor: actor)
    end

    defp held!(ctx) do
      entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
      {:ok, entry} = ContentTypes.transition(ctx.closed.name, "publish", entry, actor: ctx.admin)

      CMS.save_entry_working_copy!(
        entry,
        %{fields: %{"custom_fields" => %{"note" => "HELD", "code" => "wc-" <> @canary}}},
        actor: ctx.admin
      )
    end

    test "keeps its value, unless nothing declared it", ctx do
      for actor <- [ctx.admin, ctx.editor],
          input <- [%{}, %{custom_fields: %{"note" => "KEPT"}}] do
        entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})

        KilnCMS.Repo.query!(
          ~s|UPDATE entries SET custom_fields = custom_fields \|\| '{"ghost": "left"}' WHERE id = $1|,
          [Ecto.UUID.dump!(entry.id)]
        )

        move!(entry, ctx.vault, actor, input)
        assert stored(entry.id) == %{"code" => @canary, "note" => "KEPT"}
      end
    end

    test "keeps it in the held copy, and raises no conflict", ctx do
      entry = held!(ctx)
      moved = move!(entry, ctx.vault, ctx.editor)
      assert stored(entry.id) == %{"code" => @canary, "note" => "KEPT"}

      held = %{"code" => "wc-" <> @canary, "note" => "HELD"}
      assert stored(entry.id, "working_fields") == %{"custom_fields" => held}

      CMS.publish_entry_changes!(moved, %{}, actor: ctx.admin)
      assert stored(entry.id) == held
    end

    test "leaves it behind on the way to a type where it is public", ctx do
      entry = held!(ctx)
      move!(entry, ctx.vault, ctx.admin)
      [first | _] = versions(entry)

      preview =
        &KilnCMS.CMS.Changes.RestoreVersion.preview(&1, &2.id,
          actor: ctx.editor,
          tenant: entry.org_id
        )

      # Between the two types it stays private, and so it is restored.
      in_vault = CMS.get_entry!(entry.id, actor: ctx.editor)
      assert %{custom_fields: %{"code" => @canary}, dropped: []} = preview.(in_vault, first)

      in_vault_at = DateTime.utc_now()
      Process.sleep(5)
      move!(entry, ctx.open, ctx.admin)
      assert stored(entry.id) == %{"note" => "KEPT"}
      assert stored(entry.id, "working_fields") == %{"custom_fields" => %{"note" => "HELD"}}
      refute stored(entry.id, "search_text") =~ @canary

      for as_of <- [in_vault_at, DateTime.utc_now()] do
        {:ok, body, _at} =
          KilnCMS.Firing.PointInTime.read(entry.org_id, KilnCMS.CMS.Entry, entry.id, :json, as_of)

        refute inspect(body) =~ @canary
        assert inspect(body) =~ "KEPT"
      end

      in_open = CMS.get_entry!(entry.id, actor: ctx.editor)

      restored =
        for version <- versions(entry) do
          plan = preview.(in_open, version)
          refute inspect({plan.custom_fields, plan.values[:working_fields]}) =~ @canary
          plan.dropped
        end

      assert ["code"] in restored
    end

    test "leaves it behind when the editor may not read it in the old type", ctx do
      restricted =
        Ash.Seed.update!(user(:editor), %{field_read_grants: %{ctx.closed.name => []}})

      for type <- [ctx.vault, ctx.open], input <- [%{}, %{custom_fields: %{"note" => "KEPT"}}] do
        entry = held!(ctx)
        refute inspect(CMS.get_entry!(entry.id, actor: restricted).custom_fields) =~ @canary

        moved = move!(entry, type, restricted, input)
        refute inspect({moved.custom_fields, moved.working_fields}) =~ @canary
        assert stored(entry.id) == %{"note" => "KEPT"}
        assert stored(entry.id, "working_fields") == %{"custom_fields" => %{"note" => "HELD"}}

        in_type = CMS.get_entry!(entry.id, actor: restricted)

        for version <- versions(entry) do
          plan =
            KilnCMS.CMS.Changes.RestoreVersion.preview(in_type, version.id,
              actor: restricted,
              tenant: entry.org_id
            )

          refute inspect({plan.custom_fields, plan.values[:working_fields]}) =~ @canary
        end
      end
    end

    test "keeps it when the editor may read it in neither type", ctx do
      grants = %{ctx.closed.name => [], ctx.vault.name => []}
      restricted = Ash.Seed.update!(user(:editor), %{field_read_grants: grants})

      for input <- [%{}, %{custom_fields: %{"note" => "KEPT"}}] do
        entry = held!(ctx)
        moved = move!(entry, ctx.vault, restricted, input)
        refute inspect({moved.custom_fields, moved.working_fields}) =~ @canary
        assert stored(entry.id) == %{"code" => @canary, "note" => "KEPT"}

        assert stored(entry.id, "working_fields") ==
                 %{"custom_fields" => %{"code" => "wc-" <> @canary, "note" => "HELD"}}
      end
    end

    test "stays out of what a draft-write key is shown", ctx do
      key = mint(user(:viewer), :draft_write)
      input = %{title: "Mine", slug: "mine-#{uniq()}", type_definition_id: ctx.closed.id}
      input = Map.put(input, :custom_fields, %{note: "KEPT"})
      resp = call(key, "create_entry", %{input: input})
      refute refused?(resp), inspect(resp)
      entry = CMS.get_entry!(decoded(resp)["id"], actor: ctx.admin)
      CMS.update_entry!(entry, %{custom_fields: %{"code" => @canary}}, actor: ctx.admin)

      for {type, input} <- [{ctx.vault, %{}}, {ctx.closed, %{custom_fields: %{note: "KEPT"}}}] do
        input = Map.put(input, :type_definition_id, type.id)
        resp = call(key, "update_entry", %{id: entry.id, input: input})
        refute refused?(resp), inspect(resp)
        assert text(resp) =~ "KEPT"
        refute text(resp) =~ @canary
        assert stored(entry.id) == %{"code" => @canary, "note" => "KEPT"}
      end

      history =
        call(key, "read_entry_versions", %{
          input: %{document_id: entry.id, include_changes: true}
        })

      refute refused?(history), inspect(history)
      assert text(history) =~ "KEPT"
      refute text(history) =~ @canary
    end
  end

  describe "an archived type" do
    setup ctx do
      vault = type!(ctx.admin, "vault")
      for name <- ~w(code note), do: field!(ctx.admin, vault, %{name: name, private: true})
      grants = %{ctx.closed.name => []}
      %{vault: vault, restricted: Ash.Seed.update!(user(:editor), %{field_read_grants: grants})}
    end

    defp archive!(type, ctx), do: CMS.destroy_type_definition!(type, actor: ctx.admin)

    test "hides from an editor what it hid before", ctx do
      entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
      archive!(ctx.closed, ctx)

      assert CMS.get_entry!(entry.id, actor: ctx.restricted).custom_fields == %{"note" => "KEPT"}
      assert CMS.get_entry!(entry.id, actor: ctx.editor).custom_fields["code"] == @canary

      # Nor is it returned, or overwritten, by a write.
      saved =
        entry.id
        |> CMS.get_entry!(actor: ctx.restricted)
        |> CMS.update_entry!(%{custom_fields: %{"note" => "NEW"}}, actor: ctx.restricted)

      assert saved.custom_fields == %{"note" => "NEW"}
      assert stored(entry.id) == %{"code" => @canary, "note" => "NEW"}

      assert {:error, _refused} =
               CMS.update_entry(saved, %{custom_fields: %{"code" => "MINE"}},
                 actor: ctx.restricted
               )
    end

    test "answers no question about it", ctx do
      entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
      archive!(ctx.closed, ctx)

      whole = [custom_fields: [eq: %{"code" => @canary, "note" => "KEPT"}]]
      guess = &CMS.list_entries(actor: &1, query: [filter: whole])
      assert {:ok, [_entry]} = guess.(ctx.editor)
      assert {:error, _refused} = guess.(ctx.restricted)

      ask = fn actor ->
        KilnCMS.CMS.Entry
        |> Ash.Query.for_read(:read, %{custom_filter: %{"code" => %{"eq" => @canary}}},
          actor: actor,
          tenant: entry.org_id
        )
        |> Ash.Query.filter(type_definition_id == ^ctx.closed.id)
        |> Ash.read()
      end

      assert {:ok, [_entry]} = ask.(ctx.editor)
      assert {:error, _unknown_field} = ask.(ctx.restricted)
    end

    test "leaves it behind when the entry moves on", ctx do
      entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
      archive!(ctx.closed, ctx)

      entry.id
      |> CMS.get_entry!(actor: ctx.restricted)
      |> CMS.update_entry!(%{type_definition_id: ctx.vault.id}, actor: ctx.restricted)

      assert stored(entry.id) == %{"note" => "KEPT"}
    end

    test "hides it in history, and nothing else", ctx do
      entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
      CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.admin)

      read = fn actor ->
        [actor: actor, query: [filter: [version_source_id: entry.id]]]
        |> CMS.list_entry_versions!()
        |> Enum.flat_map(&List.wrap(&1.changes["custom_fields"]))
      end

      before = read.(ctx.restricted)
      refute inspect(before) =~ @canary
      archive!(ctx.closed, ctx)

      assert Enum.sort(read.(ctx.restricted)) == Enum.sort(before)
      assert inspect(before) =~ "KEPT"
      assert inspect(read.(ctx.editor)) =~ @canary
    end
  end

  test "a field hidden on the old type is not written with the move, right guess or not", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
    restricted = Ash.Seed.update!(user(:editor), %{field_read_grants: %{ctx.closed.name => []}})
    before = stored(entry.id)

    messages =
      for guess <- [@canary, "wrong"] do
        input = %{type_definition_id: ctx.open.id, custom_fields: %{"code" => guess}}

        assert {:error, error} =
                 entry.id
                 |> CMS.get_entry!(actor: restricted)
                 |> CMS.update_entry(input, actor: restricted)

        Enum.map(error.errors, & &1.message)
      end

    assert [[message], [message]] = messages
    assert message =~ "custom_fields.code"
    assert stored(entry.id) == before
  end

  test "an older version of another type is judged by the names of its day", ctx do
    entry = entry!(ctx.admin, ctx.closed, %{"code" => @canary, "note" => "KEPT"})
    moved = CMS.update_entry!(entry, %{type_definition_id: ctx.open.id}, actor: ctx.admin)

    [code] =
      CMS.list_field_definitions!(
        actor: ctx.admin,
        query: [filter: [type_definition_id: ctx.closed.id, name: "code"]]
      )

    CMS.destroy_field_definition!(code, actor: ctx.admin)
    field!(ctx.admin, ctx.closed, %{name: "code"})

    [first | _] =
      CMS.list_entry_versions!(
        actor: ctx.admin,
        query: [filter: [version_source_id: entry.id], sort: [version_inserted_at: :asc]]
      )

    plan =
      KilnCMS.CMS.Changes.RestoreVersion.preview(moved, first.id,
        actor: ctx.editor,
        tenant: entry.org_id
      )

    assert plan.custom_fields == %{"note" => "KEPT"}
    assert plan.dropped == ["code"]
  end
end
