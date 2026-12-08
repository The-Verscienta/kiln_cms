defmodule KilnCMSWeb.ContentCacheTest do
  @moduledoc """
  Public delivery serves published content from the in-BEAM cache, and content
  writes invalidate it.
  """
  # async: false — relies on the shared content cache not being busted by other
  # concurrently-running tests.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.TypedFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.MediaItem
  alias KilnCMS.CMS.Page

  setup do
    Cache.bust_published()
    :ok
  end

  defp published_page(title, extra \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(
        %{title: title, slug: "cc-#{System.unique_integer([:positive])}", state: :published},
        extra
      )
    )
  end

  # Raw DB delete (bypasses Ash), so the content cache is NOT busted — lets a
  # test prove a later response came from cache rather than the database.
  defp raw_delete(table, id) do
    Ecto.Adapters.SQL.query!(KilnCMS.Repo, "DELETE FROM #{table} WHERE id = $1", [
      Ecto.UUID.dump!(id)
    ])
  end

  test "a published page is served from cache (survives a raw DB delete)", %{conn: conn} do
    page = published_page("Cached Page")

    # First request populates the cache.
    assert conn |> get(~p"/#{page.slug}") |> html_response(200) =~ "Cached Page"

    # Delete the row directly, bypassing Ash (so the cache is NOT busted).
    raw_delete("pages", page.id)

    # Still served — proving the response came from cache, not the database.
    assert conn |> get(~p"/#{page.slug}") |> html_response(200) =~ "Cached Page"

    # After an explicit bust the now-missing row 404s.
    Cache.bust_published()
    assert conn |> get(~p"/#{page.slug}") |> response(404)
  end

  test "updating published content invalidates the cache", %{conn: conn} do
    page = published_page("Old Title")

    assert conn |> get(~p"/#{page.slug}") |> html_response(200) =~ "Old Title"

    {:ok, _} = CMS.update_page(page, %{title: "New Title"}, authorize?: false)

    html = conn |> get(~p"/#{page.slug}") |> html_response(200)
    assert html =~ "New Title"
    refute html =~ "Old Title"
  end

  test "editing one page busts only its key, not the whole cache", %{conn: conn} do
    edited = published_page("Edited")
    other = published_page("Untouched")

    # Cache both pages.
    assert conn |> get(~p"/#{edited.slug}") |> html_response(200) =~ "Edited"
    assert conn |> get(~p"/#{other.slug}") |> html_response(200) =~ "Untouched"

    # Drop `other` from the DB without busting, so it's only reachable from cache.
    raw_delete("pages", other.id)

    # Editing `edited` must invalidate only its own key (per-key, not a clear).
    {:ok, _} = CMS.update_page(edited, %{title: "Edited New"}, authorize?: false)

    assert conn |> get(~p"/#{edited.slug}") |> html_response(200) =~ "Edited New"
    # `other` is still served from cache — proving its entry wasn't cleared.
    assert conn |> get(~p"/#{other.slug}") |> html_response(200) =~ "Untouched"
  end

  test "delivery cache hits carry resolved media URLs", %{conn: conn} do
    media =
      Ash.Seed.seed!(MediaItem, %{
        filename: "p.jpg",
        url: "/uploads/orig",
        content_type: "image/jpeg",
        width: 1600,
        height: 1067,
        alt: "A described image",
        variants: %{
          "thumb" => %{"key" => "t", "url" => "/uploads/thumb", "width" => 400, "height" => 267}
        }
      })

    page =
      published_page("Media Page", %{
        blocks:
          typed_blocks([
            %{type: :image, content: "/uploads/orig", data: %{"media_id" => media.id}, order: 0}
          ])
      })

    # First request resolves + caches the media-enriched blocks.
    assert conn |> get(~p"/#{page.slug}") |> html_response(200) =~ "/uploads/thumb 400w"

    # Drop the media row directly (no cache bust). A re-resolved request would now
    # find no media and omit the srcset.
    raw_delete("media_items", media.id)

    # The srcset is still present — proving resolved media URLs are cached, not
    # re-queried on every delivery hit.
    html = conn |> get(~p"/#{page.slug}") |> html_response(200)
    assert html =~ "/uploads/thumb 400w"
    assert html =~ ~s(alt="A described image")
  end

  test "published HTML carries CDN cache headers and supports conditional GET", %{conn: conn} do
    page = published_page("Cacheable")

    conn1 = get(conn, ~p"/#{page.slug}")
    assert html_response(conn1, 200) =~ "Cacheable"

    assert ["public, max-age=60, stale-while-revalidate=300"] =
             get_resp_header(conn1, "cache-control")

    assert [etag] = get_resp_header(conn1, "etag")
    assert ["Accept-Language"] = get_resp_header(conn1, "vary")

    # A conditional GET with the same ETag gets a 304 (no body).
    conn2 = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
    assert response(conn2, 304) == ""
  end

  test "a feed-settings save moves the delivery ETag so a 304 cannot keep stale head links (#1079)",
       %{conn: conn} do
    page = published_page("Head Gen")

    conn1 = get(conn, ~p"/#{page.slug}")
    assert html_response(conn1, 200) =~ "Head Gen"
    assert [etag] = get_resp_header(conn1, "etag")

    # Content row unchanged — only the site's syndication policy moved. Before
    # #1079 this still 304'd and left the old feed autodiscovery links in place.
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "etag-feeds-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password1234!"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    CMS.save_feed_settings!(%{excluded_types: ["post"]},
      actor: admin,
      tenant: KilnCMS.Accounts.default_org_id()
    )

    conn2 = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
    assert html_response(conn2, 200) =~ "Head Gen"
    assert [etag2] = get_resp_header(conn2, "etag")
    refute etag2 == etag
  end

  # #2502: a media write clears the whole delivery cache (`BustMediaCache`), and
  # so does the operator flush. The head-generation token used to live in that
  # cache, so either one sent the site back to the ETag it had BEFORE its last
  # settings save, and a browser still holding that ETag got a 304 for the old
  # `<head>`. Each clear must keep the post-save ETag.
  for {label, clear} <- [
        {"a media write's full clear", &KilnCMS.CMS.Changes.BustMediaCache.bust/0},
        {"the operator flush", &KilnCMS.Cache.flush_delivery/0}
      ] do
    test "#{label} does not bring back the ETag from before a settings save (#2502)",
         %{conn: conn} do
      page = published_page("Head Gen Kept")
      assert [e0] = conn |> get(~p"/#{page.slug}") |> get_resp_header("etag")

      admin =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "etag-clear-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password1234!"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      CMS.save_feed_settings!(%{excluded_types: ["post"]},
        actor: admin,
        tenant: KilnCMS.Accounts.default_org_id()
      )

      assert [e1] = conn |> get(~p"/#{page.slug}") |> get_resp_header("etag")
      refute e1 == e0

      unquote(clear).()

      stale = conn |> put_req_header("if-none-match", e0) |> get(~p"/#{page.slug}")
      assert html_response(stale, 200) =~ "Head Gen Kept"
      assert get_resp_header(stale, "etag") == [e1]

      assert conn
             |> put_req_header("if-none-match", e1)
             |> get(~p"/#{page.slug}")
             |> response(304)
    end
  end

  # The page is rendered by this request's code, so a deploy that changes the
  # markup must move the ETag even though no content changed. Pins the
  # fingerprint as a new build would, so it restores it after (this module is
  # already `async: false`, and the value is VM-global).
  test "a new build moves the delivery ETag so a 304 cannot keep old markup (#2463)",
       %{conn: conn} do
    original = KilnCMSWeb.BuildFingerprint.fingerprint()
    on_exit(fn -> KilnCMSWeb.BuildFingerprint.put(original) end)

    page = published_page("Rebuilt")
    assert [etag] = conn |> get(~p"/#{page.slug}") |> get_resp_header("etag")

    # Same build: still a match.
    assert conn
           |> put_req_header("if-none-match", etag)
           |> get(~p"/#{page.slug}")
           |> response(304)

    KilnCMSWeb.BuildFingerprint.put("another-build")

    rebuilt = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
    assert html_response(rebuilt, 200) =~ "Rebuilt"
    assert [etag2] = get_resp_header(rebuilt, "etag")
    refute etag2 == etag
  end

  test "a 404 for an unknown slug is not cacheable", %{conn: conn} do
    conn = get(conn, ~p"/no-such-slug-#{System.unique_integer([:positive])}")
    assert response(conn, 404)
    assert ["no-store"] = get_resp_header(conn, "cache-control")
  end

  test "delivery cache hits carry locale translations (no per-hit translations query)", %{
    conn: conn
  } do
    slug = "tr-#{System.unique_integer([:positive])}"
    en = published_page("EN page", %{slug: slug, locale: "en"})
    fr = published_page("FR page", %{slug: slug, locale: "fr"})

    # First request (default locale) resolves + caches the translations list.
    html = conn |> get(~p"/#{en.slug}") |> html_response(200)
    assert html =~ ~s(hreflang="fr")

    # Drop the French variant directly (no cache bust). A re-resolved request would
    # now find no French translation and omit its hreflang alternate.
    raw_delete("pages", fr.id)

    # The fr alternate is still present — proving translations are cached, not
    # re-queried on every delivery hit.
    assert conn |> get(~p"/#{en.slug}") |> html_response(200) =~ ~s(hreflang="fr")
  end

  describe "an organization's URL fields (#3194)" do
    # The canonical, hreflang and Open Graph URLs come from the org's host, and
    # neither field is an ETag input of its own, so a new one must move the
    # head generation or a revalidation keeps the old absolute URLs.
    test "a new custom domain answers a revalidation with the new canonical", %{conn: conn} do
      page = published_page("Moved")
      assert [etag] = conn |> get(~p"/#{page.slug}") |> get_resp_header("etag")

      stale = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
      assert response(stale, 304) == ""

      domain = "moved-#{System.unique_integer([:positive])}.example.org"
      original = Accounts.default_org()

      # The row rolls back with the sandbox, but the host cache is node-global:
      # drop what this test resolved, or later tests would get the moved domain
      # for the default org until the entry's TTL ran out.
      on_exit(fn ->
        keys = KilnCMSWeb.Tenant.host_cache_keys(original)
        keys = keys ++ KilnCMSWeb.Tenant.host_cache_keys(%{original | custom_domain: domain})
        Enum.each(Enum.uniq(keys), &Cachex.del(KilnCMS.Cache.Hosts.cache_name(), &1))
      end)

      # authorize?: false — an operator's org edit (`mix kiln.org_slugs` calls
      # the same action without an actor); the policy is not what is under test.
      org = Accounts.update_organization!(original, %{custom_domain: domain}, authorize?: false)

      canonical = "#{KilnCMSWeb.Tenant.base_url(org)}/#{page.slug}"
      assert canonical =~ domain

      moved = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
      assert html_response(moved, 200) =~ ~s(rel="canonical" href="#{canonical}")
      assert [etag2] = get_resp_header(moved, "etag")
      refute etag2 == etag
    end

    # A request that refilled the host cache with the old org just before the
    # bust (or a node that missed it) renders the old URLs. Its tag must name
    # them, or once the entry expires the new URLs would carry the same tag and
    # a client holding the stale body would keep getting 304s.
    test "a stale host entry serves old URLs under a tag the new ones don't share", %{
      conn: conn
    } do
      page = published_page("Raced")
      domain = "raced-#{System.unique_integer([:positive])}.example.org"
      original = Accounts.default_org()
      keys = KilnCMSWeb.Tenant.host_cache_keys(original)
      hosts = KilnCMS.Cache.Hosts.cache_name()

      on_exit(fn ->
        moved = KilnCMSWeb.Tenant.host_cache_keys(%{original | custom_domain: domain})
        Enum.each(Enum.uniq(keys ++ moved), &Cachex.del(hosts, &1))
      end)

      # authorize?: false — as above.
      Accounts.update_organization!(original, %{custom_domain: domain}, authorize?: false)

      # The bust also reaches this node's ClusterBust as a message, which deletes
      # the host keys again when it is handled. Let it land first, or it can
      # remove the stale entry planted below before the request reads it.
      _ = :sys.get_state(KilnCMS.Cache.ClusterBust)

      # The refill that raced the bust: the old org back under its hosts.
      Enum.each(keys, &Cachex.put(hosts, &1, original))
      stale = get(conn, ~p"/#{page.slug}")
      refute html_response(stale, 200) =~ domain
      assert [stale_etag] = get_resp_header(stale, "etag")

      # The entry expires; the next render has the new URLs.
      Enum.each(keys, &Cachex.del(hosts, &1))

      fresh = conn |> put_req_header("if-none-match", stale_etag) |> get(~p"/#{page.slug}")
      assert html_response(fresh, 200) =~ domain
    end

    test "an update that leaves the slug and domain alone keeps the ETag", %{conn: conn} do
      page = published_page("Renamed")
      org = Accounts.default_org()
      assert [etag] = conn |> get(~p"/#{page.slug}") |> get_resp_header("etag")

      # authorize?: false — as above.
      Accounts.update_organization!(org, %{name: org.name <> " renamed"}, authorize?: false)

      same = conn |> put_req_header("if-none-match", etag) |> get(~p"/#{page.slug}")
      assert response(same, 304) == ""
    end
  end
end
