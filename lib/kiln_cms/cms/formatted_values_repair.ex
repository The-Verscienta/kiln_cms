defmodule KilnCMS.CMS.FormattedValuesRepair do
  @moduledoc """
  Stores the values of every formatted text field as a save of the field would
  store them (`KilnCMS.CMS.TextFormat.sanitize/1`), on every site (#3944).

  Changing plain text to formatted text converts what records hold
  (`KilnCMS.CMS.Changes.SyncFieldValues`). Releases before that left the values
  as they were typed, and a node still on such a release can do so during a
  rolling deploy. Which fields were changed that way is not recorded anywhere,
  so this looks at the values of all of them, at every depth: top-level fields,
  group and item sub-fields, item settings and link fields with their edges, in
  live values, unpublished changes and the trash.

  A field that was always formatted text can hold such a value too: an earlier
  release kept some malformed markup as it was typed.

  ## What it writes

  Each field is read in pages of 500 records and without a lock. Only a record
  that holds a value a save would not have stored is written, so a run that finds
  none writes nothing and holds nothing up. For the others, one transaction per
  page:

    1. the field's definition and advisory locks are taken in the order of
       `KilnCMS.CMS.FieldValueLock`, and the definition is read again. A field
       changed since is left for the next attempt;
    2. the records found are locked, read again and rewritten
       (`KilnCMS.CMS.FieldRetype.Store.clean/5`). Their `lock_version` moves, so
       an editor who had one open is told it changed; `updated_at` and versions
       are left alone, as by a change of type;
    3. the published ones, and their translations, are queued to fire again in
       the same transaction, so no record is repaired without its artifacts
       following. Those fires are announced to the webhook endpoints and the
       change feed, and the site's CDN is purged when they are done
       (`KilnCMS.Firing.Sweep.notify_documents/3`): a copy kept downstream holds
       the text as it was. A long run can announce a document, and purge a site,
       more than once.

  A page that is committed stays so. A run that is stopped, or fails half way,
  loses only the page it was on, and the next one goes on from what is left.

  What the sanitizer takes out is gone from the record. A version saved before
  still holds it. Each repaired field is logged at info, with how many records
  and the ids of the first ones, never a value.

  ## When it runs

  `KilnCMS.Application` enqueues it on boot, ten minutes out, so migrations and
  a rolling deploy are normally over first; what an old node leaves later, the
  next boot's run takes. Until it has run, what the APIs serve from a record is
  sanitized as it is read (`KilnCMS.CMS.Preparations.CleanFormattedText`), but
  artifacts fired before the upgrade are served as they were fired:
  `KilnCMS.Release.repair_formatted_values/1` runs it at once, with
  `dry_run: true` to only count.

  One run waits or executes at a time, at the database level, and it is
  idempotent. A finished run does not hold the next one back, or a node that
  starts late in a long deploy would queue nothing.
  `config :kiln_cms, :formatted_values_repair_on_boot, false` turns the boot
  enqueue off (the test and e2e builds do).

  A field that cannot be read or repaired is logged (at warning) and counted
  under `:failed`, and the run goes on to the next. A run with any failure ends
  the job in error, so Oban retries it with backoff, up to three attempts. A
  field whose content type is not registered any more is counted as skipped: no
  table is known to hold its values.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: :infinity,
      fields: [:worker],
      states: :incomplete
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldRetype.Place
  alias KilnCMS.CMS.FieldRetype.Store
  alias KilnCMS.CMS.FieldValueLock
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.CMS.FormattedValues
  alias KilnCMS.Firing.Sweep
  alias KilnCMS.Repo

  @logged_ids 20
  @page 500

  @typedoc """
  What a run did: how many records it repaired (or, in a dry run, would), how
  many fields it skipped or failed on, and each field with records to repair as
  `%{org_id, type, field, ids}`. A record with two such fields counts twice.
  """
  @type result :: %{
          repaired: non_neg_integer(),
          skipped: non_neg_integer(),
          failed: non_neg_integer(),
          fields: [map()],
          dry_run?: boolean()
        }

  @impl Oban.Worker
  def timeout(_job), do: :infinity

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    result = run()

    if result.failed > 0 do
      Logger.warning("formatted values repair: #{summary(result)}; retrying")
      {:error, "formatted values repair failed for #{result.failed} field(s)"}
    else
      if result.repaired > 0, do: Logger.info("formatted values repair: #{summary(result)}")
      :ok
    end
  end

  @doc """
  Run the repair. Options: `dry_run: true` reads and reports without writing;
  `org_id:` limits it to one site, and raises `ArgumentError` if it is not a
  UUID. See the moduledoc.

  `before_repair:` is a test seam: a one-argument function called with a field's
  definition between the read that found values on a page and their repair.
  Nothing else passes it.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    run_opts = %{
      dry_run?: opts[:dry_run] == true,
      before_repair: Keyword.get(opts, :before_repair, fn _definition -> :ok end)
    }

    empty = %{repaired: 0, skipped: 0, failed: 0, fields: [], dry_run?: run_opts.dry_run?}

    opts[:org_id]
    |> org_id!()
    |> formatted_fields()
    |> Enum.reduce(empty, &tally(repair(&1, run_opts), &1, &2))
    |> Map.update!(:fields, &Enum.reverse/1)
  end

  @doc "A one-line summary of a run's result."
  @spec summary(result()) :: String.t()
  def summary(result) do
    verb = if result.dry_run?, do: "would repair", else: "repaired"

    "#{verb} #{result.repaired} record(s) in #{length(result.fields)} field(s), " <>
      "#{result.skipped} skipped (unknown type), #{result.failed} failed"
  end

  defp org_id!(nil), do: nil

  defp org_id!(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, uuid} -> uuid
      :error -> raise ArgumentError, "org_id is not a UUID: #{inspect(org_id)}"
    end
  end

  # Ids only, across every site: each definition is then read in its own. A
  # format this release does not know is sanitized on write as well
  # (`FieldDefinition.sanitized_text?/1`).
  defp formatted_fields(org_id) do
    query =
      from(f in "field_definitions",
        where: f.field_type == "text" and f.format != "plain",
        order_by: [f.org_id, f.id],
        select: {type(f.org_id, Ecto.UUID), type(f.id, Ecto.UUID)}
      )

    query =
      if org_id,
        do: from(f in query, where: f.org_id == type(^org_id, Ecto.UUID)),
        else: query

    Repo.all(query)
  end

  # What became of the field: `{ids repaired, how it ended}` under its name.
  defp repair({org_id, id}, run_opts) do
    with {:ok, found} <- guarded(fn -> locate(id, org_id) end),
         {:ok, ids} <- guarded(fn -> Store.holding(found.place, found.target) end) do
      {repaired, ending} =
        ids |> Enum.chunk_every(@page) |> repair_pages(found, run_opts)

      {:repaired, describe(found, repaired), ending}
    end
  end

  # What is done stays done when a later page fails.
  defp repair_pages(pages, found, run_opts) do
    Enum.reduce_while(pages, {[], :ok}, fn page, {repaired, :ok} ->
      page |> guarded_page(found, run_opts) |> page_done(repaired)
    end)
  end

  defp guarded_page(page, found, run_opts),
    do: guarded(fn -> repair_page(page, found, run_opts) end)

  defp page_done({:ok, ids}, repaired), do: {:cont, {repaired ++ ids, :ok}}
  defp page_done({:error, _reason} = error, repaired), do: {:halt, {repaired, error}}

  defp repair_page(page, found, run_opts) do
    with {:ok, [_ | _] = ids} <-
           Store.unclean(page, found.place, found.target, &FormattedValues.text/1),
         do: rewrite(found, ids, run_opts)
  end

  # A boundary: one broken field must not keep the others from their repair, and
  # what is raised may quote a value. The time limit is a page's.
  defp guarded(fun) do
    Repo.with_timeout(SyncFieldValues.retype_timeout(), fun)
  rescue
    error -> {:error, "#{inspect(error.__struct__)} was raised"}
  end

  # Where the field's values are, or `:gone` when it holds none to repair: it
  # was deleted or made plain since it was listed, or its parent is gone.
  defp locate(id, org_id) do
    with {:ok, definition} <- FlexiblePath.fetch(id, org_id),
         {:formatted, true} <- {:formatted, formatted?(definition)},
         {:ok, top, place} <- Place.locate(definition),
         {:orphaned, false} <- {:orphaned, FieldDefinition.orphaned?(top)},
         {:ok, resource} <- SyncFieldValues.target_resource(top),
         {:ok, table, filter, params} <- SyncFieldValues.target(top) do
      {:ok,
       %{
         definition: definition,
         top: top,
         place: place,
         resource: resource,
         target: {table, filter, params}
       }}
    else
      {:formatted, false} -> :gone
      {:orphaned, true} -> :skipped
      :error -> :skipped
      {:error, :gone} -> :gone
      {:error, reason} -> {:error, "its values can't be reached (#{reason})"}
    end
  end

  defp formatted?(definition),
    do: definition.field_type == :text and FieldDefinition.sanitized_text?(definition)

  defp rewrite(_found, ids, %{dry_run?: true}), do: {:ok, ids}

  defp rewrite(%{definition: definition} = found, ids, run_opts) do
    run_opts.before_repair.(definition)

    Repo.transaction(
      fn ->
        with :ok <- FieldValueLock.lock_fields([definition]),
             :ok <- unchanged(found),
             {:ok, repaired} <-
               Store.clean(
                 ids,
                 found.place,
                 found.target,
                 found.resource,
                 &FormattedValues.text/1
               ),
             :ok <- refire(found, repaired) do
          repaired
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end,
      timeout: SyncFieldValues.retype_timeout()
    )
  end

  # Under the locks: the field and its parents as they were when its values
  # were read, or the ids found say nothing about it now.
  defp unchanged(%{definition: definition, top: %{id: top_id}, place: place}) do
    case locate(definition.id, definition.org_id) do
      {:ok, %{top: %{id: ^top_id}, place: ^place}} -> :ok
      _changed -> {:error, "the field was changed while it was being read"}
    end
  end

  defp refire(_found, []), do: :ok

  defp refire(%{top: top, resource: resource}, repaired) do
    Sweep.notify_documents(top.org_id, resource, Enum.map(repaired, &Ecto.UUID.load!/1))
    :ok
  end

  defp describe(%{top: top, place: place}, ids) do
    %{
      org_id: top.org_id,
      type: type_name(top),
      field: Place.path(place),
      ids: Enum.map(ids, &Ecto.UUID.load!/1)
    }
  end

  # For the report only. An archived type's records are repaired as well.
  defp type_name(%{type_definition_id: id, org_id: org_id}) when is_binary(id) do
    case CMS.get_type_definition_including_archived(id,
           actor: CMS.Housekeeping.system(:cms_registry),
           tenant: org_id
         ) do
      {:ok, %{name: name}} -> name
      _unreadable -> "entry"
    end
  end

  defp type_name(%{content_type: type}), do: to_string(type)

  defp tally({:repaired, field, ending}, listed, acc),
    do: acc |> add(field) |> ended(ending, listed)

  defp tally(:skipped, _listed, acc), do: %{acc | skipped: acc.skipped + 1}

  defp tally({:error, _reason} = ending, listed, acc), do: ended(acc, ending, listed)
  defp tally(:gone, _listed, acc), do: acc

  defp add(acc, %{ids: []}), do: acc

  defp add(acc, field) do
    log(field, acc.dry_run?)
    %{acc | repaired: acc.repaired + length(field.ids), fields: [field | acc.fields]}
  end

  defp ended(acc, :ok, _listed), do: acc

  defp ended(acc, {:error, reason}, {org_id, id}) do
    Logger.warning("formatted values repair of field #{id} in org #{org_id} failed: #{reason}")
    %{acc | failed: acc.failed + 1}
  end

  defp log(field, dry_run?) do
    verb = if dry_run?, do: "would rewrite", else: "rewrote"

    Logger.info(
      "formatted values repair #{verb} #{field.field} on #{length(field.ids)} " <>
        "#{field.type} record(s) in org #{field.org_id}: #{listed(field.ids)}"
    )
  end

  @doc "The first ids of a repaired field, as text."
  @spec listed([String.t()]) :: String.t()
  def listed(ids) do
    {shown, rest} = Enum.split(ids, @logged_ids)
    more = if rest == [], do: "", else: " and #{length(rest)} more"
    Enum.join(shown, ", ") <> more
  end

  @doc """
  Queue the repair ten minutes out, unless one is already queued or running.
  Never raises: a node must not fail to start because this could not be queued.
  """
  @spec enqueue() :: :ok
  def enqueue do
    case %{} |> new(schedule_in: 600) |> Oban.insert() do
      {:ok, _job} -> :ok
      {:error, reason} -> log_failure(reason)
    end
  rescue
    error -> log_failure(error)
  end

  defp log_failure(reason) do
    Logger.warning("formatted values repair not queued: #{inspect(reason)}")
    :ok
  end
end
