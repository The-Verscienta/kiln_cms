defmodule KilnCMSWeb.GovernanceLive.Times do
  @moduledoc """
  How the governance trail writes a moment and a duration, the same in each of
  its panels.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @doc "A moment, to the minute, in UTC."
  @spec when_str(DateTime.t() | nil) :: String.t()
  def when_str(%DateTime{} = dt), do: Calendar.strftime(dt, "%Y-%m-%d %H:%M")
  # A give-up time the ledger cannot tell (#1928, `WebhookDelivery.given_up_at/1`).
  def when_str(nil), do: "—"

  @doc "A duration in milliseconds, in the two largest units that fit."
  @spec elapsed(integer()) :: String.t()
  def elapsed(ms) when ms < 1_000, do: gettext("%{count} ms", count: max(ms, 0))

  def elapsed(ms) when ms < 60_000,
    do: gettext("%{count} s", count: Float.round(ms / 1_000, 1))

  def elapsed(ms) when ms < 3_600_000,
    do: gettext("%{min} min %{sec} s", min: div(ms, 60_000), sec: rem(div(ms, 1_000), 60))

  def elapsed(ms),
    do: gettext("%{hours} h %{min} min", hours: div(ms, 3_600_000), min: rem(div(ms, 60_000), 60))
end
