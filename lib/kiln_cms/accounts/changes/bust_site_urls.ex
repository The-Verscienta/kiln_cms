defmodule KilnCMS.Accounts.Changes.BustSiteUrls do
  @moduledoc """
  Moves what a site's absolute URLs were cached under when an organization's
  `slug` or `custom_domain` changes (#3194).

  Canonical, hreflang and Open Graph URLs come from `KilnCMSWeb.Tenant.base_url/1`
  at render time, and neither field is an input of the delivery `ETag`, so a
  revalidating client kept a `304` whose absolute URLs named the old host. This:

    * drops the org's host resolutions (`KilnCMS.Cache.Hosts`) under its old
      and new hosts, on every node. A request holds the org struct its host
      resolved to, for up to five minutes, so without this a page rendered
      after the bump below would still name the old host, under the new `ETag`;
    * bumps the head generation (`KilnCMS.Cache.bump_head_generation/1`) that
      the `ETag` folds in;
    * drops the sitemaps, feeds and `llms.txt`, which bake the base URL into
      their cached bodies;
    * purges the site's CDN key;
    * queues a re-fire of every published document of the site
      (`KilnCMS.Firing.SiteRefireWorker`, #3282). Fired artifacts bake
      absolute URLs in at fire time — a byline's link
      (`KilnCMS.Firing.Bylines`) — so they kept the old host until each
      document was next published, edited or re-fired by hand.

  Decided by comparing the row before and after, not with
  `Ash.Changeset.changing_attribute?/2`: `NormalizeOrgSlug` rewrites the slug,
  and a value equal to the stored one is no change at all.

  `after_transaction`, as `KilnCMS.CMS.Changes.BustBranding` explains: the bump
  is a cluster-wide put, and one sent before the commit lets a remote node
  render the old URLs under the new token.
  """
  use Ash.Resource.Change

  require Logger

  alias KilnCMS.Cache

  @url_fields [:slug, :custom_domain]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn changeset, result ->
      with {:ok, %{id: org_id} = org} <- result,
           true <- Enum.any?(@url_fields, &(Map.get(changeset.data, &1) != Map.get(org, &1))) do
        bust(changeset.data, org, org_id)
      end

      result
    end)
  end

  defp bust(previous, org, org_id) do
    hosts =
      Enum.uniq(
        KilnCMSWeb.Tenant.host_cache_keys(previous) ++ KilnCMSWeb.Tenant.host_cache_keys(org)
      )

    # Every node re-resolves the org from the next request. A lookup that read
    # before the commit cannot store its answer after this (FillGuard, #2972);
    # it serves that one request. A node that misses the message keeps its
    # entry for at most the host cache's TTL, and the page ETag names the
    # rendered base URL itself (ContentController), so the old URLs it serves
    # go out only under their own old tag.
    Cache.ClusterBust.broadcast_in(Cache.Hosts.cache_name(), hosts)
    Cache.bump_head_generation(org_id)

    # The aggregates that bake absolute URLs into a cached body, on every node.
    Cache.ClusterBust.broadcast([
      Cache.sitemap_key(org_id),
      Cache.news_sitemap_key(org_id),
      Cache.llms_key(org_id)
    ])

    Cache.bust_all_feeds(org_id)
    KilnCMS.CDN.purge_site(org_id)
    refire(org_id)
  end

  # The save has committed: a failure to queue the sweep is logged, never
  # raised into the caller as a failed update. `mix kiln.refire_all` re-fires
  # every artifact if one is lost.
  defp refire(org_id) do
    case KilnCMS.Firing.SiteRefireWorker.enqueue(org_id) do
      {:ok, _job} ->
        :ok

      {:error, error} ->
        Logger.warning("site URL change: re-fire of org #{org_id} not queued: #{inspect(error)}")
    end
  rescue
    error ->
      Logger.warning("site URL change: re-fire of org #{org_id} not queued: #{inspect(error)}")
  end
end
