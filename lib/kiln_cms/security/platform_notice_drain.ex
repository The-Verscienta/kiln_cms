defmodule KilnCMS.Security.PlatformNoticeDrain do
  @moduledoc """
  Delivers the platform notices still pending, now, on this node (#3509): the
  step to run before rolling back to v1.13.0.

  A platform notice (`KilnCMS.Security.AlertDispatch` on the
  `:platform_notice` channel) is written when a platform admin turns a
  platform alert kind off (#2811) or signs out everyone on every site
  (#3487), and the `:deliver_alert` trigger sends it within a minute. v1.13.0
  cannot load such a row, so one still pending when the last node on this
  release stops is never sent. What a delivery leaves behind does survive a
  rollback: the bell rows (`:security_notice`, anchored as a platform alert)
  and the mail jobs, rendered when they are queued, are rows v1.13.0 reads.

      bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'
      mix kiln.security.drain_platform_notices [--dry-run]

  Run it on a node still on this release, and run it again as the last step
  before the last such node stops: a notice raised after the first run is
  pending again.

  ## As whom

  The `:operator` system actor (`KilnCMS.SystemActor.resolve/1`, so a test
  can take the grant away). It reads `:undelivered_platform_notices`, with
  `authorize_with: :error`, so a refused read raises rather than reading as
  "nothing waiting". Each notice is then delivered through
  `KilnCMS.Security.deliver_alert_dispatch/2`, the alert trigger's own action,
  one transaction per notice: the row is locked and its stamp re-checked
  there, so a notice the trigger, a v1.13.0 job or another drain delivered
  meanwhile is not sent again, and is reported as already delivered. No
  `authorize?: false`, and no second way of sending.

  ## What it skips

    * A notice marked failed (`failed_at`): its delivery exhausted its
      attempts earlier. Reported, not sent.
    * A notice raised more than a day ago: the trigger no longer sends it
      either. Reported, not sent.

  A notice that cannot be delivered (the action returns an error, or one of
  the delivery's reads raises, as it does to make the trigger retry) is
  reported with the error's kind and left pending, and the drain goes on to
  the next; a delivery is one transaction, so nothing of it is left behind. The report names notices
  by id and the time they were raised only, never a recipient, an address
  or a name, and an error by its module only, never its message.
  """

  require Logger

  alias KilnCMS.Security
  alias KilnCMS.SystemActor

  @max_age_seconds 86_400

  @typedoc """
  What a run did, as notice ids: `delivered` (in a dry run, would be),
  `already_delivered` (delivered by another run between the read and the
  lock), `failed` (`{id, error kind}`, left pending), `too_old` and
  `marked_failed` (skipped), and `raised_at` (each listed id's
  `inserted_at`, for the report).
  """
  @type result :: %{
          delivered: [Ecto.UUID.t()],
          already_delivered: [Ecto.UUID.t()],
          failed: [{Ecto.UUID.t(), String.t()}],
          too_old: [Ecto.UUID.t()],
          marked_failed: [Ecto.UUID.t()],
          raised_at: %{Ecto.UUID.t() => DateTime.t()},
          dry_run?: boolean()
        }

  @doc """
  Run the drain. `dry_run: true` reads and reports without sending.

  `around_deliver:` is a test seam: a two-argument function called with each
  notice, after the read that found it, and a zero-argument function that
  delivers it (resolving the actor as it runs) and must be called and its
  result returned. A test can act in that window, or run the delivery under
  another actor. Nothing else passes it.
  """
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    dry_run? = opts[:dry_run] == true
    around = Keyword.get(opts, :around_deliver, fn _notice, deliver -> deliver.() end)

    notices =
      Security.list_undelivered_platform_notices!(
        actor: SystemActor.resolve(:operator),
        authorize_with: :error
      )

    empty = %{
      delivered: [],
      already_delivered: [],
      failed: [],
      too_old: [],
      marked_failed: [],
      raised_at: Map.new(notices, &{&1.id, &1.inserted_at}),
      dry_run?: dry_run?
    }

    cutoff = DateTime.add(DateTime.utc_now(), -@max_age_seconds, :second)

    notices
    |> Enum.reduce(empty, &drain(&1, &2, cutoff, around))
    |> Map.new(fn
      {key, list} when is_list(list) -> {key, Enum.reverse(list)}
      pair -> pair
    end)
  end

  defp drain(%{failed_at: %DateTime{}} = notice, acc, _cutoff, _around),
    do: add(acc, :marked_failed, notice.id)

  defp drain(notice, acc, cutoff, around) do
    cond do
      DateTime.compare(notice.inserted_at, cutoff) != :gt -> add(acc, :too_old, notice.id)
      acc.dry_run? -> add(acc, :delivered, notice.id)
      true -> deliver(notice, acc, around)
    end
  end

  defp deliver(notice, acc, around) do
    case around.(notice, fn -> deliver_one(notice) end) do
      {:ok, dispatch} ->
        if Ash.Resource.get_metadata(dispatch, :already_delivered?),
          do: add(acc, :already_delivered, notice.id),
          else: add(acc, :delivered, notice.id)

      {:error, error} ->
        kind = error_kind(error)
        Logger.warning("platform notice drain could not deliver notice #{notice.id}: #{kind}")
        add(acc, :failed, {notice.id, kind})
    end
  end

  # The delivery raises on a failed read (it is the trigger's, which retries
  # the job). Here one notice that cannot be delivered must not stop the
  # drain before the others, and the operator must be told which it was, so
  # the raise is turned into that notice's error.
  defp deliver_one(notice) do
    Security.deliver_alert_dispatch(notice, actor: SystemActor.resolve(:operator))
  rescue
    exception -> {:error, exception}
  end

  defp add(acc, key, value), do: Map.update!(acc, key, &[value | &1])

  # The module, never the message: a delivery error can quote a recipient.
  defp error_kind(error) do
    case Ash.Error.to_error_class(error) do
      %{errors: [_ | _] = errors} = class ->
        inner = errors |> Enum.map(&inspect(&1.__struct__)) |> Enum.uniq() |> Enum.join(", ")
        "#{inspect(class.__struct__)} (#{inner})"

      class ->
        inspect(class.__struct__)
    end
  end

  @doc "A one-line summary of a run's result."
  @spec summary(result()) :: String.t()
  def summary(result) do
    sent =
      if result.dry_run?,
        do: "would deliver #{length(result.delivered)}",
        else: "#{length(result.delivered)} delivered"

    "#{sent}, #{length(result.already_delivered)} already delivered, " <>
      "#{length(result.failed)} failed, #{length(result.too_old)} too old, " <>
      "#{length(result.marked_failed)} marked failed"
  end

  @doc """
  The report a run prints: one line per notice (its id and when it was
  raised), the summary, and whether rolling back now loses a notice.
  """
  @spec report(result()) :: [String.t()]
  def report(result) do
    delivered = if result.dry_run?, do: "would be delivered", else: "delivered"

    lines =
      Enum.map(result.delivered, &line(result, &1, delivered)) ++
        Enum.map(result.already_delivered, &line(result, &1, "already delivered by another run")) ++
        Enum.map(result.failed, fn {id, kind} ->
          line(result, id, "could not be delivered (#{kind}); left pending")
        end) ++
        Enum.map(result.too_old, &line(result, &1, "raised over a day ago; not sent")) ++
        Enum.map(result.marked_failed, &line(result, &1, "marked failed earlier; not sent"))

    lines ++ ["Platform notices: " <> summary(result), verdict(result)]
  end

  defp line(result, id, what) do
    raised = result.raised_at |> Map.fetch!(id) |> DateTime.truncate(:second)
    "Platform notice #{id} (raised #{DateTime.to_iso8601(raised)}): #{what}"
  end

  defp verdict(%{dry_run?: true, delivered: []}),
    do: "None is waiting: rolling back now loses no platform notice."

  defp verdict(%{dry_run?: true, delivered: waiting}),
    do:
      "#{length(waiting)} waiting: run this again without the dry run, " <>
        "on a node on this release, before rolling back."

  defp verdict(%{failed: []}),
    do: "None is waiting: rolling back now loses no platform notice."

  defp verdict(%{failed: failed}),
    do:
      "#{length(failed)} still waiting: rolling back now loses them. " <>
        "Fix what stopped them and run this again first."
end
