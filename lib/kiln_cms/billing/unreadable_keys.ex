defmodule KilnCMS.Billing.UnreadableKeys do
  @moduledoc """
  The warning that billing is set up but its secrets can't be read (#3992,
  #4035).

  Two callers find that out: the reconcile sweep, which then skips its run
  (`:reconcile`), and the provider's webhook endpoint, which then answers 404
  (`:webhook`). Each logs one line that names the secret and the reason
  (`KilnCMS.Keys.describe_error/1`), never the key. Nothing is logged when
  billing was never set up, is set up only in part, or was disconnected
  (`KilnCMS.Billing.unreadable_secrets/0` is empty).

  A source warns when the reason changes, then once a day while it stays the
  same, and again after `rearm/1`, which it calls once the secrets can be read
  (so the webhook endpoint re-arms at the first delivery after a recovery).
  Each source has its own latch, node-local: the webhook route is public, so
  with a shared one anybody's request could use up the sweep's warning. The
  limit is also what keeps such requests from filling the log.
  """
  require Logger

  alias KilnCMS.Billing

  @type source :: :reconcile | :webhook

  @rewarn_ms :timer.hours(24)

  @doc """
  Log why `source` is not working, when a secret is set up but can't be read
  and the warning is due.

  `now` is monotonic milliseconds, given by tests.
  """
  @spec warn(source(), integer()) :: :ok
  def warn(source, now \\ System.monotonic_time(:millisecond))
      when source in [:reconcile, :webhook] do
    case Billing.unreadable_secrets() do
      # Never set up, set up in part, or disconnected.
      [] ->
        rearm(source)

      unreadable ->
        if due?(source, unreadable, now), do: claim(source, unreadable, now)
        :ok
    end
  end

  # One request at a time, so a burst of deliveries logs one line and not one
  # each. A request that finds the lock taken gives up: the holder is logging.
  defp claim(source, unreadable, now) do
    :global.trans(
      {latch(source), self()},
      fn ->
        if due?(source, unreadable, now) do
          # The reasons and the time, never a key.
          :persistent_term.put(latch(source), {unreadable, now})

          Logger.warning(
            consequence(source) <>
              " until this is fixed: billing is set up, but " <>
              Enum.map_join(unreadable, "; ", &describe/1)
          )
        end
      end,
      [node()],
      0
    )
  end

  @doc "The next unreadable secret `source` meets is reported again, whatever its reason."
  @spec rearm(source()) :: :ok
  def rearm(source) when source in [:reconcile, :webhook] do
    # Looked up first: the webhook endpoint calls this on every delivery, and
    # an erase takes a node-wide lock even when there is nothing to erase.
    if :persistent_term.get(latch(source), nil), do: :persistent_term.erase(latch(source))
    :ok
  end

  defp due?(source, unreadable, now) do
    case :persistent_term.get(latch(source), nil) do
      {^unreadable, warned_at} -> now - warned_at >= @rewarn_ms
      _none_or_another_reason -> true
    end
  end

  defp latch(source), do: {__MODULE__, source}

  defp consequence(:reconcile), do: "billing reconcile: skipped, no membership is checked"

  defp consequence(:webhook),
    do: "billing webhook: refused with 404, provider events are not received"

  defp describe({secret, reason}),
    do: "the #{label(secret)} can't be read (#{KilnCMS.Keys.describe_error(reason)})"

  defp label(:secret_key), do: "API key"
  defp label(:webhook_secret), do: "webhook signing secret"
end
