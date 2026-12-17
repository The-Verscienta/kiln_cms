defmodule KilnCMSWeb.McpTaxonomyToolsTest do
  @moduledoc """
  `update_tag` and `update_category` over `/mcp` (#3344): a `:read_write` key
  on an editor or admin account, minted with the live-writes capability, and
  nothing written for any other key. A rename is live at once, so a write key
  without the capability is not offered the tools either, whoever owns it.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMSWeb.McpHelpers

  alias KilnCMS.CMS

  defp slug, do: "mcp-tax-#{System.unique_integer([:positive])}"

  setup do
    admin = user(:admin)
    tag = CMS.create_tag!(%{name: "Before", slug: slug()}, actor: admin)
    category = CMS.create_category!(%{name: "Before", slug: slug()}, actor: admin)
    %{admin: admin, tag: tag, category: category}
  end

  test "an editor's :read_write key with live writes renames a tag and a category", ctx do
    key = mint(user(:editor), :read_write, live_writes: true)
    new_slug = slug()

    resp = call(key, "update_tag", %{id: ctx.tag.id, input: %{name: "After", slug: new_slug}})
    refute refused?(resp), inspect(resp)
    assert decoded(resp)["name"] == "After"

    tag = CMS.get_tag!(ctx.tag.id, actor: ctx.admin)
    assert {tag.name, tag.slug} == {"After", new_slug}

    resp =
      call(key, "update_category", %{
        id: ctx.category.id,
        input: %{name: "After", description: "Now described"}
      })

    refute refused?(resp), inspect(resp)

    category = CMS.get_category!(ctx.category.id, actor: ctx.admin)
    assert {category.name, category.description} == {"After", "Now described"}
    assert category.slug == ctx.category.slug
  end

  # The tools write through `Ash.bulk_update/4`, which runs an atomic update
  # as one query with no row loaded. The webhook's `previous_slug` and the
  # payload bust both compare against the stored row, so on that path they
  # decline the atomic form and Ash streams the row instead.
  test "update_category over MCP sends category.updated with the previous slug", ctx do
    CMS.create_webhook_endpoint!(
      %{url: "https://example.test/hook", events: ["category.updated"]},
      actor: ctx.admin
    )

    new_slug = slug()
    key = mint(user(:editor), :read_write, live_writes: true)

    resp =
      call(key, "update_category", %{id: ctx.category.id, input: %{name: "Moved", slug: new_slug}})

    refute refused?(resp), inspect(resp)

    assert [delivery] =
             [actor: ctx.admin]
             |> CMS.list_webhook_deliveries!()
             |> Enum.filter(&(&1.event == "category.updated"))

    assert delivery.payload["slug"] == new_slug
    assert delivery.payload["previous_slug"] == ctx.category.slug
  end

  test "the tools are listed for a live-writes key and say the change is live" do
    key = mint(user(:editor), :read_write, live_writes: true)

    %{"result" => %{"tools" => tools}} =
      build_conn() |> rpc(key, "tools/list") |> json_response(200)

    for name <- ~w(update_tag update_category) do
      tool = Enum.find(tools, &(&1["name"] == name))
      assert tool, "expected #{name} to be listed"
      assert tool["description"] =~ "LIVE AT ONCE"
      assert tool["description"] =~ "no redirect"
      assert tool["description"] =~ "Live writes capability"

      assert tool["annotations"] == %{
               "readOnlyHint" => false,
               "destructiveHint" => true,
               "idempotentHint" => false
             }
    end
  end

  # Every key that may not rename taxonomy: a read key whatever the owner's
  # role, a write key on a viewer, a draft-write key (whose owner is a viewer
  # at mint; the promoted case is below), and a write key without the
  # live-writes capability on an editor or an admin account (the forbid sits
  # above the `OrgAdmin` rule).
  for {label, role, access} <- [
        {"an editor's :read_write key without live writes", :editor, :read_write},
        {"an admin's :read_write key without live writes", :admin, :read_write},
        {"an editor's :read key", :editor, :read},
        {"an admin's :read key", :admin, :read},
        {"a viewer's :read_write key", :viewer, :read_write},
        {"a :draft_write key", :viewer, :draft_write}
      ] do
    test "#{label} is not offered the tools, and a call writes nothing", ctx do
      key = mint(user(unquote(role)), unquote(access))
      assert_refused(key, ctx)
    end
  end

  # Minting refuses a draft-write key for an editor-capable owner, so this is
  # what a later promotion leaves: the scope's forbid sits above the admin
  # bypass and does not read the owner's role.
  test "a :draft_write key whose owner was promoted to admin writes nothing", ctx do
    owner = user(:viewer)
    key = mint(owner, :draft_write)
    Ash.Seed.update!(owner, %{role: :admin})

    assert_refused(key, ctx)
  end

  test "another site's tag is not found on this site's host", ctx do
    # Minted before the second site exists: with more than one, a platform
    # admin's console writes (minting is one) are refused on a shared origin.
    owner = user(:viewer)
    key = mint(owner, :read_write, live_writes: true)

    site = org("mcp-tax")

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: owner.id,
      organization_id: site.id,
      role: :editor
    })

    own = Ash.Seed.seed!(CMS.Tag, %{name: "Theirs", slug: slug(), org_id: site.id})

    # The key works on its own site…
    resp =
      call(
        key,
        "update_tag",
        %{id: own.id, input: %{name: "Renamed"}},
        org_conn(build_conn(), site)
      )

    refute refused?(resp), inspect(resp)

    # …and the default site's tag is not there to rename.
    resp =
      call(
        key,
        "update_tag",
        %{id: ctx.tag.id, input: %{name: "Crossed"}},
        org_conn(build_conn(), site)
      )

    assert refused?(resp)
    assert CMS.get_tag!(ctx.tag.id, actor: ctx.admin).name == "Before"
  end

  defp assert_refused(key, ctx) do
    names = tool_names(key)
    refute "update_tag" in names
    refute "update_category" in names

    assert refused?(call(key, "update_tag", %{id: ctx.tag.id, input: %{name: "Nope"}}))
    assert refused?(call(key, "update_category", %{id: ctx.category.id, input: %{name: "Nope"}}))

    assert CMS.get_tag!(ctx.tag.id, actor: ctx.admin).name == "Before"
    assert CMS.get_category!(ctx.category.id, actor: ctx.admin).name == "Before"
  end
end
