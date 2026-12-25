defmodule KilnCMS.History.RecordBlockEventsTest do
  @moduledoc """
  Every write that changes a page's or post's live `blocks` column records
  events (`KilnCMS.CMS.Changes.RecordBlockEvents`), so that
  `History.replay/3` reproduces the column (decision D14).

  The invariant is asserted after every step, against the row read back, never
  against the record a write returned: that record holds the caller's own
  `blocks` when the write did not touch the column.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RecordBlockEvents
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.History

  defp uniq, do: System.unique_integer([:positive])
  defp slug, do: "rbe-#{uniq()}"
  defp default_org, do: KilnCMS.Accounts.default_org_id()

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "rbe-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp heading(text), do: %{"_type" => "heading", "text" => text, "level" => 2}

  defp columns(text) do
    %{"_type" => "columns", "columns" => [%{"blocks" => [heading(text)]}]}
  end

  # The code interfaces differ only by the type in their name.
  defp cms(type, verb, args), do: apply(CMS, :"#{verb}_#{type}!", args)

  defp restore_version(type, record, version, admin),
    do:
      apply(CMS, :"restore_#{type}_version!", [record, %{version_id: version.id}, [actor: admin]])

  defp save_working_copy(type, record, blocks, admin),
    do:
      apply(CMS, :"save_#{type}_working_copy!", [
        record,
        %{working_blocks: blocks},
        [actor: admin]
      ])

  defp publish_changes(type, record, admin),
    do: apply(CMS, :"publish_#{type}_changes!", [record, %{}, [actor: admin]])

  defp create(type, admin, blocks, opts \\ []) do
    cms(type, :create, [
      %{title: "Doc #{uniq()}", slug: slug(), blocks: blocks},
      Keyword.merge([actor: admin], opts)
    ])
  end

  defp reload(type, record),
    do: cms(type, :get, [record.id, [authorize?: false, tenant: record.org_id]])

  # The row's blocks in the log's form.
  defp stored(type, record),
    do: type |> reload(record) |> Map.fetch!(:blocks) |> TypedBlocks.canonical()

  defp events(type, record),
    do: History.events_for!(type, record.id, actor: History.system(), tenant: record.org_id)

  defp kinds(type, record), do: type |> events(record) |> Enum.map(& &1.kind)

  defp replay(type, record, opts \\ []),
    do: History.replay(type, record.id, Keyword.put(opts, :org_id, record.org_id))

  defp assert_log_matches_row(type, record) do
    replayed = replay(type, record)
    assert replayed == stored(type, record)
    # What a replay hands back is readable as typed blocks, and says the same.
    assert replayed |> TypedBlocks.to_typed() |> TypedBlocks.canonical() == replayed
    record
  end

  # A save without `:update`'s optimistic lock, the way the editor's debounce
  # and the oEmbed worker write. Neither action has a code interface.
  defp write(record, action, blocks, opts) do
    record
    |> Ash.Changeset.for_update(action, %{blocks: blocks}, opts)
    |> Ash.update!()
  end

  defp versions(type, record) do
    lister = if type == :page, do: :list_page_versions!, else: :list_post_versions!

    CMS
    |> apply(lister, [[authorize?: false, tenant: record.org_id]])
    |> Enum.filter(&(&1.version_source_id == record.id))
    |> Enum.sort_by(& &1.version_inserted_at, DateTime)
  end

  # Rewrite the column around the log, as `BlockBackfill`'s `update_all` does.
  defp rewrite_column!(type, record, sql) do
    table = if type == :page, do: "pages", else: "posts"

    %{num_rows: 1} =
      KilnCMS.Repo.query!("UPDATE #{table} SET blocks = #{sql} WHERE id = $1", [
        Ecto.UUID.dump!(record.id)
      ])
  end

  for type <- [:page, :post] do
    describe "#{type}: replay equals the stored blocks" do
      test "after every write of an editing session" do
        type = unquote(type)
        admin = user(:admin)

        doc = create(type, admin, [heading("One"), heading("Two")])
        assert_log_matches_row(type, doc)
        assert kinds(type, doc) == [:snapshot]
        [one, two] = stored(type, doc)

        # Add in the middle.
        doc = cms(type, :update, [doc, %{blocks: [one, heading("New"), two]}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert List.last(kinds(type, doc)) == :block_added
        [one, new, two] = stored(type, doc)

        # Edit one.
        edited = Map.put(one, "text", "One, edited")
        doc = cms(type, :update, [doc, %{blocks: [edited, new, two]}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert List.last(kinds(type, doc)) == :block_updated

        # Reorder.
        doc = cms(type, :update, [doc, %{blocks: [two, edited, new]}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert List.last(kinds(type, doc)) == :blocks_reordered

        # Remove.
        doc = cms(type, :update, [doc, %{blocks: [two, edited]}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert List.last(kinds(type, doc)) == :block_removed

        # Everything at once: remove, edit, move and add in one save.
        again = Map.put(two, "text", "Two, edited")

        doc =
          cms(type, :update, [
            doc,
            %{blocks: [heading("Front"), new, again, heading("Back")]},
            [actor: admin]
          ])

        assert_log_matches_row(type, doc)

        # The editor's autosave.
        doc = write(doc, :autosave, stored(type, doc) ++ [columns("Nested")], actor: admin)
        assert_log_matches_row(type, doc)

        # An edit inside a nested block is an update of its top-level ancestor.
        {before, [container]} = Enum.split(stored(type, doc), -1)

        nested =
          put_in(container, ["columns", Access.at(0), "blocks", Access.at(0), "text"], "Deep")

        count = length(events(type, doc))
        doc = write(doc, :autosave, before ++ [nested], actor: admin)
        assert_log_matches_row(type, doc)

        assert [%{kind: :block_updated, payload: %{"block_id" => id}}] =
                 Enum.drop(events(type, doc), count)

        assert id == container["id"]

        # Publishing writes no block, and records none.
        count = length(events(type, doc))
        doc = cms(type, :publish, [doc, %{}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert length(events(type, doc)) == count

        # A working copy is not the live column: nothing until it is published.
        held = [heading("Held") | stored(type, doc)]
        doc = save_working_copy(type, doc, held, admin)
        assert length(events(type, doc)) == count
        assert_log_matches_row(type, doc)

        doc = publish_changes(type, doc, admin)
        assert length(events(type, doc)) > count
        assert_log_matches_row(type, doc)
        assert [%{"text" => "Held"} | _] = stored(type, doc)

        # Unpublish folds a pending working copy into the row.
        held = stored(type, doc) ++ [heading("Folded")]
        doc = save_working_copy(type, doc, held, admin)
        doc = cms(type, :unpublish, [doc, %{}, [actor: admin]])
        assert_log_matches_row(type, doc)
        assert %{"text" => "Folded"} = List.last(stored(type, doc))

        # Restoring a version writes the blocks from a `before_action` hook.
        [first | _] = versions(type, doc)
        doc = restore_version(type, doc, first, admin)
        assert_log_matches_row(type, doc)
        assert Enum.map(stored(type, doc), & &1["text"]) == ["One", "Two"]

        # And an earlier state is still reachable.
        assert Enum.map(replay(type, doc, upto_seq: 1), & &1["text"]) == ["One", "Two"]
      end

      test "a write built from a stale struct records against the row, not the struct" do
        type = unquote(type)
        admin = user(:admin)

        stale = create(type, admin, [heading("One"), heading("Two")])
        [one, _two] = stored(type, stale)

        # Another writer drops the second block and adds a third.
        cms(type, :update, [stale, %{blocks: [one, heading("Three")]}, [actor: admin]])
        [one, three] = stored(type, stale)

        # No optimistic lock on this action, so the stale struct still writes.
        resolved = Map.put(three, "text", "Three, resolved")
        write(stale, :set_oembed_metadata, [one, resolved], authorize?: false)

        assert_log_matches_row(type, stale)
        assert Enum.map(stored(type, stale), & &1["text"]) == ["One", "Three, resolved"]

        # Judged against the stale struct this would have been a removal of
        # "Two" and an addition; against the row it is one update.
        assert %{kind: :block_updated} = List.last(events(type, stale))

        # A write that leaves the column alone returns the caller's old blocks;
        # the log follows the row.
        count = length(events(type, stale))
        returned = cms(type, :publish, [stale, %{}, [actor: admin]])
        assert Enum.map(TypedBlocks.canonical(returned.blocks), & &1["text"]) == ["One", "Two"]
        assert length(events(type, stale)) == count
        assert_log_matches_row(type, stale)
      end
    end
  end

  describe "what is not recorded" do
    test "a save that leaves the blocks as they are" do
      admin = user(:admin)
      page = create(:page, admin, [heading("Same")])
      blocks = stored(:page, page)

      page = CMS.update_page!(page, %{title: "Renamed"}, actor: admin)
      page = CMS.update_page!(page, %{blocks: blocks, title: "Renamed again"}, actor: admin)

      assert kinds(:page, page) == [:snapshot]
      assert_log_matches_row(:page, page)
    end

    test "a stale struct writing what the row already holds" do
      admin = user(:admin)
      stale = create(:page, admin, [heading("One")])
      [one] = stored(:page, stale)

      CMS.update_page!(stale, %{blocks: [Map.put(one, "text", "A")]}, actor: admin)
      row = stored(:page, stale)
      count = length(events(:page, stale))

      # A change against the stale struct, so it is written, and the same as
      # the row, so there is nothing to record.
      write(stale, :set_oembed_metadata, row, authorize?: false)

      assert stored(:page, stale) == row
      assert length(events(:page, stale)) == count
    end

    test "a document created with no blocks" do
      admin = user(:admin)
      page = CMS.create_page!(%{title: "Empty", slug: slug()}, actor: admin)

      assert events(:page, page) == []
      assert replay(:page, page) == []

      # Its first blocks are one snapshot, not an empty one and an addition.
      page = CMS.update_page!(page, %{blocks: [heading("First")]}, actor: admin)
      assert kinds(:page, page) == [:snapshot]
      assert_log_matches_row(:page, page)
    end

    test "an entry, or any type the log does not name" do
      admin = user(:admin)

      definition =
        CMS.create_type_definition!(
          %{name: "rbe_gadget_#{uniq()}", label: "Gadget", plural_label: "Gadgets"},
          actor: admin,
          tenant: default_org()
        )

      entry =
        CMS.create_entry!(
          %{
            title: "A gadget",
            slug: slug(),
            type_definition_id: definition.id,
            blocks: [heading("Gadget")]
          },
          actor: admin,
          tenant: default_org()
        )

      entry = CMS.update_entry!(entry, %{blocks: [heading("Changed")]}, actor: admin)

      for type <- [:page, :post] do
        assert [] ==
                 History.events_for!(type, entry.id,
                   actor: History.system(),
                   tenant: entry.org_id
                 )
      end

      assert RecordBlockEvents.document_type(CMS.Entry) == nil
      assert RecordBlockEvents.document_type(CMS.Category) == nil
      assert RecordBlockEvents.document_type(CMS.Page) == :page
      assert RecordBlockEvents.document_type(CMS.Post) == :post
    end
  end

  describe "a log that is not at the stored blocks" do
    test "a document that predates the log gets its pre-image as a baseline" do
      admin = user(:admin)
      page = create(:page, admin, [heading("Old")])
      before = stored(:page, page)
      :ok = History.purge_document(:page, page.id, org_id: page.org_id)
      assert events(:page, page) == []

      page = CMS.update_page!(page, %{blocks: before ++ [heading("New")]}, actor: admin)

      assert kinds(:page, page) == [:snapshot, :block_added]
      assert replay(:page, page, upto_seq: 1) == before
      assert_log_matches_row(:page, page)
    end

    test "the baseline is kept when no block id survives the first recorded save" do
      admin = user(:admin)
      page = create(:page, admin, [heading("Old")])
      before = stored(:page, page)
      :ok = History.purge_document(:page, page.id, org_id: page.org_id)

      # No ids sent, as a `body_markdown` or id-less API write: a snapshot of
      # the new list alone would lose what the document held before the log.
      page = CMS.update_page!(page, %{blocks: [heading("New")]}, actor: admin)

      assert kinds(:page, page) == [:snapshot, :snapshot]
      assert replay(:page, page, upto_seq: 1) == before
      assert_log_matches_row(:page, page)
    end

    test "the baseline is kept when the batch is cut to a snapshot by the interval" do
      admin = user(:admin)
      every = RecordBlockEvents.snapshot_every()
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)

      # Pad to `every - 2` with events that carry no head: the log is not at
      # the stored blocks, and the next batch reaches `every`.
      same = %{"block_id" => one["id"], "block" => one}
      fillers = List.duplicate({:block_updated, same}, every - 3)
      {:ok, _} = History.record_batch(:page, page.id, fillers, after_seq: 1, org_id: page.org_id)

      page = CMS.update_page!(page, %{blocks: [Map.put(one, "text", "A")]}, actor: admin)

      assert [%{kind: :snapshot, seq: first}, %{kind: :snapshot, seq: ^every}] =
               Enum.take(events(:page, page), -2)

      assert first == every - 1
      assert replay(:page, page, upto_seq: first) == [one]
      assert_log_matches_row(:page, page)
    end

    test "a column rewritten around the log is caught at the next save" do
      admin = user(:admin)
      page = create(:page, admin, [heading("One"), heading("Two"), heading("Three")])

      # Keeps the first block only; the log still says three.
      rewrite_column!(:page, page, "blocks[1:1]")
      rewritten = stored(:page, page)
      assert [%{"text" => "One"}] = rewritten
      refute replay(:page, page) == rewritten

      page = reload(:page, page)
      page = CMS.update_page!(page, %{blocks: rewritten ++ [heading("Four")]}, actor: admin)

      assert kinds(:page, page) == [:snapshot, :snapshot, :block_added]
      assert replay(:page, page, upto_seq: 2) == rewritten
      assert_log_matches_row(:page, page)

      # Back in step: the next save is a plain diff.
      page = CMS.update_page!(page, %{blocks: rewritten}, actor: admin)
      assert List.last(kinds(:page, page)) == :block_removed
      assert_log_matches_row(:page, page)
    end

    test "an event appended without a head is treated the same way" do
      admin = user(:admin)
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)

      {:ok, _} =
        History.record(:page, page.id, :block_removed, %{"block_id" => one["id"]},
          org_id: page.org_id
        )

      assert replay(:page, page) == []

      page = CMS.update_page!(page, %{blocks: [one, heading("Two")]}, actor: admin)
      assert_log_matches_row(:page, page)
    end
  end

  describe "a snapshot instead of a diff" do
    test "when no block id survives the write" do
      admin = user(:admin)
      page = create(:page, admin, [heading("One"), heading("Two")])

      # No ids sent: every block is minted a new one.
      page = CMS.update_page!(page, %{blocks: [heading("One"), heading("Two")]}, actor: admin)

      assert kinds(:page, page) == [:snapshot, :snapshot]
      assert_log_matches_row(:page, page)
    end

    test "when an event would land on a multiple of the snapshot interval" do
      admin = user(:admin)
      every = RecordBlockEvents.snapshot_every()
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)
      fill_log_to(page, every - 2, [one])

      # seq every - 1: an ordinary event.
      page = CMS.update_page!(page, %{blocks: [Map.put(one, "text", "A")]}, actor: admin)
      assert %{kind: :block_updated, seq: seq} = List.last(events(:page, page))
      assert seq == every - 1

      # seq every: the same kind of edit, as a snapshot.
      page = CMS.update_page!(page, %{blocks: [Map.put(one, "text", "B")]}, actor: admin)
      assert %{kind: :snapshot, seq: ^every} = List.last(events(:page, page))
      assert_log_matches_row(:page, page)
    end

    test "when a later event of the batch would, the whole batch is one snapshot" do
      admin = user(:admin)
      every = RecordBlockEvents.snapshot_every()
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)
      fill_log_to(page, every - 2, [one])

      # An update and an addition: seq every - 1 and every.
      blocks = [Map.put(one, "text", "A"), heading("Two")]
      page = CMS.update_page!(page, %{blocks: blocks}, actor: admin)

      assert %{kind: :snapshot, seq: seq} = List.last(events(:page, page))
      assert seq == every - 1
      assert length(events(:page, page)) == every - 1
      assert_log_matches_row(:page, page)
    end
  end

  # Pad a document's log with events that change nothing, up to `seq`, leaving
  # its head at `blocks` so the next save is not taken for a rewritten column.
  defp fill_log_to(page, seq, [block] = blocks) do
    %{seq: from} = History.latest(:page, page.id, page.org_id)
    same = %{"block_id" => block["id"], "block" => block}

    fillers =
      List.duplicate({:block_updated, same}, seq - from - 1) ++
        [{:block_updated, Map.put(same, "head", History.digest(blocks))}]

    {:ok, _} =
      History.record_batch(:page, page.id, fillers, after_seq: from, org_id: page.org_id)

    assert %{seq: ^seq} = History.latest(:page, page.id, page.org_id)
    assert_log_matches_row(:page, page)
  end

  describe "the head" do
    test "the last event of a batch carries the digest of the blocks it leaves" do
      admin = user(:admin)
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)

      assert [%{payload: %{"head" => head}}] = events(:page, page)
      assert head == History.digest([one])
      assert %{seq: 1, head: ^head} = History.latest(:page, page.id, page.org_id)

      # Two events; only the batch's last has to say where it ends.
      blocks = [Map.put(one, "text", "Edited"), heading("Two")]
      page = CMS.update_page!(page, %{blocks: blocks}, actor: admin)

      assert [_snapshot, %{kind: :block_updated}, %{kind: :block_added, payload: payload}] =
               events(:page, page)

      assert payload["head"] == History.digest(stored(:page, page))
    end

    test "the digest does not depend on key order" do
      assert History.digest([%{"a" => 1, "b" => %{"c" => 2, "d" => [%{"e" => 3, "f" => 4}]}}]) ==
               History.digest([%{"b" => %{"d" => [%{"f" => 4, "e" => 3}], "c" => 2}, "a" => 1}])

      refute History.digest([%{"a" => 1}]) == History.digest([%{"a" => 2}])
    end
  end

  describe "who an event is attributed to" do
    test "the user who made the write" do
      admin = user(:admin)
      editor = user(:editor)

      page = create(:page, admin, [heading("One")])
      page = CMS.update_page!(page, %{blocks: [heading("By the editor")]}, actor: editor)

      assert [admin.id, editor.id] == Enum.map(events(:page, page), & &1.actor_id)
    end

    test "nobody, for a write no user made" do
      admin = user(:admin)
      page = create(:page, admin, [heading("One")])
      [one] = stored(:page, page)

      write(page, :set_oembed_metadata, [Map.put(one, "text", "Resolved")], authorize?: false)

      write(page, :set_oembed_metadata, [Map.put(one, "text", "By a worker")],
        actor: KilnCMS.SystemActor.new(:oembed),
        authorize?: false
      )

      assert [admin.id, nil, nil] == Enum.map(events(:page, page), & &1.actor_id)
    end

    # An API key acts as its owner (the same `User`, marked in metadata), and
    # the events are the owner's, as the version rows are.
    test "the key's owner, for a write through an API key" do
      admin = user(:admin)

      key =
        KilnCMS.Accounts.mint_api_key!(
          admin.id,
          "Block events",
          DateTime.add(DateTime.utc_now(), 30, :day),
          %{access: :read_write},
          actor: admin
        )

      key_actor = Ash.Resource.set_metadata(admin, %{using_api_key?: true, api_key: key})

      page = create(:page, key_actor, [heading("One")])

      assert [admin.id] == Enum.map(events(:page, page), & &1.actor_id)
    end
  end

  test "events carry the document's organization" do
    admin = user(:admin)
    other = org("rbe-other")

    page = create(:page, admin, [heading("Elsewhere")], tenant: other.id)
    assert page.org_id == other.id

    assert [%{kind: :snapshot}] =
             History.events_for!(:page, page.id, actor: History.system(), tenant: other.id)

    assert [] ==
             History.events_for!(:page, page.id, actor: History.system(), tenant: default_org())

    page = CMS.update_page!(page, %{blocks: [heading("Changed")]}, actor: admin, tenant: other.id)
    assert_log_matches_row(:page, page)
  end

  describe "purge" do
    defp trashed(page) do
      [trashed] =
        CMS.list_trashed_pages!(
          authorize?: false,
          tenant: page.org_id,
          query: [filter: [id: page.id]]
        )

      trashed
    end

    test "deletes the document's events and leaves every other document's" do
      admin = user(:admin)
      gone = create(:page, admin, [heading("Gone")])
      kept = create(:page, admin, [heading("Kept")])
      post = create(:post, admin, [heading("A post")])

      # Trashing is not purging: a restore needs the history.
      CMS.destroy_page!(gone, actor: admin)
      assert kinds(:page, gone) == [:snapshot]

      CMS.purge_page!(trashed(gone), actor: admin)

      assert events(:page, gone) == []
      assert kinds(:page, kept) == [:snapshot]
      assert kinds(:post, post) == [:snapshot]
    end

    test "fails closed: a purge that cannot delete the events does not happen" do
      admin = user(:admin)
      page = create(:page, admin, [heading("Held")])

      CMS.destroy_page!(page, actor: admin)
      trashed = trashed(page)

      assert_raise Ash.Error.Forbidden, fn ->
        History.with_actor(nil, fn -> CMS.purge_page!(trashed, actor: admin) end)
      end

      assert kinds(:page, page) == [:snapshot]
      assert trashed(page).id == page.id
    end
  end

  test "a failed append fails the save" do
    admin = user(:admin)
    page = create(:page, admin, [heading("One")])
    before = stored(:page, page)

    assert_raise Ash.Error.Forbidden, fn ->
      History.with_actor(nil, fn ->
        CMS.update_page!(page, %{blocks: [heading("Never stored")]}, actor: admin)
      end)
    end

    assert stored(:page, page) == before
    assert kinds(:page, page) == [:snapshot]
  end

  test "record_batch/4 stops at the first event it cannot append" do
    org_id = default_org()
    id = Ash.UUID.generate()
    snapshot = {:snapshot, %{"blocks" => []}}

    assert {:ok, [%{seq: 1}]} =
             History.record_batch(:page, id, [snapshot], after_seq: 0, org_id: org_id)

    # Sequence number 1 is taken: no retry, and nothing after it is tried.
    assert {:error, _} =
             History.record_batch(:page, id, [snapshot, snapshot], after_seq: 0, org_id: org_id)

    assert [%{seq: 1}] = History.events_for!(:page, id, actor: History.system(), tenant: org_id)
  end
end
