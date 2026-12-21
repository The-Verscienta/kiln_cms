defmodule KilnCMS.IndexNowTest do
  @moduledoc """
  IndexNow (#2257): which content events queue a URL (publish, live edit,
  unpublish, trash), which are skipped (drafts, noindex, gated, locked, another
  canonical, a site or deployment that does not submit, domain events, a re-fire
  sweep), and the per-URL debounce.
  """
  # async: false — sets the global `KilnCMS.IndexNow` app env.
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.IndexNow
  alias KilnCMS.IndexNow.FlushWorker

  setup do
    original = Application.get_env(:kiln_cms, IndexNow, [])
    Application.put_env(:kiln_cms, IndexNow, Keyword.put(original, :submit, true))
    on_exit(fn -> Application.put_env(:kiln_cms, IndexNow, original) end)
    :ok
  end

  defp org_id, do: KilnCMS.Accounts.default_org_id()

  defp enable(org_id \\ org_id()) do
    CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org_id)
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "indexnow-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "inow-#{System.unique_integer([:positive])}"

  defp page(attrs) do
    Ash.Seed.seed!(Page, Map.merge(%{title: "P", slug: slug(), state: :published}, attrs))
  end

  defp queued(org_id \\ org_id()) do
    [tenant: org_id, authorize?: false]
    |> CMS.list_index_now_pending!()
    |> Enum.map(& &1.url)
    |> Enum.sort()
  end

  defp url(record), do: "http://localhost:4000/#{record.slug}"

  describe "through the publish path" do
    test "publishing a public page queues its URL and schedules one flush" do
      enable()
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)

      assert queued() == []
      refute_enqueued(worker: FlushWorker)

      CMS.publish_page!(page, %{}, actor: actor)

      assert queued() == [url(page)]
      assert [%{state: "scheduled", args: %{"org_id" => id}}] = all_enqueued(worker: FlushWorker)
      assert id == org_id()
    end

    test "a live edit re-queues the same URL: one row and one flush, however many saves" do
      enable()
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
      page = CMS.publish_page!(page, %{}, actor: actor)

      page = CMS.update_page!(page, %{title: "Again"}, actor: actor)
      CMS.update_page!(page, %{title: "And again"}, actor: actor)

      assert queued() == [url(page)]
      assert [_one] = all_enqueued(worker: FlushWorker)
    end

    test "unpublishing a live page queues its URL, so engines learn it is gone" do
      enable()
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
      page = CMS.publish_page!(page, %{}, actor: actor)
      CMS.destroy_index_now_pending!(queued_rows(), authorize?: false, tenant: org_id())

      CMS.unpublish_page!(page, %{}, actor: actor)
      assert queued() == [url(page)]
    end

    test "trashing a live page with a path alias queues the alias, not the flat URL" do
      enable()
      actor = admin()
      alias_path = "/library/shelf/#{slug()}"
      page = page(%{path_alias: alias_path})

      CMS.destroy_page!(page, actor: actor)
      assert queued() == ["http://localhost:4000" <> alias_path]
    end

    test "archiving a live page queues its URL (archive emits `unpublished` too)" do
      enable()
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
      page = CMS.publish_page!(page, %{}, actor: actor)
      CMS.destroy_index_now_pending!(queued_rows(), authorize?: false, tenant: org_id())

      CMS.archive_page!(page, %{}, actor: actor)
      assert queued() == [url(page)]
    end

    test "withdrawing a page with held edits queues the address it was live at" do
      enable()
      actor = admin()

      for withdraw <- [&CMS.unpublish_page!/3, &CMS.archive_page!/3] do
        page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
        page = CMS.publish_page!(page, %{}, actor: actor)

        held = %{
          "slug" => slug(),
          "locale" => "fr",
          "path_alias" => "/held/#{slug()}",
          "noindex" => true
        }

        page = CMS.save_page_working_copy!(page, %{fields: held}, actor: actor)
        CMS.destroy_index_now_pending!(queued_rows(), authorize?: false, tenant: org_id())

        withdraw.(page, %{}, actor: actor)
        assert queued() == [url(page)]
      end
    end

    test "a draft's edits, archive and trash queue nothing" do
      enable()
      actor = admin()
      page = CMS.create_page!(%{title: "Draft", slug: slug()}, actor: actor)
      page = CMS.update_page!(page, %{title: "Still draft"}, actor: actor)
      page = CMS.archive_page!(page, %{}, actor: actor)
      CMS.unarchive_page!(page, %{}, actor: actor) |> CMS.destroy_page!(actor: actor)

      assert queued() == []
      refute_enqueued(worker: FlushWorker)
    end

    test "nothing is queued while the site has not turned IndexNow on" do
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
      CMS.publish_page!(page, %{}, actor: actor)

      assert queued() == []
      refute_enqueued(worker: FlushWorker)
    end

    test "nothing is queued while the deployment does not submit" do
      enable()
      Application.put_env(:kiln_cms, IndexNow, submit: false)
      actor = admin()
      page = CMS.create_page!(%{title: "Hello", slug: slug()}, actor: actor)
      CMS.publish_page!(page, %{}, actor: actor)

      assert queued() == []
    end
  end

  describe "handle_event/4 skip rules" do
    setup do
      enable()
      :ok
    end

    test "a noindex page is never submitted" do
      record = page(%{noindex: true})
      IndexNow.handle_event("page.published", %{id: record.id}, org_id(), true)
      IndexNow.handle_event("page.unpublished", %{id: record.id}, org_id(), true)
      assert queued() == []
    end

    test "a members-only page is never submitted" do
      [gated | _] = KilnCMS.CMS.Audiences.gated()
      record = page(%{audience: gated})
      IndexNow.handle_event("page.updated", %{id: record.id}, org_id(), true)
      assert queued() == []
    end

    test "a passphrase-locked page is never submitted" do
      record = page(%{access_password_hash: Bcrypt.hash_pwd_salt("open sesame")})
      IndexNow.handle_event("page.published", %{id: record.id}, org_id(), true)
      assert queued() == []
    end

    test "a page whose canonical URL is another page is skipped; one naming itself is not" do
      elsewhere = page(%{canonical_url: "https://example.com/original"})
      itself = page(%{})
      itself = Ash.Seed.update!(itself, %{canonical_url: url(itself)})

      IndexNow.handle_event("page.published", %{id: elsewhere.id}, org_id(), true)
      IndexNow.handle_event("page.published", %{id: itself.id}, org_id(), true)

      assert queued() == [url(itself)]
    end

    test "an unpublish of something that was never live (withdraws? false) is skipped" do
      record = page(%{state: :draft})
      IndexNow.handle_event("page.unpublished", %{id: record.id}, org_id(), false)
      assert queued() == []

      IndexNow.handle_event("page.unpublished", %{id: record.id}, org_id(), true)
      assert queued() == [url(record)]
    end

    test "a published event for a page that is no longer published is skipped" do
      record = page(%{state: :draft})
      IndexNow.handle_event("page.published", %{id: record.id}, org_id(), true)
      assert queued() == []
    end

    test "events that are not about a document's public URL are skipped" do
      record = page(%{})

      for event <- ~w(page.created page.in_review page.archived release.published form.submitted) do
        IndexNow.handle_event(event, %{id: record.id}, org_id(), true)
      end

      assert queued() == []
    end

    test "a notifying re-fire sweep through the webhook funnel is skipped" do
      record = page(%{})

      KilnCMS.Webhooks.dispatch("page.updated", %{id: record.id}, org_id(), announce: :delivery)

      assert queued() == []

      KilnCMS.Webhooks.dispatch("page.updated", %{id: record.id}, org_id())
      assert queued() == [url(record)]
    end

    test "string-keyed payloads, unknown types and missing records never raise" do
      record = page(%{})
      assert :ok = IndexNow.handle_event("page.updated", %{"id" => record.id}, org_id(), true)
      assert :ok = IndexNow.handle_event("nosuchtype.updated", %{id: record.id}, org_id(), true)

      assert :ok =
               IndexNow.handle_event("page.updated", %{id: Ash.UUID.generate()}, org_id(), true)

      assert :ok = IndexNow.handle_event("page.updated", nil, org_id(), true)
      assert queued() == [url(record)]
    end

    test "another site's setting does not turn submission on for this one" do
      other = org("indexnow-other")
      enable(other.id)
      CMS.save_site_index_now!(%{enabled: false}, authorize?: false, tenant: org_id())

      record = page(%{})
      IndexNow.handle_event("page.published", %{id: record.id}, org_id(), true)

      assert queued() == []
      assert queued(other.id) == []
    end
  end

  describe "submit?/0" do
    test ":auto submits only without an environment label" do
      original = Application.get_env(:kiln_cms, :environment, [])
      on_exit(fn -> Application.put_env(:kiln_cms, :environment, original) end)

      Application.put_env(:kiln_cms, IndexNow, submit: :auto)
      Application.put_env(:kiln_cms, :environment, Keyword.put(original, :label, nil))
      assert IndexNow.submit?()

      Application.put_env(:kiln_cms, :environment, Keyword.put(original, :label, "staging"))
      refute IndexNow.submit?()

      Application.put_env(:kiln_cms, IndexNow, submit: true)
      assert IndexNow.submit?()

      Application.put_env(:kiln_cms, IndexNow, submit: false)
      refute IndexNow.submit?()
    end
  end

  defp queued_rows, do: CMS.list_index_now_pending!(tenant: org_id(), authorize?: false)
end
