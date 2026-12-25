defmodule KilnCMS.History.StrictTenancyTest do
  @moduledoc """
  The History API under strict tenancy (#419, the production default), where a
  tenant-less read of `DocumentEvent` is refused outright.

  `History.record/5`'s sequence read used to run with no tenant at all, so on
  a strict build every append raised `TenantRequired` before it was written
  (#1659 moved it under the document's own org). The main suite compiles
  fail-open and cannot see that, so this runs on the strict CI leg only.
  """
  use KilnCMS.DataCase, async: true

  @moduletag :strict_tenancy

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.History

  test "record/5 and replay/3 work under the document's own org" do
    org_id = org("history-strict").id
    id = Ash.UUID.generate()

    assert {:ok, %{seq: 1}} =
             History.record(:page, id, :snapshot, %{"blocks" => [%{"id" => "a"}]}, org_id: org_id)

    assert {:ok, %{seq: 2}} =
             History.record(:page, id, :block_added, %{"block" => %{"id" => "b"}, "index" => 1},
               org_id: org_id
             )

    assert ["a", "b"] == Enum.map(History.replay(:page, id, org_id: org_id), & &1["id"])
  end

  test "the erasure sweep runs org by org" do
    org_id = org("history-strict-erase").id
    id = Ash.UUID.generate()
    erased = Ash.UUID.generate()

    {:ok, _} =
      History.record(:page, id, :snapshot, %{"blocks" => []}, org_id: org_id, actor_id: erased)

    assert :ok = History.anonymize_actor(erased)

    assert [%{actor_id: nil}] =
             History.events_for!(:page, id, actor: History.system(), tenant: org_id)
  end

  test "a page's saves are recorded, and its purge deletes them, under its org" do
    org_id = KilnCMS.Accounts.default_org_id()

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "history-strict-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    opts = [actor: admin, tenant: org_id]
    heading = %{"_type" => "heading", "text" => "One", "level" => 2}

    page =
      KilnCMS.CMS.create_page!(
        %{
          title: "Strict",
          slug: "history-strict-#{System.unique_integer([:positive])}",
          blocks: [heading]
        },
        opts
      )

    [one] = History.replay(:page, page.id, org_id: org_id)
    page = KilnCMS.CMS.update_page!(page, %{blocks: [Map.put(one, "text", "Two")]}, opts)

    assert [%{"text" => "Two"}] = History.replay(:page, page.id, org_id: org_id)

    assert [:snapshot, :block_updated] =
             :page
             |> History.events_for!(page.id, actor: History.system(), tenant: org_id)
             |> Enum.map(& &1.kind)

    assert :ok = History.purge_document(:page, page.id, org_id: org_id)
    assert [] = History.events_for!(:page, page.id, actor: History.system(), tenant: org_id)
  end

  test "an entry's saves are recorded, replayed, pruned and purged under its own org" do
    org_id = org("history-strict-entry").id

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "history-strict-entry-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    opts = [actor: admin, tenant: org_id]
    heading = %{"_type" => "heading", "text" => "One", "level" => 2}

    definition =
      KilnCMS.CMS.create_type_definition!(
        %{name: "strict_gadget_#{System.unique_integer([:positive])}", label: "Gadget"},
        opts
      )

    entry =
      KilnCMS.CMS.ContentTypes.create!(
        definition.name,
        %{
          title: "Strict",
          slug: "history-strict-#{System.unique_integer([:positive])}",
          blocks: [heading]
        },
        opts
      )

    assert entry.org_id == org_id

    events = fn ->
      History.events_for!(:entry, entry.id, actor: History.system(), tenant: org_id)
    end

    [one] = History.replay(:entry, entry.id, org_id: org_id)
    entry = KilnCMS.CMS.update_entry!(entry, %{blocks: [Map.put(one, "text", "Two")]}, opts)

    assert [%{"text" => "Two"}] = History.replay(:entry, entry.id, org_id: org_id)
    assert [:snapshot, :block_updated] = Enum.map(events.(), & &1.kind)

    # A document that predates the log: its first save reads no events, under
    # its org, and baselines.
    assert :ok = History.purge_document(:entry, entry.id, org_id: org_id)
    assert [] = events.()
    [two] = KilnCMS.CMS.TypedBlocks.canonical(entry.blocks)
    entry = KilnCMS.CMS.update_entry!(entry, %{blocks: [Map.put(two, "text", "Three")]}, opts)
    assert [:snapshot, :block_updated] = Enum.map(events.(), & &1.kind)
    assert [%{"text" => "Two"}] = History.replay(:entry, entry.id, org_id: org_id, upto_seq: 1)
    assert [%{"text" => "Three"}] = History.replay(:entry, entry.id, org_id: org_id)

    assert {:ok, 0} = History.prune(org_id: org_id)

    KilnCMS.CMS.destroy_entry!(entry, opts)

    [trashed] =
      KilnCMS.CMS.list_trashed_entries!(Keyword.put(opts, :query, filter: [id: entry.id]))

    KilnCMS.CMS.purge_entry!(trashed, opts)
    assert [] = events.()
  end

  test "the retention prune runs org by org, under each document's own org" do
    org_id = org("history-strict-prune").id
    other_id = org("history-strict-prune-other").id
    old = DateTime.add(DateTime.utc_now(), -120 * 86_400, :second)

    seed = fn org_id ->
      id = Ash.UUID.generate()

      for {kind, seq, at} <- [
            {:block_added, 1, old},
            {:snapshot, 2, old},
            {:block_added, 3, DateTime.utc_now()}
          ] do
        Ash.Seed.seed!(KilnCMS.History.DocumentEvent, %{
          org_id: org_id,
          document_type: :page,
          document_id: id,
          seq: seq,
          kind: kind,
          payload: %{"blocks" => [], "block" => %{"id" => "b#{seq}"}},
          inserted_at: at
        })
      end

      id
    end

    seqs = fn id, org_id ->
      :page
      |> History.events_for!(id, actor: History.system(), tenant: org_id)
      |> Enum.map(& &1.seq)
    end

    id = seed.(org_id)
    other = seed.(other_id)

    assert {:ok, 1} = History.prune(org_id: org_id)
    assert seqs.(id, org_id) == [2, 3]
    assert seqs.(other, other_id) == [1, 2, 3]

    # Every org, with no tenant named by the caller.
    assert {:ok, 1} = History.prune()
    assert seqs.(other, other_id) == [2, 3]
    assert [%{"id" => "b3"}] = History.replay(:page, other, org_id: other_id)
  end
end
