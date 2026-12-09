defmodule KilnCMSWeb.SitemapController do
  @moduledoc """
  Auto-generated `sitemap.xml` and `robots.txt` for the public delivery
  frontend. Lists every published content record at its public URL — pages at
  `<base>/<slug>`, posts at `<base>/blog/<slug>`, and other content types at
  `<base>/<plural>/<slug>` — discovered through `KilnCMS.CMS.ContentTypes`. The
  base URL is the request's own tenant (`KilnCMSWeb.Tenant.base_url/1`), falling
  back to `:public_base_url` config for the default org.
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
      Cache.fetch(Cache.sitemap_key(org.id), @cache_ttl, fn -> sitemap_xml(build_urls(org)) end)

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

  def robots(conn, _params) do
    org = KilnCMSWeb.Tenant.current_org(conn)
    base_url = KilnCMSWeb.Tenant.base_url(org)

    body = """
    User-agent: *
    Allow: /

    Sitemap: #{base_url}/sitemap.xml
    #{news_sitemap_line(org, base_url)}\
    """

    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, body)
  end

  # Advertised only once a type has opted in (#2045): an empty news sitemap is
  # valid, but pointing Google News at one is noise.
  defp news_sitemap_line(org, base_url) do
    if KilnCMSWeb.NewsSitemapController.news_types(org.id) == [],
      do: "",
      else: "Sitemap: #{base_url}/news-sitemap.xml\n"
  end

  defp page_entries(records, prefix, org) do
    base_url = KilnCMSWeb.Tenant.base_url(org)

    Enum.map(records, fn record ->
      %{
        loc: "#{base_url}#{locale_prefix(record.locale)}#{public_path(record, prefix)}",
        lastmod: DateTime.to_iso8601(record.updated_at)
      }
    end)
  end

  # A record's canonical path: its multi-segment alias (#485) when set.
  defp public_path(%{path_alias: alias_path}, _prefix) when is_binary(alias_path),
    do: alias_path

  defp public_path(record, prefix), do: "#{prefix}/#{record.slug}"

  # Non-default locales are served under a `/<locale>` URL prefix.
  defp locale_prefix(locale) do
    if locale == KilnCMS.I18n.default_locale(), do: "", else: "/#{locale}"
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
