defmodule KilnCMSWeb.McpVersionMaskingTest do
  @moduledoc """
  What `read_*_versions` with `include_changes` leaves out (#3341): the
  private custom fields a reader is not allowed (a draft-write key below
  editor loses every one; an editor loses those their `field_read_grants`
  hide), and other people's account ids for a reader below editor. A canary
  value is stored and every response is searched for it; an admin key must
  see it, so the absence is never vacuous.
  """
  # async: false — `PrivateFields.all/1` is cached per org in a global cache,
  # and these tests define a private field on the shared default org.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers

  alias KilnCMS.CMS

  @canary "CANARY-v3341"

  defp slug, do: "mcp-vmask-#{System.unique_integer([:positive])}"

  defp history(key, post) do
    resp =
      call(key, "read_post_versions", %{input: %{document_id: post.id, include_changes: true}})

    refute refused?(resp), inspect(resp)
    decoded(resp)["results"]
  end

  setup do
    admin = user(:admin)

    CMS.create_field_definition!(
      %{content_type: :post, label: "Secret", name: "secret", field_type: :string, private: true},
      actor: admin
    )

    %{admin: admin}
  end

  test "a draft-write key reads its draft's history without private fields or others' ids",
       ctx do
    owner = user(:viewer)
    key = mint(owner, :draft_write)
    s = slug()

    refute refused?(call(key, "create_post", %{input: %{title: "Mine", slug: s}}))
    [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: s]])

    # A person fills the private field on the key's draft.
    CMS.update_post!(post, %{custom_fields: %{"secret" => @canary}}, actor: ctx.admin)

    [edit, create] = history(key, post)

    refute inspect(edit) =~ @canary
    assert edit["changes"]["custom_fields"] == %{}
    # Someone else's account id is withheld; the owner's own is kept.
    assert edit["user_id"] == nil
    assert create["user_id"] == owner.id

    # Not vacuous: an admin key reads the value and the editor's id.
    [admin_edit, _] = history(mint(user(:admin), :read), post)
    assert admin_edit["changes"]["custom_fields"]["secret"] == @canary
    assert admin_edit["user_id"] == ctx.admin.id
  end

  test "an editor whose read grants hide the field does not get it from history", ctx do
    post =
      CMS.create_post!(%{title: "Held back", slug: slug(), custom_fields: %{"secret" => @canary}},
        actor: ctx.admin
      )

    restricted = user(:editor) |> Ash.Seed.update!(%{field_read_grants: %{"post" => []}})
    [create] = history(mint(restricted, :read), post)
    refute inspect(create) =~ @canary

    [open] = history(mint(user(:editor), :read), post)
    assert open["changes"]["custom_fields"]["secret"] == @canary
    # An editor keeps the author's id.
    assert open["user_id"] == ctx.admin.id
  end

  test "a draft-write key gets a reference snapshot only when it may read the target", ctx do
    field = "linked_#{System.unique_integer([:positive])}"

    CMS.create_field_definition!(
      %{
        content_type: :post,
        name: field,
        label: "Linked",
        field_type: :reference,
        target_types: ["page"],
        multiple: true
      },
      actor: ctx.admin
    )

    live = CMS.create_page!(%{title: "Live page", slug: slug()}, actor: ctx.admin)
    live = CMS.publish_page!(live, actor: ctx.admin)
    draft = CMS.create_page!(%{title: "Secret draft", slug: slug()}, actor: ctx.admin)

    owner = user(:viewer)
    key = mint(owner, :draft_write)
    s = slug()
    refute refused?(call(key, "create_post", %{input: %{title: "Mine", slug: s}}))
    [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: s]])

    links = [%{"id" => live.id, "type" => "page"}, %{"id" => draft.id, "type" => "page"}]
    CMS.update_post!(post, %{custom_fields: %{field => links}}, actor: ctx.admin)

    [edit, _create] = history(key, post)
    assert [%{"id" => id}] = edit["changes"]["custom_fields"][field]
    assert id == live.id
    refute inspect(edit) =~ draft.id
    refute inspect(edit) =~ "Secret draft"

    # Not vacuous: an admin key reads both.
    [admin_edit, _] = history(mint(user(:admin), :read), post)
    assert length(admin_edit["changes"]["custom_fields"][field]) == 2
  end
end
