defmodule Mix.Tasks.Kiln.RefireAll do
  @shortdoc "Re-fire every published document's artifacts (re-fire sweep)"
  @moduledoc """
  Enqueues a `KilnCMS.Firing.FireWorker` for every published Page, Post, and
  dynamic Entry, refreshing their fired artifacts on all surfaces. Run after a
  deploy that changes what firing produces — e.g. the `:llm` surface or the
  expanded schema.org `:json_ld` composition (#357, GEO) — so content
  published before the deploy picks the changes up.

      mix kiln.refire_all

  On a prod release, call the same sweep against the running node instead:

      /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()"

  Jobs run through the normal `:firing` Oban queue (bounded concurrency,
  retries); editorial state, versions, and timestamps are untouched.
  `GET /api/sync` reports each re-fired document as an upsert (#2584).

  ## Options

    * `--notify` sends each re-fired document to the webhook endpoints and the
      change feed as `<type>.updated` with `"reason": "refire"` (#2463), for
      headless consumers that cache on webhooks rather than revalidate. It
      sends no CDN purge per document: each site is purged once, when its
      fires have finished (`KilnCMS.Firing.SweepPurgeWorker`, #2584), if a
      purge URL is configured.
    * `--org <uuid>` sweeps one site only (`KilnCMS.Firing.Sweep.run_org/2`).
    * `--site <slug|domain>` names that site by its slug or custom domain
      instead.

  `--org` and `--site` combine with `--notify`, and not with each other:

      mix kiln.refire_all --notify
      mix kiln.refire_all --site docs --notify
      /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run(notify: true)"
      /app/bin/kiln_cms rpc 'KilnCMS.Firing.Sweep.run_org("<org uuid>", notify: true)'
  """
  use Mix.Task

  alias KilnCMS.Accounts

  @requirements ["app.start"]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} =
      OptionParser.parse!(args, strict: [notify: :boolean, org: :string, site: :string])

    notify? = Keyword.get(opts, :notify, false)

    counts =
      case scope(opts) do
        :all -> KilnCMS.Firing.Sweep.run(notify: notify?)
        {:org, org_id} -> KilnCMS.Firing.Sweep.run_org(org_id, notify: notify?)
      end

    total = counts |> Map.values() |> Enum.sum()

    Mix.shell().info(
      "Enqueued re-fire jobs for #{total} published document(s): #{inspect(counts)}"
    )
  end

  defp scope(opts) do
    case {opts[:org], opts[:site]} do
      {nil, nil} -> :all
      {org, nil} -> {:org, org!(org)}
      {nil, site} -> {:org, site!(site)}
      {_org, _site} -> Mix.raise("Pass --org or --site, not both")
    end
  end

  # An operator's task with no person to act as: the lookups the tenant
  # resolution itself makes (`KilnCMSWeb.Tenant`), unauthorized like them.
  defp org!(value) do
    with {:ok, id} <- Ecto.UUID.cast(value),
         # authorize?: false — an operator naming a site from the shell; no actor exists
         {:ok, %{id: org_id}} <- Accounts.get_organization(id, authorize?: false) do
      org_id
    else
      _ -> Mix.raise("No site with id #{inspect(value)}")
    end
  end

  defp site!(value) do
    # authorize?: false — an operator naming a site from the shell; no actor exists
    case Accounts.get_organization_by_slug(value, authorize?: false) do
      {:ok, %{id: org_id}} ->
        org_id

      _ ->
        # authorize?: false — an operator naming a site from the shell; no actor exists
        case Accounts.get_organization_by_domain(String.downcase(value), authorize?: false) do
          {:ok, %{id: org_id}} -> org_id
          _ -> Mix.raise("No site with slug or custom domain #{inspect(value)}")
        end
    end
  end
end
