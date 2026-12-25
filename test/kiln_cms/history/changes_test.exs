defmodule KilnCMS.History.ChangesTest do
  @moduledoc """
  `KilnCMS.History.Changes.list/2` groups a document's events into saves, and
  `KilnCMS.History.changes/3` reads them for one document of one organization
  without loading a payload.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.History
  alias KilnCMS.History.Changes

  @at ~U[2026-01-02 03:04:05.000000Z]

  # Newest first, as `History.changes/3` reads them: `{seq, kind, head?}`.
  defp events(specs, actor_id \\ nil) do
    for {seq, kind, head?} <- specs do
      %{
        seq: seq,
        kind: kind,
        head: if(head?, do: "digest-#{seq}"),
        actor_id: actor_id,
        inserted_at: DateTime.add(@at, seq, :second)
      }
    end
  end

  defp list(specs, opts \\ []),
    do: Changes.list(events(specs), Keyword.merge([limit: 30, complete?: true], opts))

  describe "list/2" do
    test "no events is no saves" do
      assert list([]) == %{saves: [], older: :none}
    end

    test "one save per head, newest first, counted by kind" do
      assert %{saves: [third, second, first], older: :none} =
               list([
                 {7, :blocks_reordered, true},
                 {6, :block_removed, false},
                 {5, :block_added, false},
                 {4, :block_updated, false},
                 {3, :block_updated, false},
                 {2, :block_updated, true},
                 {1, :snapshot, true}
               ])

      assert %{seq: 7, added: 1, removed: 1, updated: 2, reordered?: true, replaced?: false} =
               third

      assert third.at == DateTime.add(@at, 7, :second)

      assert %{seq: 2, added: 0, removed: 0, updated: 1, reordered?: false, replaced?: false} =
               second

      assert %{seq: 1, replaced?: true, updated: 0} = first
    end

    test "a baseline snapshot ahead of block events is not what the save did" do
      assert %{saves: [%{seq: 2, updated: 1, replaced?: false}]} =
               list([{2, :block_updated, true}, {1, :snapshot, false}])
    end

    test "a save of two snapshots is a whole copy" do
      assert %{saves: [%{seq: 2, replaced?: true}]} =
               list([{2, :snapshot, true}, {1, :snapshot, false}])
    end

    test "the save carries its head event's actor" do
      id = Ecto.UUID.generate()

      assert %{saves: [%{actor_id: ^id}]} =
               Changes.list(events([{1, :snapshot, true}], id), limit: 30, complete?: true)
    end

    test "events after the newest head belong to no save" do
      assert %{saves: [%{seq: 1}]} =
               list([{3, :block_added, false}, {2, :block_updated, false}, {1, :snapshot, true}])

      assert %{saves: []} = list([{1, :block_added, false}])
    end

    test "the limit cuts the list and says so" do
      assert %{saves: [%{seq: 3}, %{seq: 2}], older: :more} =
               list([{3, :block_updated, true}, {2, :block_updated, true}, {1, :snapshot, true}],
                 limit: 2
               )
    end

    test "a read that was cut off leaves out the oldest group, which may be half a save" do
      assert %{saves: [%{seq: 5}], older: :more} =
               list(
                 [{5, :block_updated, true}, {4, :snapshot, true}, {3, :block_added, false}],
                 complete?: false
               )
    end

    test "a save with no snapshot under it, left by a prune that stopped halfway, is not listed" do
      # The prune was deleting below the snapshot at 40 and got as far as 37.
      assert %{saves: [%{seq: 41}, %{seq: 40}], older: :pruned} =
               list([
                 {41, :block_updated, true},
                 {40, :snapshot, true},
                 {39, :block_added, true},
                 {38, :block_updated, true}
               ])

      # Nothing left to replay from at all.
      assert %{saves: [], older: :pruned} =
               list([{39, :block_added, true}, {38, :block_updated, true}])
    end

    test "a log that no longer starts at 1 was pruned" do
      assert %{saves: [%{seq: 41}, %{seq: 40}], older: :pruned} =
               list([{41, :block_updated, true}, {40, :snapshot, true}])
    end
  end

  describe "History.changes/3" do
    defp heading(text), do: %{"_type" => "heading", "text" => text, "level" => 2}

    defp admin do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "changes-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })
    end

    defp stored(page) do
      CMS.get_page!(page.id, authorize?: false, tenant: page.org_id).blocks
      |> TypedBlocks.canonical()
    end

    test "lists a page's saves newest first, and each replays at its seq" do
      admin = admin()

      page =
        CMS.create_page!(
          %{
            title: "Doc",
            slug: "chg-#{System.unique_integer([:positive])}",
            blocks: [heading("One")]
          },
          actor: admin
        )

      [one] = stored(page)

      page =
        CMS.update_page!(page, %{blocks: [Map.put(one, "text", "One, edited"), heading("Two")]},
          actor: admin
        )

      assert %{saves: [second, first], older: :none} =
               History.changes(:page, page.id, org_id: page.org_id)

      assert %{updated: 1, added: 1, replaced?: false, actor_id: actor_id} = second
      assert actor_id == admin.id
      assert %{replaced?: true, seq: 1} = first
      assert %DateTime{} = second.at

      assert [%{"text" => "One"}] =
               History.replay(:page, page.id, upto_seq: first.seq, org_id: page.org_id)

      assert [%{"text" => "One, edited"}, %{"text" => "Two"}] =
               History.replay(:page, page.id, upto_seq: second.seq, org_id: page.org_id)
    end

    test "answers nothing for the same document id under another organization" do
      admin = admin()

      page =
        CMS.create_page!(
          %{
            title: "Doc",
            slug: "chg-#{System.unique_integer([:positive])}",
            blocks: [heading("Mine")]
          },
          actor: admin
        )

      other = org("changes-other")

      assert %{saves: [_one]} = History.changes(:page, page.id, org_id: page.org_id)
      assert History.changes(:page, page.id, org_id: other.id) == %{saves: [], older: :none}
    end

    test "fails closed when the grant is lost" do
      assert_raise Ash.Error.Forbidden, fn ->
        History.with_actor(nil, fn ->
          History.changes(:page, Ecto.UUID.generate(), org_id: KilnCMS.Accounts.default_org_id())
        end)
      end
    end

    test "a document with no events has no saves" do
      assert History.changes(:page, Ecto.UUID.generate(),
               org_id: KilnCMS.Accounts.default_org_id()
             ) == %{saves: [], older: :none}
    end
  end
end
