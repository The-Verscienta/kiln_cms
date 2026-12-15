defmodule KilnCMS.CMS.ContentTreeTest do
  @moduledoc """
  Where a document sits (#1597, decision D21 — `KilnCMS.CMS.ContentTree`).

  `parent_id` is a same-type self-reference and `position` orders siblings.
  Placement is guarded by `KilnCMS.CMS.Validations.ContentPlacement`: inside the
  writer's own organization, within `ContentTree.max_depth/0` *counting the
  subtree a move carries*, and never inside the document's own subtree.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTree

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "tree-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp page(actor, attrs \\ %{}) do
    {placement, attrs} = Map.split(attrs, [:parent_id, :position])

    page =
      CMS.create_page!(
        Map.merge(
          %{
            title: "P#{System.unique_integer([:positive])}",
            slug: "t-#{System.unique_integer([:positive])}"
          },
          attrs
        ),
        actor: actor
      )

    # Placement is its own action — `parent_id`/`position` are deliberately not
    # in `default_accept`, so a create cannot set them.
    if placement == %{}, do: page, else: CMS.move_page!(page, placement, actor: actor)
  end

  # A chain `depth` deep, root first.
  defp chain(actor, depth) do
    Enum.reduce(1..depth, [], fn _i, acc ->
      parent = List.last(acc)
      acc ++ [page(actor, if(parent, do: %{parent_id: parent.id}, else: %{}))]
    end)
  end

  describe "the tree" do
    test "a document sits under a parent of its own type", %{} do
      admin = user(:admin)
      parent = page(admin)
      child = page(admin, %{parent_id: parent.id})

      assert child.parent_id == parent.id

      loaded = CMS.get_page!(parent.id, actor: admin, load: [:children])
      assert Enum.map(loaded.children, & &1.id) == [child.id]
    end

    test "children come back in position order, title breaking ties" do
      admin = user(:admin)
      parent = page(admin)

      _b = page(admin, %{parent_id: parent.id, title: "B", position: 1})
      _a = page(admin, %{parent_id: parent.id, title: "A", position: 1})
      first = page(admin, %{parent_id: parent.id, title: "Z", position: 0})

      loaded = CMS.get_page!(parent.id, actor: admin, load: [:children])

      assert Enum.map(loaded.children, & &1.title) == ["Z", "A", "B"]
      assert hd(loaded.children).id == first.id
    end

    test "position defaults to 0 rather than nil" do
      assert page(user(:admin)).position == 0
    end
  end

  describe "placement is refused when it would break the tree" do
    test "a document cannot be its own parent" do
      admin = user(:admin)
      doc = page(admin)

      assert {:error, error} = CMS.move_page(doc, %{parent_id: doc.id}, actor: admin)
      assert error_on(error, :parent_id) =~ "can't be the document itself"
    end

    test "a document cannot move under its own descendant" do
      admin = user(:admin)
      [root, _mid, leaf] = chain(admin, 3)

      assert {:error, error} = CMS.move_page(root, %{parent_id: leaf.id}, actor: admin)
      assert error_on(error, :parent_id) =~ "own children"
    end

    test "a parent in another organization is refused" do
      admin = user(:admin)

      other_org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Other",
          slug: "other-#{System.unique_integer([:positive])}"
        })

      foreign =
        Ash.Seed.seed!(KilnCMS.CMS.Page, %{
          title: "Foreign",
          slug: "f-#{System.unique_integer([:positive])}",
          org_id: other_org.id
        })

      doc = page(admin)

      assert {:error, error} = CMS.move_page(doc, %{parent_id: foreign.id}, actor: admin)
      assert error_on(error, :parent_id) =~ "in this site"
    end

    test "a move is refused when the moved document's own subtree would nest too deep" do
      admin = user(:admin)
      max = ContentTree.max_depth()

      # A chain that fills the cap exactly, and a two-level subtree elsewhere.
      deepest = List.last(chain(admin, max))
      subtree_root = page(admin)
      _subtree_leaf = page(admin, %{parent_id: subtree_root.id})

      # Moving a 2-level subtree under a full-depth leaf must be refused for the
      # LEAF's sake, not just the moved node's: this is the check that counts
      # `ancestors + 1 + height`.
      assert {:error, error} =
               CMS.move_page(subtree_root, %{parent_id: deepest.id}, actor: admin)

      assert error_on(error, :parent_id) =~ "deeper than #{max} levels"
    end
  end

  describe "placement is validated on a move, not on every write" do
    test "a document at the depth cap can still be renamed and outdented" do
      admin = user(:admin)
      max = ContentTree.max_depth()
      deepest = List.last(chain(admin, max))

      # A rename does not mention `parent_id`, so placement must not re-judge it.
      assert {:ok, renamed} = CMS.update_page(deepest, %{title: "Renamed"}, actor: admin)
      assert renamed.title == "Renamed"

      # And outdenting to a root must be allowed — it is the repair path, and an
      # unconditional depth check would have made it impossible.
      assert {:ok, outdented} = CMS.move_page(renamed, %{parent_id: nil}, actor: admin)
      assert is_nil(outdented.parent_id)
    end

    test "a document at the depth cap can be reordered among its siblings" do
      admin = user(:admin)
      deepest = List.last(chain(admin, ContentTree.max_depth()))

      # `:move` that supplies only `position` is not a placement change, so the
      # depth check must not fire — otherwise the deepest row in a tree could
      # never be reordered, only outdented.
      assert {:ok, moved} = CMS.move_page(deepest, %{position: 3}, actor: admin)
      assert moved.position == 3
      assert moved.parent_id == deepest.parent_id
    end
  end

  describe "candidate_parents/3 offers what a move would accept" do
    test "every document but the moved one and its subtree, with depths to indent by" do
      admin = user(:admin)
      [root, mid, leaf] = chain(admin, 3)
      elsewhere = page(admin)

      offered = ContentTree.candidate_parents(:page, mid, actor: admin)
      ids = Enum.map(offered, & &1.id)

      # Not itself, not its own child.
      refute mid.id in ids
      refute leaf.id in ids
      # Its parent is a legal target (a no-op move), as is an unrelated root.
      assert root.id in ids
      assert elsewhere.id in ids

      assert Enum.find(offered, &(&1.id == root.id)).depth == 1
    end

    test "a document whose subtree would not fit under a candidate is not offered it" do
      admin = user(:admin)
      max = ContentTree.max_depth()

      deepest = List.last(chain(admin, max))
      subtree_root = page(admin)
      _subtree_leaf = page(admin, %{parent_id: subtree_root.id})

      offered = ContentTree.candidate_parents(:page, subtree_root, actor: admin)

      # The same arithmetic the validation does: the full-depth leaf has no
      # headroom for a two-level subtree, so the picker must not propose it.
      refute deepest.id in Enum.map(offered, & &1.id)

      assert {:error, _} = CMS.move_page(subtree_root, %{parent_id: deepest.id}, actor: admin)
    end

    test "with nothing being moved, every document within the cap is a candidate" do
      admin = user(:admin)
      a = page(admin)
      b = page(admin)

      ids = :page |> ContentTree.candidate_parents(nil, actor: admin) |> Enum.map(& &1.id)

      assert a.id in ids
      assert b.id in ids
    end
  end

  describe "ancestors/3" do
    test "returns the chain root first, and nothing for a root" do
      admin = user(:admin)
      [root, mid, leaf] = chain(admin, 3)

      assert ContentTree.ancestors(:page, leaf, actor: admin) |> Enum.map(& &1.id) ==
               [root.id, mid.id]

      assert ContentTree.ancestors(:page, root, actor: admin) == []
    end
  end

  describe "deleting a parent" do
    test "a purge leaves its children as roots rather than deleting them" do
      admin = user(:admin)
      parent = page(admin)
      child = page(admin, %{parent_id: parent.id})

      CMS.destroy_page!(parent, actor: admin)
      CMS.purge_page!(parent, actor: admin)

      reloaded = CMS.get_page!(child.id, actor: admin)
      assert reloaded.id == child.id
      assert is_nil(reloaded.parent_id)
    end
  end

  describe "a document whose ancestor is in the trash (#3378)" do
    # Trash is a soft delete: the trashed row keeps its place and its children
    # keep their `parent_id`, so restoring it puts the subtree back. The tree's
    # walks step through it — and count it — rather than stopping there.

    # trashed > live, built before the trash (placement under a trashed row is
    # what is being tested, so it cannot be how the fixture is built).
    defp under_trash(admin) do
      trashed = page(admin, %{title: "Trashed"})
      live = page(admin, %{title: "Live", parent_id: trashed.id})
      CMS.destroy_page!(trashed, actor: admin)
      {trashed, live}
    end

    defp table, do: AshPostgres.DataLayer.Info.table(KilnCMS.CMS.Page)

    # Corruption a placement check exists to refuse, written past it.
    defp force_parent!(child, parent) do
      KilnCMS.Repo.query!("UPDATE #{table()} SET parent_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(parent.id),
        Ecto.UUID.dump!(child.id)
      ])
    end

    test "an editor can move a document under it" do
      admin = user(:admin)
      editor = user(:editor)
      {_trashed, live} = under_trash(admin)
      doc = page(editor)

      assert {:ok, moved} = CMS.move_page(doc, %{parent_id: live.id}, actor: editor)
      assert moved.parent_id == live.id
    end

    test "a trashed direct parent is still refused" do
      admin = user(:admin)
      editor = user(:editor)
      {trashed, _live} = under_trash(admin)
      doc = page(editor)

      assert {:error, error} = CMS.move_page(doc, %{parent_id: trashed.id}, actor: editor)
      assert error_on(error, :parent_id) =~ "in this site"
      # Not even for an admin, who can read the trash.
      assert {:error, _} = CMS.move_page(doc, %{parent_id: trashed.id}, actor: admin)
    end

    test "a trashed ancestor counts toward the depth cap" do
      admin = user(:admin)
      max = ContentTree.max_depth()
      [top | _rest] = levels = chain(admin, max - 1)
      deepest = List.last(levels)
      CMS.destroy_page!(top, actor: admin)

      # One more level fits exactly…
      leaf = page(admin)
      assert {:ok, _} = CMS.move_page(leaf, %{parent_id: deepest.id}, actor: admin)

      # …and a two-level subtree does not: restoring `top` would put it at
      # depth max + 1.
      subtree_root = page(admin)
      _child = page(admin, %{parent_id: subtree_root.id})

      assert {:error, error} =
               CMS.move_page(subtree_root, %{parent_id: deepest.id}, actor: admin)

      assert error_on(error, :parent_id) =~ "deeper than #{max} levels"
    end

    test "a moved subtree's trashed descendants count toward its height" do
      admin = user(:admin)
      max = ContentTree.max_depth()
      deepest = List.last(chain(admin, max - 1))

      subtree_root = page(admin)
      trashed_child = page(admin, %{parent_id: subtree_root.id})
      CMS.destroy_page!(trashed_child, actor: admin)

      assert {:error, error} =
               CMS.move_page(subtree_root, %{parent_id: deepest.id}, actor: admin)

      assert error_on(error, :parent_id) =~ "deeper than #{max} levels"
    end

    test "a live ancestor the editor cannot read above the trashed one is still Forbidden" do
      admin = user(:admin)
      # Edits pages, but reads them only as a consumer does: published only.
      restricted = user(:editor, %{readable_types: ["post"]})

      hidden = page(admin, %{title: "Hidden draft"})
      trashed = page(admin, %{title: "Trashed", parent_id: hidden.id})
      live = CMS.publish_page!(page(admin, %{parent_id: trashed.id}), actor: admin)
      CMS.destroy_page!(trashed, actor: admin)
      doc = CMS.publish_page!(page(admin), actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.move_page(doc, %{parent_id: live.id}, actor: restricted)

      # The picker does not offer what the write refuses.
      ids = :page |> ContentTree.candidate_parents(doc, actor: restricted) |> Enum.map(& &1.id)
      refute live.id in ids
    end

    test "an unreadable live direct parent is Forbidden" do
      admin = user(:admin)
      restricted = user(:editor, %{readable_types: ["post"]})
      hidden = page(admin, %{title: "Hidden draft"})
      doc = CMS.publish_page!(page(admin), actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.move_page(doc, %{parent_id: hidden.id}, actor: restricted)
    end

    test "a cycle through a trashed row is refused, not walked forever" do
      admin = user(:admin)
      a = page(admin)
      b = page(admin, %{parent_id: a.id})
      force_parent!(a, b)
      CMS.destroy_page!(b, actor: admin)
      doc = page(admin)

      assert {:error, error} = CMS.move_page(doc, %{parent_id: a.id}, actor: admin)
      assert error_on(error, :parent_id) =~ "nested too deeply"

      offered = ContentTree.candidate_parents(:page, doc, actor: admin)
      refute a.id in Enum.map(offered, & &1.id)

      depths = ContentTree.depths(:page, [%{id: a.id, parent_id: b.id}], actor: admin)
      assert depths == %{a.id => nil}
    end

    test "the picker offers its subtree at its real depth, after the real roots" do
      admin = user(:admin)
      editor = user(:editor)
      root = page(admin, %{title: "Root"})
      {trashed, live} = under_trash(admin)
      below = page(admin, %{title: "Below", parent_id: live.id})
      doc = page(admin)

      offered = ContentTree.candidate_parents(:page, doc, actor: editor)
      ids = Enum.map(offered, & &1.id)

      refute trashed.id in ids
      assert Enum.find_index(ids, &(&1 == root.id)) < Enum.find_index(ids, &(&1 == live.id))

      assert %{depth: 2, under_trash?: true} = Enum.find(offered, &(&1.id == live.id))
      assert %{depth: 3, under_trash?: true} = Enum.find(offered, &(&1.id == below.id))
      refute Map.has_key?(Enum.find(offered, &(&1.id == root.id)), :under_trash?)
    end

    test "the breadcrumb ends in a neutral segment, naming nothing above it" do
      admin = user(:admin)
      {_trashed, live} = under_trash(admin)
      leaf = page(admin, %{parent_id: live.id})

      assert ContentTree.ancestors(:page, leaf, actor: admin) == [
               %{id: nil, title: nil},
               %{id: live.id, title: live.title}
             ]

      assert ContentTree.ancestors(:page, live, actor: admin) == [%{id: nil, title: nil}]
    end

    test "chain/3 keeps the trashed slug, so paths survive the trash" do
      admin = user(:admin)
      {trashed, live} = under_trash(admin)

      assert ContentTree.chain(KilnCMS.CMS.Page, live.id, live.org_id) == [
               trashed.slug,
               live.slug
             ]
    end
  end

  defp error_on(error, field) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.filter(&(Map.get(&1, :field) == field))
    |> Enum.map_join(" ", &Map.get(&1, :message, ""))
  end
end
