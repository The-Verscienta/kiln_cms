defmodule KilnCMS.Challenge.OutageProbe do
  @moduledoc """
  The node's two clocks for the outage probe (#2499,
  `KilnCMS.Challenge.probe_outage/1`): when this node last sent a probe, and
  when the provider last gave a real answer to a sign-in or registration (a
  pass or a refusal, never "unavailable"; a public form's answers do not
  count).

  One `:atomics` array, created at boot by `setup/0` before any child starts
  (`KilnCMS.Application`) and found through `:persistent_term`. It is never
  created lazily: two requests racing to create it could each get a slot of
  their own and both probe. Without it nothing is probed.

  `claim/1` is the rate limit and the single flight in one step. It reads the
  last probe's time and moves it to now with a compare-and-swap, so of any
  number of requests arriving together exactly one wins, and none wins again
  until `interval` has passed. The caller keeps `interval` above the probe's
  own deadline, so a slow probe can never overlap the next one.
  """

  @key {__MODULE__, :slots}

  @last_probe 1
  @last_answer 2

  # Before any time this node can read: the first claim always wins.
  @never -Bitwise.bsl(1, 63)

  @doc "Creates the slots. Called once, from `KilnCMS.Application.start/2`."
  @spec setup() :: :ok
  def setup do
    ref = :atomics.new(2, signed: true)
    :atomics.put(ref, @last_probe, @never)
    :atomics.put(ref, @last_answer, @never)
    :persistent_term.put(@key, ref)
  end

  @doc """
  Whether this caller may probe now: true for exactly one caller once
  `interval` ms have passed since the last probe, false for every other.
  False when the slots were never created.
  """
  @spec claim(pos_integer()) :: boolean()
  def claim(interval) when is_integer(interval) and interval > 0 do
    case slots() do
      nil ->
        false

      ref ->
        last = :atomics.get(ref, @last_probe)
        now = now()
        now - last >= interval and :atomics.compare_exchange(ref, @last_probe, last, now) == :ok
    end
  end

  @doc "Records that the provider gave a real answer (a pass or a refusal) just now."
  @spec note_answer() :: :ok
  def note_answer do
    case slots() do
      nil -> :ok
      ref -> :atomics.put(ref, @last_answer, now())
    end
  end

  @doc "Whether the provider gave a real answer within the last `interval` ms."
  @spec answered_within?(pos_integer()) :: boolean()
  def answered_within?(interval) do
    case slots() do
      nil -> false
      ref -> now() - :atomics.get(ref, @last_answer) < interval
    end
  end

  @doc false
  # Test seam: forget both times, as at boot.
  @spec reset() :: :ok
  def reset do
    case slots() do
      nil -> setup()
      ref -> Enum.each([@last_probe, @last_answer], &:atomics.put(ref, &1, @never))
    end
  end

  @doc false
  # Test seam: make both times `ms` older, as if that long had passed, so a
  # test of the interval needs no sleep.
  @spec rewind(pos_integer()) :: :ok
  def rewind(ms) do
    ref = slots()

    Enum.each([@last_probe, @last_answer], fn slot ->
      value = :atomics.get(ref, slot)
      if value != @never, do: :atomics.put(ref, slot, max(value - ms, @never))
    end)
  end

  defp slots, do: :persistent_term.get(@key, nil)

  defp now, do: System.monotonic_time(:millisecond)
end
