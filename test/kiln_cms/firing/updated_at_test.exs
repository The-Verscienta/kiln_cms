defmodule KilnCMS.Firing.UpdatedAtTest do
  @moduledoc """
  `updated_at` on the fired `:json` artifact (#3951): when the document was last
  written, the same string the webhook payload carries, so a consumer can tell
  which artifact a page was rendered from.

  A point-in-time read leaves it out; see `KilnCMSWeb.ArtifactPointInTimeTest`.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.{CMS, Firing}
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing.{Cache, Engine}

  setup do
    test_pid = self()

    Req.Test.stub(KilnCMS.Webhooks, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:delivered, Jason.decode!(body)})
      Req.Test.json(conn, %{ok: true})
    end)

    actor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rev-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    CMS.create_webhook_endpoint!(%{url: "https://example.test/hook"}, actor: actor)
    %{actor: actor}
  end

  defp slug, do: "rev-#{System.unique_integer([:positive])}"

  defp heading(text), do: %{"_type" => "heading", "text" => text, "level" => 2}

  defp published_page(actor, attrs \\ %{}) do
    page = CMS.create_page!(Map.merge(%{title: "Revision", slug: slug()}, attrs), actor: actor)
    published = CMS.publish_page!(page, %{}, actor: actor)
    drain_oban()
    published
  end

  # The stored row, not the cache: what a consumer gets on any node.
  defp fired(type, document) do
    {:ok, artifact} =
      Firing.get_artifact(type, document.id, :json, authorize?: false, tenant: document.org_id)

    artifact.body
  end

  defp webhook_updated_at(event) do
    assert_received {:delivered, %{"event" => ^event, "data" => data}}
    data["updated_at"]
  end

  defp parse!(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    at
  end

  test "is the value the publish's webhook carried", %{actor: actor} do
    page = published_page(actor)

    updated_at = fired(:page, page)["updated_at"]

    assert is_binary(updated_at)
    assert updated_at == webhook_updated_at("page.published")
    assert updated_at == DateTime.to_iso8601(CMS.get_page!(page.id, actor: actor).updated_at)
  end

  test "a dynamic entry carries it too", %{actor: actor} do
    type =
      CMS.create_type_definition!(
        %{name: "rev#{System.unique_integer([:positive])}", label: "Rev"},
        actor: actor
      )

    # The default subscription is the compiled types' events.
    CMS.create_webhook_endpoint!(
      %{url: "https://example.test/dynamic", events: ["#{type.name}.published"]},
      actor: actor
    )

    entry = ContentTypes.create!(type.name, %{title: "Entry"}, actor: actor)
    entry = CMS.publish_entry!(entry, %{}, actor: actor)
    drain_oban()

    updated_at = fired(:entry, entry)["updated_at"]

    assert is_binary(updated_at)
    assert updated_at == webhook_updated_at("#{type.name}.published")
  end

  test "an edit of the live document moves it, to that edit's webhook value", %{actor: actor} do
    page = published_page(actor)
    before = fired(:page, page)["updated_at"]

    page = CMS.get_page!(page.id, actor: actor)
    CMS.update_page!(page, %{title: "Corrected"}, actor: actor)
    drain_oban()

    body = fired(:page, page)
    assert body["title"] == "Corrected"
    assert DateTime.after?(parse!(body["updated_at"]), parse!(before))
    assert body["updated_at"] == webhook_updated_at("page.updated")
  end

  test "a re-fire with no write in between leaves it where it was", %{actor: actor} do
    page = published_page(actor)
    {:ok, first} = Firing.get_artifact(:page, page.id, :json, authorize?: false)

    KilnCMS.Firing.Sweep.run_org(page.org_id)
    drain_oban()

    {:ok, second} = Firing.get_artifact(:page, page.id, :json, authorize?: false)
    assert DateTime.after?(second.fired_at, first.fired_at)
    assert second.body == first.body
  end

  # The two ways it is not a content revision, pinned because the API docs
  # tell consumers about them.
  test "a write that changes no content moves it at the next fire", %{actor: actor} do
    page = published_page(actor)
    before = fired(:page, page)

    page.id |> CMS.get_page!(actor: actor) |> CMS.mark_page_reviewed!(actor: actor)
    drain_oban()
    # Marking a review fires nothing by itself.
    assert fired(:page, page) == before

    KilnCMS.Firing.Sweep.run_org(page.org_id)
    drain_oban()

    later = fired(:page, page)
    assert DateTime.after?(parse!(later["updated_at"]), parse!(before["updated_at"]))
    assert Map.delete(later, "updated_at") == Map.delete(before, "updated_at")
  end

  test "a fragment edit re-fires the host without moving it", %{actor: actor} do
    fragment = published_page(actor, %{blocks: [heading("Old")]})

    host =
      published_page(actor, %{
        blocks: [
          %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => fragment.id}}
        ]
      })

    before = fired(:page, host)
    assert Jason.encode!(before) =~ "Old"

    fragment = CMS.get_page!(fragment.id, actor: actor)

    CMS.update_page!(fragment, %{blocks: [heading("New")]}, actor: actor)

    drain_oban()

    later = fired(:page, host)
    assert Jason.encode!(later) =~ "New"
    assert later["updated_at"] == before["updated_at"]
  end

  test "is left out, not null, when the struct carries no time", %{actor: actor} do
    page = %{published_page(actor) | updated_at: nil}

    {:ok, %{json: json}} = Engine.fire(page, mode: :preview, surfaces: [:json])
    refute Map.has_key?(json, "updated_at")
  end

  test "the cached body is the stored one", %{actor: actor} do
    page = published_page(actor)
    {:ok, cached} = Cache.get(page.org_id, :page, page.id, :json)
    assert cached["updated_at"] == fired(:page, page)["updated_at"]
  end
end
