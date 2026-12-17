# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting
defmodule KilnCMS.Firing.Sweep do
  @moduledoc """
  Re-fires **every published document** by enqueueing one `FireWorker` job per
  record (#357, GEO deploy note).

  For deploys that change what firing produces — a new surface (`:llm`), an
  expanded `:json_ld` composition — content published *before* the deploy keeps
  its old artifacts until re-fired. This sweep brings the whole corpus current
  without touching editorial state: no version rows, no `updated_at` churn,
  just fresh artifacts.

  Runs through the normal `:firing` Oban queue, so a large corpus re-fires with
  bounded concurrency and per-document retries, and each job also re-runs the
  reference invalidation + search indexing a real publish would. Firing is
  idempotent (artifacts upsert), so overlapping with in-flight publish jobs is
  harmless.

  Invocation:

      mix kiln.refire_all                                # dev / checkout
      /app/bin/kiln_cms rpc "KilnCMS.Firing.Sweep.run()" # prod release (running node)

  ## Telling delivery consumers (`notify: true`)

  By default the sweep is silent: the artifacts change and nothing is told.
  A headless consumer revalidating by `ETag` sees the new body, but one that
  caches on a webhook does not. `run(notify: true)` (`mix kiln.refire_all
  --notify`) announces each document whose fire completes as
  `<type>.updated` with `"reason" => "refire"` in its payload (#2463) — to the
  webhook endpoints and the public change feed only. Not to automation or
  federation: a re-render is not an edit, and every published document at once
  would run every "on updated" rule and announce the whole site to its
  followers. Not to the CDN purge either, which would fire once per document
  for the length of the sweep. Instead, each site it queued fires for gets
  one purge once those fires have finished (`KilnCMS.Firing.SweepPurgeWorker`,
  #2584), when a purge URL is configured.

  ## One site

  `run_org/2` (`mix kiln.refire_all --org <id>` or `--site <slug|domain>`)
  sweeps one org, with the same options.

  Multi-tenancy (epic #336, strict mode #419): reads iterate
  `KilnCMS.Accounts.list_org_ids/0` and run per-tenant — the same pattern as
  the AshOban schedulers — so the sweep covers every site and works under
  strict (`global?: false`) tenancy.
  """

  import Ecto.Query, only: [from: 2]

  require Ash.Query
  require Logger

  alias KilnCMS.Firing.FireWorker

  # The storage tiers with fired artifacts — the same set
  # `KilnCMS.Firing.References` resolves job type strings against.
  defp resources, do: KilnCMS.CMS.ContentTypes.blocks_resources()

  # Oban.insert_all skips unique checks, so insert in modest chunks to keep
  # any single INSERT bounded; duplicates with in-flight publish jobs are fine.
  @chunk 500

  @doc """
  Enqueue a re-fire for every published document. Returns `%{type => count}`.

  Options:

    * `:notify` (default `false`) — announce each re-fired document to the
      webhook endpoints and the change feed (see "Telling delivery consumers"
      above).
  """
  @spec run(keyword()) :: %{atom() => non_neg_integer()}
  def run(opts \\ []) do
    notify? = Keyword.get(opts, :notify, false)
    args = job_args(notify?)

    zero = Map.new(resources(), fn {type, _resource} -> {type, 0} end)

    counts =
      KilnCMS.Accounts.list_org_ids()
      |> Enum.map(&sweep_org_types(&1, args, notify?))
      |> Enum.reduce(zero, &Map.merge(&2, &1, fn _type, a, b -> a + b end))

    total = counts |> Map.values() |> Enum.sum()
    Logger.info("Re-fire sweep enqueued #{total} documents: #{inspect(counts)}")
    counts
  end

  @doc """
  Enqueue a re-fire for every published document of one site. Returns
  `%{type => count}`, as `run/1` does.

  For a change that moves every fired artifact of one org at once and nothing
  else: a new `slug` or `custom_domain` (#3282), whose byline and other
  absolute URLs are baked into the artifacts at fire time
  (`KilnCMS.Firing.Bylines`). Bounded the same way: one tenant, published
  rows, ids only, inserted in `#{@chunk}`-job chunks. Silent, like `run/1`
  without `notify: true`.
  """
  @spec run_org(Ash.UUID.t(), keyword()) :: %{atom() => non_neg_integer()}
  def run_org(org_id, opts \\ []) when is_binary(org_id) do
    notify? = Keyword.get(opts, :notify, false)
    counts = sweep_org_types(org_id, job_args(notify?), notify?)

    total = counts |> Map.values() |> Enum.sum()
    Logger.info("Re-fire sweep of org #{org_id} enqueued #{total} documents: #{inspect(counts)}")
    counts
  end

  # A notifying sweep's job says who hears (`FireWorker`). Its own key, not
  # `"refire"`: `KilnCMS.Firing.refire/3` dedupes pending jobs on that flag,
  # and a refire swallowed by a pending sweep job would lose the CDN purge,
  # automation and federation its full announcement owes them.
  defp job_args(true), do: %{"announce" => "delivery"}
  defp job_args(false), do: %{}

  # Every type of one org; a notifying sweep that queued anything there also
  # queues that site's end-of-sweep purge (#2584).
  defp sweep_org_types(org_id, args, notify?) do
    counts =
      Map.new(resources(), fn {type, resource} ->
        {type, sweep_org(type, resource, org_id, args, {:all, false})}
      end)

    if notify? and Enum.any?(counts, fn {_type, n} -> n > 0 end),
      do: KilnCMS.Firing.SweepPurgeWorker.schedule(org_id)

    counts
  end

  defp sweep_org(type, resource, org_id, args, {only, dedupe?}) do
    # authorize?: false — kept deliberately (#1402): converting this to the firing system
    # actor would mean admitting `Checks.SystemActor` on the `Content` read
    # policy — a standing grant over every document on every site, drafts
    # included, to every system caller. That is much wider than this one call.
    # What bounds it instead is the query: one org's tenant, `state ==
    # :published`, and a select of `[:id, :org_id]`, so nothing but ids leaves
    # here and they leave as Oban job args.
    resource
    |> Ash.Query.filter(state == :published)
    |> only(only)
    |> Ash.Query.select([:id, :org_id])
    |> Ash.stream!(authorize?: false, tenant: org_id, stream_with: :full_read)
    |> Stream.map(&{&1.org_id, to_string(type), &1.id})
    |> enqueue(args, dedupe?)
  end

  @doc """
  Enqueue a re-fire for every published document of a single type.

  Used when a type's SEO pattern changes (#1135) — only that type's
  documents need new `:json_ld` artifacts, not the whole corpus.
  Bounded via `Oban.insert_all` in `@chunk`-sized inserts, same as `run/1`.
  Silent, like `run/1` without `notify: true`.

  Options:

    * `:only` (default `:all`) — `:translations` re-fires only the type's
      locale variants: its published rows outside the default locale. Those
      are the rows a field's `:fallback` mode can fill (#2905). The default
      locale ends every chain, so its artifacts never inherit
      (`KilnCMS.I18n.RefireInheritingWorker` skips it for the same reason).
    * `:dedupe` (default `false`) — skip a document that already has a fire
      waiting to start (`KilnCMS.Firing.FireWorker.enqueue_backfill/2` with
      `change: true`), so a burst of sweeps of one type (a field-sync import
      deleting several fields, #3416) queues each document once, not once
      per sweep. A fire already running does not count: it may have read the
      row before the change that asked for this sweep.
  """
  @spec sweep_type(Ash.UUID.t(), String.t() | atom(), keyword()) :: non_neg_integer()
  def sweep_type(org_id, type_name, opts \\ [])
      when is_binary(type_name) or is_atom(type_name) do
    type_str = to_string(type_name)
    only = {Keyword.get(opts, :only, :all), Keyword.get(opts, :dedupe, false)}

    case Enum.find(KilnCMS.CMS.ContentTypes.all(), fn ct -> to_string(ct.type) == type_str end) do
      %{type: type, resource: resource} ->
        sweep_org(type, resource, org_id, %{}, only)

      nil ->
        case KilnCMS.CMS.ContentTypes.dynamic_all(org_id)
             |> Enum.find(fn d -> d.type == type_str end) do
          %{definition: %{id: def_id}} ->
            sweep_dynamic_type(org_id, def_id, only)

          _ ->
            0
        end
    end
  end

  defp sweep_dynamic_type(org_id, type_definition_id, {only, dedupe?}) do
    # authorize?: false — as in `sweep_org/5` above: a system content grant
    # would cover every draft on every site, while this is one tenant,
    # published only, ids only — and one dynamic type narrower.
    KilnCMS.CMS.Entry
    |> Ash.Query.filter(state == :published and type_definition_id == ^type_definition_id)
    |> only(only)
    |> Ash.Query.select([:id, :org_id])
    |> Ash.stream!(authorize?: false, tenant: org_id, stream_with: :full_read)
    |> Stream.map(&{&1.org_id, "entry", &1.id})
    |> enqueue(%{}, dedupe?)
  end

  # Fire jobs for `{org_id, type, id}` targets, `@chunk` at a time. Counts
  # the jobs inserted.
  defp enqueue(targets, args, dedupe?) do
    targets
    |> Stream.chunk_every(@chunk)
    |> Enum.reduce(0, fn chunk, count -> count + insert(chunk, args, dedupe?) end)
  end

  defp insert(chunk, args, false) do
    chunk
    |> Enum.map(fn {org_id, type, id} ->
      args
      |> Map.merge(%{"org_id" => org_id, "type" => type, "id" => id})
      |> FireWorker.new()
    end)
    |> Oban.insert_all()

    length(chunk)
  end

  # Only `sweep_type/3` asks for this, and its jobs carry no extra args.
  defp insert(chunk, args, true) when map_size(args) == 0,
    do: FireWorker.enqueue_backfill(chunk, change: true)

  # `is_nil/1` too, to keep the rows `RefireInheritingWorker` keeps: SQL's
  # `!=` would drop a row with no locale.
  defp only(query, :all), do: query

  defp only(query, :translations) do
    default = KilnCMS.I18n.FieldLocalization.source_locale()
    Ash.Query.filter(query, is_nil(locale) or locale != ^default)
  end

  @doc """
  How many `:firing` jobs are still pending — poll this after `run/1` to watch
  the sweep drain (`0` = done).
  """
  @spec pending() :: non_neg_integer()
  def pending do
    KilnCMS.Repo.aggregate(
      from(j in Oban.Job,
        where: j.queue == "firing" and j.state in ~w(scheduled available executing retryable)
      ),
      :count
    )
  end
end
