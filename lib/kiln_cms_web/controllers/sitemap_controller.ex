defmodule KilnCMSWeb.SitemapController do
  @moduledoc """
  Auto-generated `sitemap.xml` and `robots.txt` for the public delivery
  frontend. Lists every published content record at its public URL — pages at
  `<base>/<slug>`, posts at `<base>/blog/<slug>`, and other content types at
  `<base>/<plural>/<slug>` — discovered through `KilnCMS.CMS.ContentTypes`. The
  base URL is the request's own tenant (`KilnCMSWeb.Tenant.base_url/1`), falling
  back to `:public_base_url` config for the default org.

  `robots.txt` carries the site's own rules and AI presets from
  `/editor/robots-txt` (#2469, `KilnCMS.RobotsTxt`), then the Sitemap lines.
  A site with no rules, or whose rules cannot be read, serves every crawler
  allowed: never a 5xx, which crawlers read as "disallow everything".
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Cache
  alias KilnCMS.CMS.ContentTypes

  # The sitemaps protocol caps a single sitemap at 50,000 URLs. Enforce that as a
  # hard ceiling so the per-request scan (and response) is bounded no matter how
  # much published content exists.
  @max_urls 50_000

  # Repeated hits within this window reuse the rendered XML instead of
  # re-scanning every published row. This aggregate key isn't a single
  # `{type, slug}`, so per-record `Cache.bust/2` (the usual publish path) leaves
  # it alone — the short TTL (plus any blast-radius `bust_published/0`) bounds
  # how stale the sitemap can get, which is fine for crawlers.
  @cache_ttl :timer.minutes(5)

  # Every interpolated value is escaped by KilnCMS.Xml.escape/1, served as application/xml.
  # sobelow_skip ["XSS.SendResp"]
  def index(conn, _params) do
    # Per-org sitemap (epic #336): each site lists only its own published URLs.
    org = KilnCMSWeb.Tenant.current_org(conn)

    xml =
      Cache.fetch(
        Cache.sitemap_key(org.id),
        @cache_ttl,
        fn -> sitemap_xml(build_urls(org)) end,
        began: KilnCMSWeb.Tenant.resolution_began(conn)
      )

    conn
    |> put_resp_content_type("application/xml")
    |> send_resp(200, xml)
  end

  # No actor + `authorize?: true` ⇒ the read policy returns published records
  # only, which is exactly what belongs in a public sitemap. Each type's read is
  # capped, and accumulation stops once the overall ceiling is reached.
  # Dynamic types (D17) are included — their entries carry the same read policy.
  defp build_urls(org) do
    Enum.reduce_while(ContentTypes.all_for_org(org.id), [], fn ct, acc ->
      remaining = @max_urls - length(acc)

      if remaining <= 0 do
        {:halt, acc}
      else
        # Pass the descriptor itself (not `ct.type`) so a type archived while
        # the sitemap builds can't turn into a registry-lookup miss.
        entries =
          ct
          |> ContentTypes.list!(
            authorize?: true,
            tenant: org.id,
            # Only the three fields the XML uses — at the 50k ceiling, full
            # rows (blocks + embeddings) would be a large memory spike per
            # rebuild.
            query: [
              select: [:slug, :path_alias, :locale, :updated_at],
              # `noindex` documents (#2256) stay out of the sitemap; filtered in
              # the query so the per-type cap counts only listed rows.
              filter: [noindex: false],
              limit: remaining
            ]
          )
          |> page_entries(ContentTypes.public_prefix(ct), org)

        {:cont, acc ++ entries}
      end
    end)
  end

  # The body is `KilnCMS.RobotsTxt.render/2`: every admin-written value is
  # re-checked there and written one per line, and the response is text/plain.
  # sobelow_skip ["XSS.SendResp"]
  def robots(conn, _params) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    {body, status} = robots_txt(org)

    conn
    |> put_resp_content_type("text/plain")
    |> robots_cache_control(status)
    |> send_resp(200, body)
  end

  @doc """
  `org`'s robots.txt body (#2469) and whether its rules were read (`:ok`) or
  the row could not be read (`:unavailable`, rendered as every crawler
  allowed). Shared with `/editor/robots-txt`'s preview, so the page shows the
  file exactly as served.
  """
  @spec robots_txt(KilnCMS.Accounts.Organization.t()) :: {String.t(), :ok | :unavailable}
  def robots_txt(org) do
    settings = KilnCMS.RobotsTxt.resolve(org)
    status = if settings == :unavailable, do: :unavailable, else: :ok
    {KilnCMS.RobotsTxt.render(settings, sitemap_urls(org)), status}
  end

  # The fallback is served 200 (a 5xx robots.txt reads as "disallow
  # everything"), but never kept: the next request should get the site's own
  # rules as soon as the row can be read again.
  defp robots_cache_control(conn, :unavailable),
    do: put_resp_header(conn, "cache-control", "no-store")

  defp robots_cache_control(conn, :ok), do: conn

  # The sitemaps robots.txt advertises, on the site's own host. The news
  # sitemap only once a type has opted in (#2045): an empty news sitemap is
  # valid, but pointing Google News at one is noise.
  defp sitemap_urls(org) do
    base_url = KilnCMSWeb.Tenant.base_url(org)

    if KilnCMSWeb.NewsSitemapController.news_types(org.id) == [],
      do: ["#{base_url}/sitemap.xml"],
      else: ["#{base_url}/sitemap.xml", "#{base_url}/news-sitemap.xml"]
  end

  defp page_entries(records, prefix, org) do
    base_url = KilnCMSWeb.Tenant.base_url(org)

    Enum.map(records, fn record ->
      %{
        # One rule for the sitemap and IndexNow (#2257): `KilnCMS.PublicUrl`.
        loc: KilnCMS.PublicUrl.url(base_url, record, prefix),
        lastmod: DateTime.to_iso8601(record.updated_at)
      }
    end)
  end

  defp sitemap_xml(urls) do
    body =
      Enum.map_join(urls, "\n", fn %{loc: loc, lastmod: lastmod} ->
        "  <url><loc>#{escape(loc)}</loc><lastmod>#{lastmod}</lastmod></url>"
      end)

    """
    <?xml version="1.0" encoding="UTF-8"?>
    <urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
    #{body}
    </urlset>
    """
  end

  # Shared with the feeds and the XLIFF export (`KilnCMS.Xml`). This used to be
  # a three-character copy that let a control byte through — which is what a
  # duplicated escaper always drifts into, and one control byte makes the whole
  # sitemap unparseable rather than one URL.
  defdelegate escape(value), to: KilnCMS.Xml
end
