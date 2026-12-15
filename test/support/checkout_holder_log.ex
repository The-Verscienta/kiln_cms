defmodule KilnCMS.Test.CheckoutHolderLog do
  @moduledoc """
  Names the process holding a sandbox connection when another checkout on it
  is dropped from the queue (#2535).

  A dropped checkout is easy to see and hard to explain. The failing read
  (often a Cachex courier, routed onto a test's connection through
  `$callers`) is the *victim*: its stacktrace only names the read that lost.
  The cause is whichever process held that connection for longer than
  `queue_target * 2`, and nothing in the default output names it. #2535 lost
  a 503 to exactly that: the holder was never found, and the flake did not
  come back in 2,001 loaded runs.

  `attach/2` (called from `test/test_helper.exs`) hangs a handler on
  `[:db_connection, :connection_error]`, which DBConnection emits from the
  waiting process when its checkout fails. On a `:queue_timeout` it:

    1. finds the ownership proxy the waiter was queued on, the way
       `DBConnection.Ownership.Manager` routes a checkout: the first of the
       waiter's callers (`opts[:caller]`, itself, its `$callers`) with a
       checkout, else the shared-mode owner;
    2. reads the proxy's current `client`, `{holder, ref, checkout_stack}`;
    3. writes the holder's pid, current stacktrace, the stack it checked the
       connection out at, and its `$callers`/`$ancestors`/`$initial_call`,
       with the waiter's own.

  `proxy.owner` is the `start_owner!/2` agent, never the test pid, so the
  match is on the callers and the client, not on the owner. A drop from the
  real pool (no proxy for any caller) is reported with its raw message only.

  It writes to `:standard_error`, not `Logger`: the tests that would show it
  (`SiteSsoControllerTest` among them) run their requests inside
  `capture_log/1`, which would swallow a log line along with the failure it
  explains.

  It costs nothing until a checkout fails: the handler does no work on any
  other event, and no work at all on an error that is not a queue timeout.
  If it ever recurs, the holder is in the CI log; reopen the issue with it.
  """

  @event [:db_connection, :connection_error]
  @handler_id "kiln-test-checkout-holder-log"
  @call_timeout 1_000

  @doc """
  Attaches the handler for `repo`. `:device` (default `:standard_error`) is
  where reports go; `:id` names the handler (default `#{inspect(@handler_id)}`).
  """
  @spec attach(module, keyword) :: :ok | {:error, :already_exists}
  def attach(repo, opts \\ []) do
    :telemetry.attach(
      Keyword.get(opts, :id, @handler_id),
      @event,
      &__MODULE__.handle_event/4,
      %{repo: repo, device: Keyword.get(opts, :device, :standard_error)}
    )
  end

  @doc false
  def handle_event(
        @event,
        _measurements,
        %{error: %DBConnection.ConnectionError{reason: :queue_timeout} = error} = metadata,
        %{repo: repo, device: device}
      ) do
    IO.puts(device, report(error, Map.get(metadata, :opts) || [], repo))
  rescue
    exception ->
      IO.puts(device, "[checkout holder] report failed: " <> Exception.message(exception))
  catch
    kind, reason ->
      IO.puts(device, "[checkout holder] report failed: " <> inspect({kind, reason}))
  end

  def handle_event(_event, _measurements, _metadata, _config), do: :ok

  @doc """
  The report for a queue timeout `error`, read from the waiting process
  (`self()`). Public so a test can call it without timing anything out.
  """
  @spec report(Exception.t(), keyword, module) :: String.t()
  def report(error, opts, repo) do
    waiter = self()
    callers = callers(opts)

    connection =
      case proxy_for(repo, callers) do
        {:ok, caller, proxy} -> holder_section(caller, proxy)
        {:error, why} -> ["  connection: ", why, "\n"]
      end

    IO.iodata_to_binary([
      "[checkout holder] #{inspect(waiter)} was dropped from the queue: ",
      Exception.message(error),
      "\n",
      process_section("waiter", waiter),
      connection
    ])
  end

  defp callers(opts) do
    caller = Keyword.get(opts, :caller)
    callers = [self() | Process.get(:"$callers", [])]
    if is_pid(caller), do: [caller | callers], else: callers
  end

  defp proxy_for(repo, callers) do
    with {:ok, manager} <- manager(repo),
         %{checkouts: checkouts, mode: mode} <- :sys.get_state(manager, @call_timeout) do
      case Enum.find(callers, &Map.has_key?(checkouts, &1)) do
        nil -> shared_proxy(checkouts, mode)
        caller -> {:ok, caller, checkouts |> Map.fetch!(caller) |> elem(2)}
      end
    else
      _ -> {:error, "the pool is not an ownership pool (a real-pool drop, not a sandbox one)"}
    end
  end

  defp shared_proxy(checkouts, {:shared, owner}) do
    case Map.fetch(checkouts, owner) do
      {:ok, {_status, _ref, proxy}} -> {:ok, owner, proxy}
      :error -> {:error, "shared owner #{inspect(owner)} has no checkout"}
    end
  end

  defp shared_proxy(_checkouts, _mode),
    do: {:error, "no ownership proxy for any of these callers (a real-pool drop?)"}

  defp manager(repo) do
    case Ecto.Adapter.lookup_meta(repo) do
      %{pid: pid} when is_pid(pid) -> {:ok, pid}
      _ -> :error
    end
  end

  defp holder_section(caller, proxy) do
    head = "  connection: proxy #{inspect(proxy)}, checked out for #{inspect(caller)}\n"

    case :sys.get_state(proxy, @call_timeout) do
      %{client: {holder, _ref, checkout_stack}} = state ->
        [
          head,
          "  queued behind the holder: #{queue_length(state)}\n",
          process_section("holder", holder),
          "  holder checked the connection out at:\n",
          format_stack(checkout_stack)
        ]

      %{client: nil} ->
        [head, "  holder: none now (the connection was checked in before this report)\n"]
    end
  end

  defp queue_length(%{queue: queue}), do: :queue.len(queue)
  defp queue_length(_state), do: "?"

  defp process_section(label, pid) do
    case Process.info(pid, [:current_stacktrace, :dictionary]) do
      [current_stacktrace: stack, dictionary: dictionary] ->
        [
          "  #{label}: #{inspect(pid)}",
          for key <- [:"$callers", :"$ancestors", :"$initial_call"],
              List.keymember?(dictionary, key, 0) do
            " #{key}=#{inspect(Keyword.fetch!(dictionary, key))}"
          end,
          "\n  #{label} current stacktrace:\n",
          format_stack(stack)
        ]

      nil ->
        ["  #{label}: #{inspect(pid)} (no longer alive)\n"]
    end
  end

  defp format_stack([]), do: "      (empty)\n"
  defp format_stack(stack), do: Exception.format_stacktrace(stack)
end
