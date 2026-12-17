defmodule KilnCMS.Accounts.SignInVelocity.Cache do
  @moduledoc """
  This node's copy of the installation-wide pressure reading
  (`KilnCMS.Accounts.SignInVelocity.instance_pressure/0`): whether it is on,
  and until when that answer is fresh.

  One `:atomics` slot, created at boot by `setup/0` before any child starts
  (`KilnCMS.Application`) and found through `:persistent_term`, as
  `KilnCMS.Challenge.OutageProbe`'s slots are. It is never created lazily: two
  first requests could each make one.

  The slot holds both facts in one integer, the expiry times two plus the
  answer, so every change to it is one compare-and-swap and no two can
  interleave.

  `claim/1` is the single flight. When the answer has gone stale it moves the
  expiry forward with a compare-and-swap, so of any number of callers arriving
  together exactly one gets `{:refresh, claim}` and reads the database; every
  other gets `:cached` and uses the stale answer. Nobody waits for the read.
  `store/2` then writes what was read only if the slot is still exactly as
  that claim left it: an `arm/1` in between, which is fresher, is kept.
  """

  import Bitwise

  @key {__MODULE__, :slots}

  @slot 1

  # Before any time this node can read: the first claim always refreshes.
  # Small enough that twice it still fits the signed 64-bit slot.
  @never -bsl(1, 61)

  @opaque claim :: integer()

  @doc "Creates the slot. Called once, from `KilnCMS.Application.start/2`."
  @spec setup() :: :ok
  def setup do
    ref = :atomics.new(1, signed: true)
    :atomics.put(ref, @slot, pack(@never, false))
    :persistent_term.put(@key, ref)
  end

  @doc """
  `:cached` while the answer is fresh, or while another caller is refreshing
  it; `{:refresh, claim}` for exactly one caller once it is stale (that caller
  then `store/2`s what it read with the claim, which stays fresh for `ttl`
  ms); `:uncached` when the slot was never created.
  """
  @spec claim(non_neg_integer()) :: :cached | {:refresh, claim()} | :uncached
  def claim(ttl) when is_integer(ttl) and ttl >= 0 do
    case slots() do
      nil ->
        :uncached

      ref ->
        current = :atomics.get(ref, @slot)
        {expires_at, on?} = unpack(current)
        now = now()
        claimed = pack(now + ttl, on?)

        cond do
          now < expires_at -> :cached
          :atomics.compare_exchange(ref, @slot, current, claimed) == :ok -> {:refresh, claimed}
          true -> :cached
        end
    end
  end

  @doc "The cached answer. False when the slot was never created."
  @spec on?() :: boolean()
  def on? do
    case slots() do
      nil -> false
      ref -> ref |> :atomics.get(@slot) |> unpack() |> elem(1)
    end
  end

  @doc """
  Stores `on?` under `claim` and returns `{:stored, previous}`, the answer
  before; or `:superseded`, storing nothing, when the slot moved since the
  claim (an `arm/1` came in while the database was read).
  """
  @spec store(boolean(), claim()) :: {:stored, boolean()} | :superseded
  def store(on?, claimed) when is_boolean(on?) and is_integer(claimed) do
    case slots() do
      nil ->
        :superseded

      ref ->
        {expires_at, previous} = unpack(claimed)

        if :atomics.compare_exchange(ref, @slot, claimed, pack(expires_at, on?)) == :ok,
          do: {:stored, previous},
          else: :superseded
    end
  end

  @doc """
  Stores `true`, fresh for `ttl` ms from now, and returns what was stored
  before: a crossing this node saw itself needs no read to be believed.
  """
  @spec arm(non_neg_integer()) :: boolean()
  def arm(ttl) when is_integer(ttl) and ttl >= 0 do
    case slots() do
      nil -> false
      ref -> swap_armed(ref, ttl)
    end
  end

  defp swap_armed(ref, ttl) do
    current = :atomics.get(ref, @slot)
    {_expires_at, previous} = unpack(current)

    if :atomics.compare_exchange(ref, @slot, current, pack(now() + ttl, true)) == :ok,
      do: previous,
      else: swap_armed(ref, ttl)
  end

  @doc false
  # Test seam: forget the answer, as at boot.
  @spec reset() :: :ok
  def reset do
    case slots() do
      nil -> setup()
      ref -> :atomics.put(ref, @slot, pack(@never, false))
    end
  end

  defp pack(expires_at, on?), do: expires_at * 2 + if(on?, do: 1, else: 0)

  defp unpack(value), do: {Integer.floor_div(value, 2), Integer.mod(value, 2) == 1}

  defp slots, do: :persistent_term.get(@key, nil)

  defp now, do: System.monotonic_time(:millisecond)
end
