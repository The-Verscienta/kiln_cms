defmodule KilnCMS.CMS.ContentTreeAliasTest do
  @moduledoc """
  Paths derived from the content tree (#1597, D21): the `[ancestors]` alias
  token, and what a move does to the subtree beneath it.

  The token is only meaningful together with the re-derivation, because
  `Changes.DeriveAlias` fills a *blank* alias and `parent_id` cannot be set on
  create — so without a move there is never an ancestor chain to expand.
  """
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ta-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp tree_type(actor) do
    CMS.create_type_definition!(
      %{
        name: "doc#{System.unique_integer([:positive])}",
        label: "Doc",
        alias_pattern: "/[ancestors]/[slug]"
      },
      actor: actor
    )
  end

  defp entry(actor, type, title) do
    CMS.create_entry!(
      %{
        type_definition_id: type.id,
        title: title,
        slug: KilnCMS.Slug.derive(title)
      },
      actor: actor
    )
  end

  defp reload(record), do: CMS.get_entry!(record.id, authorize?: false, tenant: record.org_id)

  describe "the [ancestors] token" do
    test "a root document gets a flat path, with no stray separator" do
      actor = admin()
      type = tree_type(actor)

      # No parent, so the token expands empty and the segment drops out.
      assert entry(actor, type, "Alpha").path_alias == "/alpha"
    end

    test "a move re-derives the moved document's path from its new chain" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Guides")
      leaf = entry(actor, type, "Routing")

      assert leaf.path_alias == "/routing"

      {:ok, _moved} = CMS.move_entry(leaf, %{parent_id: section.id}, actor: actor)
      drain_oban()

      assert reload(leaf).path_alias == "/guides/routing"
    end

    test "moving a section re-derives every path beneath it, not just its own" do
      actor = admin()
      type = tree_type(actor)

      top = entry(actor, type, "Docs")
      section = entry(actor, type, "Guides")
      leaf = entry(actor, type, "Routing")

      # Build Guides > Routing, then move the whole thing under Docs.
      {:ok, _} = CMS.move_entry(leaf, %{parent_id: section.id}, actor: actor)
      drain_oban()
      assert reload(leaf).path_alias == "/guides/routing"

      {:ok, _} = CMS.move_entry(section, %{parent_id: top.id}, actor: actor)
      drain_oban()

      # The section moved, and the leaf followed — the fan-out this exists for.
      assert reload(section).path_alias == "/docs/guides"
      assert reload(leaf).path_alias == "/docs/guides/routing"
    end

    test "re-parenting from one section to another rewrites the subtree" do
      actor = admin()
      type = tree_type(actor)

      from = entry(actor, type, "From")
      to = entry(actor, type, "To")
      section = entry(actor, type, "Section")
      leaf = entry(actor, type, "Leaf")

      {:ok, _} = CMS.move_entry(leaf, %{parent_id: section.id}, actor: actor)
      drain_oban()
      {:ok, section} = CMS.move_entry(section, %{parent_id: from.id}, actor: actor)
      drain_oban()

      assert reload(leaf).path_alias == "/from/section/leaf"

      # The case that needs the OLD parent: `section` was not a root before this
      # move, so rewinding its edge to `nil` would misjudge the whole subtree as
      # hand-written and skip it.
      {:ok, _} = CMS.move_entry(section, %{parent_id: to.id}, actor: actor)
      drain_oban()

      assert reload(section).path_alias == "/to/section"
      assert reload(leaf).path_alias == "/to/section/leaf"
    end

    test "a hand-written alias survives a move" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Guides")

      pinned =
        CMS.create_entry!(
          %{
            type_definition_id: type.id,
            title: "Pinned",
            slug: "pinned",
            path_alias: "/kept/by/hand"
          },
          actor: actor
        )

      {:ok, _} = CMS.move_entry(pinned, %{parent_id: section.id}, actor: actor)
      drain_oban()

      # The author pinned it; a bulk re-derivation must not take it back.
      assert reload(pinned).path_alias == "/kept/by/hand"
    end

    test "a move leaves a redirect behind on the old path" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Guides")
      leaf = entry(actor, type, "Routing")

      published = CMS.publish_entry!(leaf, %{}, actor: actor)
      drain_oban()

      {:ok, _} = CMS.move_entry(published, %{parent_id: section.id}, actor: actor)
      drain_oban()

      assert reload(published).path_alias == "/guides/routing"

      redirects = CMS.list_redirects!(authorize?: false, tenant: published.org_id)
      assert Enum.any?(redirects, &(&1.path == "/routing"))
    end
  end

  # #1903: a move reads its subtree with a recursive CTE, not the whole type.
  describe "the subtree read" do
    defp place(actor, record, parent) do
      {:ok, moved} = CMS.move_entry(record, %{parent_id: parent.id}, actor: actor)
      moved
    end

    test "returns the moved record and its descendants, and nothing else of the type" do
      actor = admin()
      type = tree_type(actor)

      [docs, guides, routing, plugs, other] =
        Enum.map(~w(Docs Guides Routing Plugs Other), &entry(actor, type, &1))

      guides = place(actor, guides, docs)
      place(actor, routing, guides)
      place(actor, plugs, guides)
      drain_oban()

      rows = KilnCMS.CMS.ContentTree.subtree(KilnCMS.CMS.Entry, guides.id, guides.org_id)

      assert rows |> Enum.map(& &1.id) |> Enum.sort() ==
               Enum.sort([guides.id, routing.id, plugs.id])

      refute Enum.any?(rows, &(&1.id in [docs.id, other.id]))

      assert KilnCMS.CMS.ContentTree.chain(KilnCMS.CMS.Entry, guides.id, guides.org_id) ==
               ["docs", "guides"]

      assert KilnCMS.CMS.ContentTree.subtree_chains(rows, guides.id, ["docs"]) == %{
               guides.id => ["docs"],
               routing.id => ["docs", "guides"],
               plugs.id => ["docs", "guides"]
             }
    end

    test "another org's rows never join the subtree" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Section")

      assert KilnCMS.CMS.ContentTree.subtree(KilnCMS.CMS.Entry, section.id, Ecto.UUID.generate()) ==
               []
    end

    test "a wide subtree is walked in linear time and every chain is right" do
      root = Ecto.UUID.generate()
      mids = for _ <- 1..200, do: %{id: Ecto.UUID.generate(), parent_id: root, slug: "m"}

      leaves =
        for m <- mids, _ <- 1..100, do: %{id: Ecto.UUID.generate(), parent_id: m.id, slug: "l"}

      rows = [%{id: root, parent_id: nil, slug: "r"} | mids ++ leaves]
      chains = KilnCMS.CMS.ContentTree.subtree_chains(rows, root, ["top"])

      assert map_size(chains) == 20_201
      assert chains[hd(leaves).id] == ["top", "r", "m"]
    end
  end

  # #1890: whether an alias was derived is recorded at write time, not
  # inferred later by re-deriving and comparing.
  describe "the recorded derivation" do
    defp flag(record), do: reload(record).path_alias_derived

    test "a derived alias is recorded as derived, a written one as a person's" do
      actor = admin()
      type = tree_type(actor)

      assert flag(entry(actor, type, "Derived")) == true

      written =
        CMS.create_entry!(
          %{type_definition_id: type.id, title: "Written", slug: "written", path_alias: "/mine"},
          actor: actor
        )

      assert flag(written) == false
    end

    test "editing the alias pins it, clearing it derives it again, re-saving it changes nothing" do
      actor = admin()
      type = tree_type(actor)
      doc = entry(actor, type, "Doc")

      same = CMS.update_entry!(doc, %{path_alias: doc.path_alias}, actor: actor)
      assert flag(same) == true

      pinned = CMS.update_entry!(same, %{path_alias: "/by/hand"}, actor: actor)
      assert flag(pinned) == false

      cleared = CMS.update_entry!(pinned, %{path_alias: ""}, actor: actor)
      assert reload(cleared).path_alias == "/doc"
      assert flag(cleared) == true
    end

    test "a regeneration's rewrite stays derived" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Guides")
      leaf = entry(actor, type, "Routing")

      {:ok, _} = CMS.move_entry(leaf, %{parent_id: section.id}, actor: actor)
      drain_oban()

      assert reload(leaf).path_alias == "/guides/routing"
      assert flag(leaf) == true
    end

    # The case inference could not answer: an ancestor RENAMED, not moved, so
    # no move job knows the old chain. Both stored aliases now differ from the
    # current derivation; only the recorded fact tells them apart.
    test "after an ancestor's slug changes, a bulk regeneration rewrites derived paths and keeps pinned ones" do
      actor = admin()
      type = tree_type(actor)
      section = entry(actor, type, "Guides")
      derived = entry(actor, type, "Routing")

      pinned =
        CMS.create_entry!(
          %{
            type_definition_id: type.id,
            title: "Plugs",
            slug: "plugs",
            path_alias: "/hand/plugs"
          },
          actor: actor
        )

      {:ok, _} = CMS.move_entry(derived, %{parent_id: section.id}, actor: actor)
      {:ok, _} = CMS.move_entry(pinned, %{parent_id: section.id}, actor: actor)
      drain_oban()
      assert reload(derived).path_alias == "/guides/routing"

      CMS.update_entry!(reload(section), %{slug: "handbook"}, actor: actor)

      KilnCMS.CMS.SlugRegeneration.run(type.name, section.org_id,
        field: :path_alias,
        actor: actor
      )

      assert reload(derived).path_alias == "/handbook/routing"
      assert reload(pinned).path_alias == "/hand/plugs"
    end

    test "a move repairs a path that went stale when its ancestor was renamed" do
      actor = admin()
      type = tree_type(actor)
      top = entry(actor, type, "Docs")
      section = entry(actor, type, "Guides")
      leaf = entry(actor, type, "Routing")

      {:ok, _} = CMS.move_entry(leaf, %{parent_id: section.id}, actor: actor)
      drain_oban()

      # Renaming the section re-derives nothing beneath it: the leaf keeps
      # /guides/routing, now stale. Inference then read it as hand-written on
      # every later move, because it matches no derivation, old or new.
      section = CMS.update_entry!(reload(section), %{slug: "handbook"}, actor: actor)
      assert reload(leaf).path_alias == "/guides/routing"

      {:ok, _} = CMS.move_entry(section, %{parent_id: top.id}, actor: actor)
      drain_oban()

      assert reload(leaf).path_alias == "/docs/handbook/routing"
    end
  end

  describe "under a trashed ancestor (#3378)" do
    test "a moved document and its children keep the trashed segment, and agree" do
      actor = admin()
      type = tree_type(actor)
      top = entry(actor, type, "Archive")
      section = entry(actor, type, "Guides")
      {:ok, _} = CMS.move_entry(section, %{parent_id: top.id}, actor: actor)
      drain_oban()

      moved = entry(actor, type, "Routing")
      child = entry(actor, type, "Params")
      {:ok, _} = CMS.move_entry(child, %{parent_id: moved.id}, actor: actor)
      drain_oban()

      CMS.destroy_entry!(top, actor: actor)

      # The moved document's path is derived by `Slugs` on the write; its
      # child's by `RegenerateSubtreeAliases` from `ContentTree.chain/3`. Both
      # keep the trashed "archive" segment, so they agree.
      {:ok, _} = CMS.move_entry(reload(moved), %{parent_id: section.id}, actor: actor)
      drain_oban()

      assert reload(moved).path_alias == "/archive/guides/routing"
      assert reload(child).path_alias == "/archive/guides/routing/params"
    end

    test "another type's trashed row is not stepped through" do
      actor = admin()
      type = tree_type(actor)
      other_type = tree_type(actor)
      foreign = entry(actor, other_type, "Foreign")
      host = entry(actor, type, "Host")

      # A parent across types is corruption (entries share one table); the
      # unauthorized trash read must not reach into another type's rows.
      KilnCMS.Repo.query!("UPDATE entries SET parent_id = $1 WHERE id = $2", [
        Ecto.UUID.dump!(foreign.id),
        Ecto.UUID.dump!(host.id)
      ])

      CMS.destroy_entry!(foreign, actor: actor)
      doc = entry(actor, type, "Doc")

      assert {:error, error} = CMS.move_entry(doc, %{parent_id: host.id}, actor: actor)
      assert Exception.message(error) =~ "in this site"
    end
  end

  describe "a type with no alias pattern" do
    test "is untouched by a move" do
      actor = admin()

      parent =
        CMS.create_page!(%{title: "P", slug: "p-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      child =
        CMS.create_page!(%{title: "C", slug: "c-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      {:ok, _} = CMS.move_page(child, %{parent_id: parent.id}, actor: actor)
      drain_oban()

      # Pages derive no alias, so their URLs stay flat and manual.
      assert is_nil(CMS.get_page!(child.id, authorize?: false, tenant: child.org_id).path_alias)
    end
  end
end
