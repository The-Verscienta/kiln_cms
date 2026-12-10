defmodule KilnCMSWeb.McpStructureToolsTest do
  @moduledoc """
  `read_menus` and `read_redirects` over `/mcp` (#3343).

  `read_menus` serves every key the resolved tree — what a visitor holding the
  key owner's audiences on the site is served — never the stored rows, so an
  editor's key does not see hidden items or links to unpublished content
  either. `read_redirects` is the world-readable redirect list.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1, grant_audiences: 2]
  import KilnCMSWeb.McpHelpers

  alias KilnCMS.CMS

  defp uniq, do: System.unique_integer([:positive])

  defp menu(actor, attrs \\ %{}, opts \\ []) do
    CMS.create_menu!(
      Map.merge(%{key: "main-#{uniq()}", name: "Main", locale: "en"}, attrs),
      [actor: actor] ++ opts
    )
  end

  defp item(actor, menu, attrs, opts \\ []) do
    CMS.create_menu_item!(
      Map.merge(%{menu_id: menu.id, label: "Item"}, attrs),
      [actor: actor] ++ opts
    )
  end

  defp page(attrs) do
    Ash.Seed.seed!(
      CMS.Page,
      Map.merge(%{title: "P", slug: "mcp-menu-#{uniq()}", state: :published}, attrs)
    )
  end

  defp link(actor, menu, label, page, attrs \\ %{}) do
    item(
      actor,
      menu,
      Map.merge(
        %{label: label, link_type: :content, target_type: "page", target_id: page.id},
        attrs
      )
    )
  end

  defp read_menus(key, input \\ %{}, conn \\ build_conn()) do
    resp = call(key, "read_menus", %{input: input}, conn)
    refute refused?(resp), inspect(resp)
    decoded(resp)
  end

  defp labels(nodes),
    do: Enum.flat_map(nodes, &[&1["label"] | labels(&1["children"])])

  describe "read_menus" do
    setup do
      admin = user(:admin)
      menu = menu(admin)

      live = page(%{})
      draft = page(%{state: :draft})
      gated = page(%{audience: :member})

      section = item(admin, menu, %{label: "Section", link_type: :none})
      link(admin, menu, "Live", live, %{parent_id: section.id})
      item(admin, menu, %{label: "Docs", link_type: :url, url: "https://example.com/docs"})
      link(admin, menu, "Draft", draft)
      link(admin, menu, "Members", gated)
      item(admin, menu, %{label: "Hidden", link_type: :none, visible: false})

      hidden_parent =
        item(admin, menu, %{label: "Hidden parent", link_type: :none, visible: false})

      item(admin, menu, %{
        label: "Orphaned child",
        link_type: :url,
        url: "https://example.com/child",
        parent_id: hidden_parent.id
      })

      # A child of a link that is dropped (draft target) goes with it.
      draft_parent = link(admin, menu, "Draft parent", draft)

      item(admin, menu, %{
        label: "Under a draft",
        link_type: :url,
        url: "https://example.com/under",
        parent_id: draft_parent.id
      })

      %{admin: admin, menu: menu, live: live, gated: gated}
    end

    test "viewer and editor keys get the delivered tree, not the stored rows", ctx do
      for key <- [mint(user(:viewer), :read), mint(user(:editor), :read_write)] do
        assert [served] = read_menus(key, %{key: ctx.menu.key})
        assert served["key"] == ctx.menu.key
        assert served["name"] == "Main"
        assert served["locale"] == "en"

        assert labels(served["items"]) |> Enum.sort() == ~w(Docs Live Section)

        [section] = Enum.filter(served["items"], &(&1["label"] == "Section"))
        assert [live] = section["children"]
        assert live["url"] == "/#{ctx.live.slug}"
        assert live["target_type"] == "page"
        assert live["target_id"] == ctx.live.id

        [docs] = Enum.filter(served["items"], &(&1["label"] == "Docs"))
        assert docs["url"] == "https://example.com/docs"
        refute Map.has_key?(docs, "target_id")
      end
    end

    test "a link gated to an audience shows only to a key whose owner holds it", ctx do
      member = grant_audiences(user(:viewer), [:member])

      assert "Members" in labels(
               hd(read_menus(mint(member, :read), %{key: ctx.menu.key}))["items"]
             )

      refute "Members" in labels(
               hd(read_menus(mint(user(:viewer), :read), %{key: ctx.menu.key}))["items"]
             )
    end

    test "key and locale filter; a missing variant is an empty list", ctx do
      menu(ctx.admin, %{key: ctx.menu.key, name: "Principal", locale: "fr"})
      key = mint(user(:viewer), :read)

      assert read_menus(key, %{key: ctx.menu.key}) |> Enum.map(& &1["locale"]) |> Enum.sort() ==
               ~w(en fr)

      assert [%{"name" => "Principal"}] = read_menus(key, %{key: ctx.menu.key, locale: "fr"})
      assert read_menus(key, %{key: ctx.menu.key, locale: "de"}) == []
    end

    test "another site's menus are not served on this site's host", ctx do
      # Minted before the second site exists (see McpTaxonomyToolsTest).
      key = mint(user(:viewer), :read)
      site = org("mcp-menu")

      theirs =
        Ash.Seed.seed!(CMS.Menu, %{key: "theirs-#{uniq()}", name: "Theirs", org_id: site.id})

      on_site = read_menus(key, %{}, org_conn(build_conn(), site))
      assert Enum.map(on_site, & &1["key"]) == [theirs.key]

      here = read_menus(key)
      assert ctx.menu.key in Enum.map(here, & &1["key"])
      refute theirs.key in Enum.map(here, & &1["key"])
    end
  end

  describe "read_menus' cap" do
    defp seed_menus(count, key_prefix) do
      for n <- 1..count do
        Ash.Seed.seed!(CMS.Menu, %{key: "#{key_prefix}-#{n}", name: "Menu #{n}"})
      end
    end

    test "up to the cap every menu is resolved; past it the call is refused unless narrowed" do
      cap = KilnCMS.CMS.Menus.max_delivered()
      key = mint(user(:viewer), :read)

      seed_menus(cap, "capped-#{uniq()}")
      assert length(read_menus(key)) == cap

      [extra] = seed_menus(1, "over-#{uniq()}")
      resp = call(key, "read_menus", %{input: %{}})
      assert refused?(resp)
      assert inspect(resp) =~ "pass key or locale"

      assert [%{"key" => key_name}] = read_menus(key, %{key: extra.key})
      assert key_name == extra.key
    end

    test "the description states the cap" do
      %{"result" => %{"tools" => tools}} =
        build_conn() |> rpc(mint(user(:viewer), :read), "tools/list") |> json_response(200)

      tool = Enum.find(tools, &(&1["name"] == "read_menus"))
      assert tool["description"] =~ "at most #{KilnCMS.CMS.Menus.max_delivered()} menus"
    end
  end

  describe "read_redirects" do
    test "filtering on path finds the 301 a published slug rename left" do
      admin = user(:admin)
      old = "mcp-old-#{uniq()}"
      post = Ash.Seed.seed!(CMS.Post, %{title: "Moved", slug: old, state: :published})
      CMS.update_post!(post, %{slug: "mcp-new-#{uniq()}"}, actor: admin)

      [redirect] =
        [actor: admin, query: [filter: [target_id: post.id]]] |> CMS.list_redirects!()

      assert String.ends_with?(redirect.path, "/" <> old)

      resp =
        call(mint(user(:viewer), :read), "read_redirects", %{
          filter: %{path: %{eq: redirect.path}}
        })

      refute refused?(resp), inspect(resp)

      assert [%{"path" => path, "target_type" => "post", "target_id" => target_id}] =
               decoded(resp)["results"]

      assert {path, target_id} == {redirect.path, post.id}
    end
  end

  test "both tools are listed for a viewer's read key and an editor's write key" do
    for key <- [mint(user(:viewer), :read), mint(user(:editor), :read_write)] do
      names = tool_names(key)
      assert "read_menus" in names
      assert "read_redirects" in names
    end
  end
end
