defmodule KilnCMS.Accounts.SignInVelocity.Cache do
  @moduledoc """
  This node's copy of the installation-wide pressure reading
  (`KilnCMS.Accounts.SignInVelocity.instance_pressure/0`): whether it is on,
  and until when that answer is fresh.

  One `:atomics` array, created at boot by `setup/0` before any child starts
  (`KilnCMS.Application`) and found through `:persistent_term`, as
  `KilnCMS.Challenge.OutageProbe`'s slots are. It is never created lazily: two
  first requests could each make one.

  `claim/1` is the single flight. When the answer has gone stale it moves the
  expiry forward with a compare-and-swap, so of any number of callers arriving
  together exactly one gets `:refresh` and reads the database; every other gets
  `:cached` and uses the stale answer. Nobody waits for the read.
  """

  @key {__MODULE__, :slots}

  @expires_at 1
  @on 2

  # Before any time this node can read: the first claim always refreshes.
  @never -Bitwise.bsl(1, 63)

  @doc "Creates the slots. Called once, from `KilnCMS.Application.start/2`."
  @spec setup() :: :ok
  def setup do
    ref = :atomics.new(2, signed: true)
    :atomics.put(ref, @expires_at, @never)
    :atomics.put(ref, @on, 0)
    :persistent_term.put(@key, ref)
  end

  @doc """
  `:cached` while the answer is fresh, or while another caller is refreshing
  it; `:refresh` for exactly one caller once it is stale (that caller then
  `store/1`s what it read, which stays fresh for `ttl` ms); `:uncached` when
  the slots were never created.
  """
  @spec claim(non_neg_integer()) :: :cached | :refresh | :uncached
  def claim(ttl) when is_integer(ttl) and ttl >= 0 do
    case slots() do
      nil ->
        :uncached

      ref ->
        expires_at = :atomics.get(ref, @expires_at)
        now = now()

        cond do
          now < expires_at -> :cached
          :atomics.compare_exchange(ref, @expires_at, expires_at, now + ttl) == :ok -> :refresh
          true -> :cached
        end
    end
  end

  @doc "The cached answer. False when the slots were never created."
  @spec on?() :: boolean()
  def on? do
    case slots() do
      nil -> false
      ref -> :atomics.get(ref, @on) == 1
    end
  end

  @doc "Stores `on?` and returns what was stored before."
  @spec store(boolean()) :: boolean()
  def store(on?) when is_boolean(on?) do
    case slots() do
      nil -> false
      ref -> :atomics.exchange(ref, @on, if(on?, do: 1, else: 0)) == 1
    end
  end

  @doc """
  Stores `true`, fresh for `ttl` ms from now, and returns what was stored
  before: a crossing this node saw itself needs no read to be believed.
  """
  @spec arm(non_neg_integer()) :: boolean()
  def arm(ttl) when is_integer(ttl) and ttl >= 0 do
    case slots() do
      nil ->
        false

      ref ->
        previous = store(true)
        :atomics.put(ref, @expires_at, now() + ttl)
        previous
    end
  end

  @doc false
  # Test seam: forget the answer, as at boot.
  @spec reset() :: :ok
  def reset do
    case slots() do
      nil ->
        setup()

      ref ->
        :atomics.put(ref, @expires_at, @never)
        :atomics.put(ref, @on, 0)
    end
  end

  defp slots, do: :persistent_term.get(@key, nil)

  defp now, do: System.monotonic_time(:millisecond)
end
