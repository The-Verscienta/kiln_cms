defmodule KilnCMS.Accounts.ApiKeyUse do
  @moduledoc """
  Records that an API key authenticated a request, in
  `KilnCMS.Accounts.ApiKey`'s `last_used_at` (#2523), at most once an hour per
  key.

  Called with the actor a key signed in as, wherever a key authenticates:
  `KilnCMSWeb.Plugs.ApiKeyAuth` (`/api`, `/gql`, the API docs),
  `KilnCMSWeb.Plugs.RememberApiKey` (`/mcp`), `KilnCMSWeb.BridgeSocket`
  (the connect) and `KilnCMSWeb.ApiKeyRotationController`
  (`POST /api/keys/rotate`, which signs the key in itself). Any other actor
  is a no-op.

  Two gates keep the write rare:

    1. **In memory, per node.** A public named ETS table owned by this process
       holds `{key_id, monotonic_ms}` for each key this node wrote (or tried
       to) within the interval. A hit costs one ETS read and nothing else.
    2. **In the database.** The `:touch_last_used` action's filter matches the
       row only when the key is unrevoked and `last_used_at` is nil or older
       than the interval, so a
       second node, or two requests that raced past the first gate, write
       nothing.

  The write is inline and **best-effort**: it never raises, never returns an
  error to the caller and never fails the request. A failed write (the
  database down, the row locked) re-arms this node's gate so the write
  is tried again a minute later, not on every request. The UPDATE runs under a
  1-second `lock_timeout`, so a request never waits long behind a revoke or a
  rotation holding the key's row. It records nothing else: no security event,
  no notification.

  The table is swept every 10 minutes of entries older than the interval. It
  holds at most one entry per key used on this node within the hour, and
  stops taking new ones at 10,000: a key with no entry then is not recorded on
  this node until the sweep frees room. A call inside a transaction records
  nothing (the write would join it).
  """
  use GenServer

  require Ash.Query
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Repo

  @table :kiln_cms_api_key_last_used
  @interval_seconds 3600
  @max_entries 10_000
  @sweep_ms :timer.minutes(10)
  @retry_ms :timer.minutes(1)

  # authorize?: false — bookkeeping with no actor to authorize, run only after
  # the key authenticated; the action is `forbid_if always()` to every caller
  # and its filter writes `last_used_at` of that one unrevoked key and nothing else.
  @bookkeeping [authorize?: false, bulk_options: [strategy: :atomic, return_errors?: true]]

  @doc "Seconds between two `last_used_at` writes for one key."
  @spec interval_seconds() :: pos_integer()
  def interval_seconds, do: @interval_seconds

  @doc false
  def start_link(_arg), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Note that the API key `actor` authenticated with was just used. A no-op
  unless `actor` signed in with a key (`__metadata__.api_key`). Always `:ok`.
  """
  @spec note(term()) :: :ok
  def note(actor), do: note(actor, &write/1)

  @doc false
  # `write` is the database write, `write/1` but for tests of the failure path.
  @spec note(term(), (Ash.UUID.t() -> :ok | {:error, term()})) :: :ok
  def note(%{__metadata__: %{using_api_key?: true, api_key: %ApiKey{id: key_id}}}, write)
      when is_binary(key_id) do
    now = now_ms()

    # Never inside a caller's transaction: the write would join it, its
    # `lock_timeout` would outlive it and a failure would roll the caller back.
    if not Repo.in_transaction?() and claim(key_id, now), do: touch(key_id, now, write)

    :ok
  end

  def note(_actor, _write), do: :ok

  @doc false
  # Tests: forget this node's gate for `key_id`, as if the hour had passed.
  @spec forget(Ash.UUID.t()) :: :ok
  def forget(key_id) do
    :ets.delete(@table, key_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # true when this request should write: it took the slot, atomically, so
  # concurrent requests on this node see it taken and skip. A missing entry is
  # taken with `insert_new`, a stale one by swapping its timestamp only if it
  # is still stale. A full table takes nothing and skips the write: the sweep
  # frees the slots of keys idle for the hour, and a write on every request
  # would put an UPDATE in front of each one.
  defp claim(key_id, now) do
    stale_before = now - @interval_seconds * 1000

    cond do
      :ets.info(@table, :size) >= @max_entries and not :ets.member(@table, key_id) ->
        false

      :ets.insert_new(@table, {key_id, now}) ->
        true

      true ->
        :ets.select_replace(@table, [
          {{key_id, :"$1"}, [{:<, :"$1", stale_before}], [{{{:const, key_id}, now}}]}
        ]) == 1
    end
  rescue
    # The table is gone while its owner restarts: the database filter alone
    # still keeps the write to once an hour.
    ArgumentError -> true
  end

  defp touch(key_id, at, write) do
    case write.(key_id) do
      :ok -> :ok
      {:error, reason} -> failed(key_id, at, reason)
    end
  rescue
    error -> failed(key_id, at, error.__struct__)
  catch
    :exit, _reason -> failed(key_id, at, :exit)
  end

  # Bounded: the row may be locked by a revoke or a rotation, and a request
  # must not wait on it, so the UPDATE gives up after `lock_timeout`.
  defp write(key_id) do
    result =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL lock_timeout = '1s'")

        case Accounts.touch_api_key_last_used(
               Ash.Query.filter(ApiKey, id == ^key_id),
               %{interval_seconds: @interval_seconds},
               @bookkeeping
             ) do
          %Ash.BulkResult{status: :success} -> :ok
          _error -> Repo.rollback(:error)
        end
      end)

    case result do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # Back off: re-arm this node's slot (only if it is still ours) so the next
  # write is tried `@retry_ms` from now rather than on every request, which
  # during an outage would put a failing UPDATE in front of each one. Never
  # logs the key.
  defp failed(key_id, at, kind) do
    Logger.warning("API key last-use write failed (#{kind(kind)}); retried later")

    retry_at = at - @interval_seconds * 1000 + @retry_ms

    try do
      :ets.select_replace(@table, [
        {{key_id, at}, [], [{{{:const, key_id}, retry_at}}]}
      ])
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  # The error's type only: its fields may carry the key id.
  defp kind(%{__struct__: struct}), do: inspect(struct)
  defp kind(kind) when is_atom(kind), do: inspect(kind)
  defp kind(_other), do: "error"

  defp now_ms, do: System.monotonic_time(:millisecond)

  @impl true
  def init(:ok) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    cutoff = now_ms() - @interval_seconds * 1000
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
