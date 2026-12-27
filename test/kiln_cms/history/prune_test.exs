defmodule KilnCMS.History.PruneTest do
  @moduledoc """
  Block event retention (`KilnCMS.History.prune/1`, `History.PruneWorker`): a
  document's events below its newest snapshot older than the window are
  deleted, and that snapshot and everything after it are kept.

  The assertions are on what a prune must not change as much as on what it
  deletes: the current replay, the replay at the kept snapshot, the newest
  sequence number, and every document the rule does not reach.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.History
  alias KilnCMS.History.DocumentEvent
  alias KilnCMS.History.PruneWorker

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])
  defp default_org, do: KilnCMS.Accounts.default_org_id()
  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "prune-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # A document's log, written straight to the table with its dates: `spec` is
  # `{kind, days_ago}` per event, numbered from 1. Each snapshot holds one
  # block named after its seq, and each `:block_added` adds one, so a replay
  # says which events it folded.
  defp log(spec, org_id \\ default_org(), type \\ :page) do
    id = Ash.UUID.generate()

    for {{kind, age}, seq} <- Enum.with_index(spec, 1) do
      Ash.Seed.seed!(DocumentEvent, %{
        org_id: org_id,
        document_type: type,
        document_id: id,
        seq: seq,
        kind: kind,
        payload: payload(kind, seq),
        inserted_at: days_ago(age)
      })
    end

    %{id: id, org_id: org_id, type: type}
  end

  defp payload(:snapshot, seq), do: %{"blocks" => [%{"id" => "s#{seq}"}]}
  defp payload(:block_added, seq), do: %{"block" => %{"id" => "a#{seq}"}}

  defp seqs(doc) do
    doc.type
    |> History.events_for!(doc.id, actor: History.system(), tenant: doc.org_id)
    |> Enum.map(& &1.seq)
  end

  defp replay(doc, opts \\ []),
    do: History.replay(doc.type, doc.id, Keyword.put(opts, :org_id, doc.org_id))

  describe "prune/1" do
    test "deletes a document's events below its newest old-enough snapshot, and only those" do
      # Snapshots at 1, 4 and 7; the one at 4 is the newest older than 90 days.
      doc =
        log([
          {:snapshot, 300},
          {:block_added, 290},
          {:block_added, 280},
          {:snapshot, 120},
          {:block_added, 110},
          {:block_added, 60},
          {:snapshot, 30},
          {:block_added, 1}
        ])

      now = replay(doc)
      at_kept = replay(doc, upto_seq: 4)
      after_kept = replay(doc, upto_seq: 6)
      latest = History.latest(doc.type, doc.id, doc.org_id)

      assert {:ok, 3} = History.prune()

      assert seqs(doc) == [4, 5, 6, 7, 8]
      assert replay(doc) == now
      assert replay(doc, upto_seq: 4) == at_kept
      assert replay(doc, upto_seq: 6) == after_kept
      assert History.latest(doc.type, doc.id, doc.org_id) == latest

      # Before the kept snapshot there is nothing left to fold.
      assert replay(doc, upto_seq: 3) == []

      # Idempotent.
      assert {:ok, 0} = History.prune()
      assert seqs(doc) == [4, 5, 6, 7, 8]
    end

    test "prunes the events of a content type the project no longer compiles" do
      # Its stored name is no atom in this VM, so the row cannot load through
      # the `document_type` attribute: built at runtime to keep it that way.
      gone = "gone_type_" <> Integer.to_string(uniq())
      doc = log([{:block_added, 200}, {:snapshot, 100}, {:block_added, 10}])
      id = Ecto.UUID.dump!(doc.id)

      KilnCMS.Repo.query!(
        "UPDATE document_events SET document_type = $1 WHERE document_id = $2",
        [gone, id]
      )

      # A neighbour of a known type in the same org is still pruned with it.
      neighbour = log([{:block_added, 200}, {:snapshot, 100}, {:block_added, 10}])

      assert {:ok, 2} = History.prune()

      assert %{rows: [[2], [3]]} =
               KilnCMS.Repo.query!(
                 "SELECT seq FROM document_events WHERE document_id = $1 ORDER BY seq",
                 [id]
               )

      assert seqs(neighbour) == [2, 3]
    end

    test "each document is judged by its own snapshots, in its own org" do
      other = org("prune-other")

      pruned = log([{:block_added, 200}, {:snapshot, 100}, {:block_added, 10}])
      # Same org: its only snapshot is the first event, so nothing is below it.
      first_only = log([{:snapshot, 200}, {:block_added, 150}, {:block_added, 100}])
      # Same org: old events, but its later snapshot is inside the window.
      recent = log([{:snapshot, 200}, {:block_added, 150}, {:snapshot, 10}])
      # A post with the page's dates is a document of its own.
      post =
        log([{:block_added, 200}, {:snapshot, 100}, {:block_added, 10}], default_org(), :post)

      # Another org's, pruned by its own rule.
      elsewhere = log([{:block_added, 200}, {:block_added, 150}, {:snapshot, 100}], other.id)
      untouched = log([{:block_added, 200}, {:snapshot, 10}], other.id)

      assert {:ok, 2} = History.prune(org_id: default_org(), older_than: days_ago(90))

      assert seqs(pruned) == [2, 3]
      assert seqs(post) == [2, 3]
      assert seqs(first_only) == [1, 2, 3]
      assert seqs(recent) == [1, 2, 3]
      # Not this org's run.
      assert seqs(elsewhere) == [1, 2, 3]

      assert {:ok, 2} = History.prune(org_id: other.id)
      assert seqs(elsewhere) == [3]
      assert seqs(untouched) == [1, 2]
    end

    test "a document with no snapshot older than the window loses nothing, however old" do
      no_snapshot = log([{:block_added, 900}, {:block_added, 800}])
      young_snapshot = log([{:block_added, 900}, {:snapshot, 89}, {:block_added, 1}])

      assert {:ok, 0} = History.prune()

      assert seqs(no_snapshot) == [1, 2]
      assert seqs(young_snapshot) == [1, 2, 3]
    end

    test "a window of 0 keeps everything, and the window can be given" do
      doc = log([{:block_added, 900}, {:snapshot, 400}, {:block_added, 1}])

      assert {:ok, 0} = History.prune(retention_days: 0)
      assert seqs(doc) == [1, 2, 3]

      # Older than the snapshot: nothing is old enough.
      assert {:ok, 0} = History.prune(retention_days: 500)
      assert {:ok, 0} = History.prune(older_than: days_ago(401))
      assert seqs(doc) == [1, 2, 3]

      assert {:ok, 1} = History.prune(retention_days: 399)
      assert seqs(doc) == [2, 3]
    end

    test "the default window is 90 days" do
      assert History.default_retention_days() == 90
      assert History.retention_days() == 90
    end

    test "more events than one delete takes are all removed" do
      doc = log(List.duplicate({:block_added, 200}, 11) ++ [{:snapshot, 100}, {:block_added, 1}])
      other = log(List.duplicate({:block_added, 200}, 5) ++ [{:snapshot, 100}])
      # More old snapshots than one page of the lookup holds, too.
      small = for _ <- 1..5, do: log([{:block_added, 200}, {:snapshot, 100}])

      assert {:ok, 21} = History.prune(chunk_size: 3)

      assert seqs(doc) == [12, 13]
      assert seqs(other) == [6]
      for doc <- small, do: assert(seqs(doc) == [2])
    end

    test "the save after a prune is a plain diff at the next sequence number" do
      admin = user(:admin)
      heading = fn text -> %{"_type" => "heading", "text" => text, "level" => 2} end

      page =
        CMS.create_page!(
          %{title: "Pruned", slug: "prune-#{uniq()}", blocks: [heading.("One")]},
          actor: admin
        )

      doc = %{id: page.id, org_id: page.org_id, type: :page}

      # Unidentified blocks get fresh ids, which makes the save a snapshot.
      page = CMS.update_page!(page, %{blocks: [heading.("Two")]}, actor: admin)
      [two] = replay(doc)
      page = CMS.update_page!(page, %{blocks: [Map.put(two, "text", "Three")]}, actor: admin)
      assert seqs(doc) == [1, 2, 3]

      # Age the first two; the snapshot at 2 is now old enough.
      KilnCMS.Repo.query!(
        "UPDATE document_events SET inserted_at = $1 WHERE document_id = $2 AND seq <= 2",
        [days_ago(120), Ecto.UUID.dump!(page.id)]
      )

      before = replay(doc)
      assert {:ok, 1} = History.prune()
      assert seqs(doc) == [2, 3]
      assert replay(doc) == before

      [three] = before
      blocks = [three, heading.("Four")]
      page = CMS.update_page!(page, %{blocks: blocks}, actor: admin)

      assert [_, _, %{seq: 4, kind: :block_added}] =
               History.events_for!(:page, page.id, actor: History.system(), tenant: page.org_id)

      stored =
        page.id
        |> CMS.get_page!(authorize?: false, tenant: page.org_id)
        |> Map.fetch!(:blocks)
        |> TypedBlocks.canonical()

      assert replay(doc) == stored
      assert Enum.map(stored, & &1["text"]) == ["Three", "Four"]
    end

    test "an entry's log is pruned like a page's, and its next save follows on" do
      admin = user(:admin)
      opts = [actor: admin, tenant: org("prune-entries").id]
      heading = fn text -> %{"_type" => "heading", "text" => text, "level" => 2} end

      definition =
        CMS.create_type_definition!(%{name: "prune_gadget_#{uniq()}", label: "Gadget"}, opts)

      entry =
        CMS.ContentTypes.create!(
          definition.name,
          %{title: "Pruned", slug: "prune-#{uniq()}", blocks: [heading.("One")]},
          opts
        )

      doc = %{id: entry.id, org_id: entry.org_id, type: :entry}

      entry = CMS.update_entry!(entry, %{blocks: [heading.("Two")]}, opts)
      [two] = replay(doc)
      entry = CMS.update_entry!(entry, %{blocks: [Map.put(two, "text", "Three")]}, opts)
      assert seqs(doc) == [1, 2, 3]

      KilnCMS.Repo.query!(
        "UPDATE document_events SET inserted_at = $1 WHERE document_id = $2 AND seq <= 2",
        [days_ago(120), Ecto.UUID.dump!(entry.id)]
      )

      before = replay(doc)
      assert {:ok, 1} = History.prune(org_id: entry.org_id)
      assert seqs(doc) == [2, 3]
      assert replay(doc) == before

      [three] = before
      entry = CMS.update_entry!(entry, %{blocks: [three, heading.("Four")]}, opts)

      assert [_, _, %{seq: 4, kind: :block_added}] =
               History.events_for!(:entry, entry.id,
                 actor: History.system(),
                 tenant: entry.org_id
               )

      stored =
        entry.id
        |> CMS.get_entry!(authorize?: false, tenant: entry.org_id)
        |> Map.fetch!(:blocks)
        |> TypedBlocks.canonical()

      assert replay(doc) == stored
      assert Enum.map(stored, & &1["text"]) == ["Three", "Four"]
    end
  end

  describe "who may prune" do
    test "no person, admin included, may delete an event through :prune" do
      doc = log([{:block_added, 200}, {:snapshot, 100}])

      [event | _] =
        History.events_for!(doc.type, doc.id, actor: History.system(), tenant: doc.org_id)

      for actor <- [nil, user(:viewer), user(:editor), user(:admin)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 History.prune_event(event, actor: actor, tenant: doc.org_id)
      end

      assert seqs(doc) == [1, 2]
    end

    test "the prune's reads are the system actor's and an admin's, nobody else's" do
      doc = log([{:block_added, 200}, {:snapshot, 100}])
      opts = [tenant: doc.org_id, authorize_with: :error]

      for actor <- [History.system(), user(:admin)] do
        assert [%{seq: 2}] = History.old_snapshots!(days_ago(90), [actor: actor] ++ opts)

        assert [%{seq: 1}] =
                 History.events_below!(to_string(doc.type), doc.id, 2, [actor: actor] ++ opts)
      end

      for actor <- [nil, user(:editor), KilnCMS.SystemActor.new(:accounts)] do
        assert_raise Ash.Error.Forbidden, fn ->
          History.old_snapshots!(days_ago(90), [actor: actor] ++ opts)
        end

        assert_raise Ash.Error.Forbidden, fn ->
          History.events_below!(to_string(doc.type), doc.id, 2, [actor: actor] ++ opts)
        end
      end
    end

    test "fails closed: a lost grant raises instead of pruning nothing" do
      doc = log([{:block_added, 200}, {:snapshot, 100}])

      for actor <- [nil, user(:admin), KilnCMS.SystemActor.new(:accounts)] do
        log =
          capture_log(fn ->
            assert_raise RuntimeError, ~r/document event prune incomplete/, fn ->
              History.with_actor(actor, fn -> History.prune() end)
            end
          end)

        assert log =~ "document event prune failed for org"
      end

      assert seqs(doc) == [1, 2]
    end

    test "one org's failure does not leave the others unpruned" do
      spec = [{:block_added, 200}, {:snapshot, 100}]
      first = log(spec, org("prune-first").id)
      last = log(spec, org("prune-last").id)
      ours = log(spec)

      # An org whose read raises, between two that prune: an id that is no
      # uuid cannot be a tenant. (A stored type with no atom used to do this,
      # and no longer stops anything.)
      broken = "not-an-org-id"
      orgs = [first.org_id, broken, last.org_id, ours.org_id]

      message =
        assert_raise RuntimeError, ~r/document event prune incomplete/, fn ->
          History.prune(org_id: orgs)
        end

      assert message.message =~ broken
      refute message.message =~ first.org_id

      for doc <- [first, last, ours], do: assert(seqs(doc) == [2])
    end
  end

  describe "PruneWorker" do
    test "prunes on the configured window and logs the count" do
      doc = log([{:block_added, 200}, {:block_added, 150}, {:snapshot, 100}, {:block_added, 1}])

      previous = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :info], fn ->
          assert :ok = perform_job(PruneWorker, %{})
        end)

      assert seqs(doc) == [3, 4]
      assert log =~ "block events past retention"
    end

    test "raises when the prune cannot run, so the job shows as failed" do
      doc = log([{:block_added, 200}, {:snapshot, 100}])

      assert_raise RuntimeError, ~r/document event prune incomplete/, fn ->
        History.with_actor(nil, fn -> perform_job(PruneWorker, %{}) end)
      end

      assert seqs(doc) == [1, 2]
    end

    test "is on the crontab daily by default, once at a time" do
      assert Application.fetch_env!(:kiln_cms, :document_event_prune_cron) == "10 4 * * *"

      cron = Keyword.fetch!(KilnCMS.Application.oban_config(), :plugins)
      assert {Oban.Plugins.Cron, opts} = List.keyfind(cron, Oban.Plugins.Cron, 0)
      assert List.keymember?(opts[:crontab], PruneWorker, 1)

      assert PruneWorker.__opts__()[:max_attempts] == 1
      assert PruneWorker.__opts__()[:unique][:period] == :infinity
    end
  end
end
