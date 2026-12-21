defmodule KilnCMSWeb.EntryTypeChangeTest do
  @moduledoc """
  An entry moved to another dynamic type takes along only the custom fields its
  old type publicly declares (`Changes.LeaveOldTypeFields`), whoever moves it:
  a key the two types share can be private in the one and public in the other.
  History judges each version by the type the entry had then.

  `closed` declares `code` private, `open` declares it public.
  """
  # async: false — the reads go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3, text: 1, refused?: 1]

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
end
