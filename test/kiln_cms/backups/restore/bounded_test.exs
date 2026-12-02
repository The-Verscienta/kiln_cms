defmodule KilnCMS.Backups.Restore.BoundedTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Bounded` (part of #2226): work with a deadline that
  dies with its caller and never puts what it held in a log.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  require Logger

  alias KilnCMS.Backups.Restore.Bounded

  test "returns what the work returned, and leaves nothing in the mailbox" do
    assert Bounded.run(fn -> :done end, 5_000) == {:ok, :done}
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "stops work that outlives its deadline" do
    test = self()

    assert Bounded.run(
             fn ->
               send(test, {:worker, self()})
               Process.sleep(:infinity)
             end,
             100
           ) == {:error, :timeout}

    assert_received {:worker, worker}
    refute Process.alive?(worker)
    assert Process.info(self(), :messages) == {:messages, []}
  end

  test "a raise, a throw and an exit are one code, and what they held is never logged" do
    marker = "ROWMARKER-#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        assert Bounded.run(fn -> raise marker end, 5_000) == {:error, :crashed}
        assert Bounded.run(fn -> throw(marker) end, 5_000) == {:error, :crashed}
        assert Bounded.run(fn -> exit(marker) end, 5_000) == {:error, :crashed}

        assert Bounded.run(
                 fn ->
                   Process.put(:held, marker)
                   :never = Process.get(:held)
                 end,
                 5_000
               ) == {:error, :crashed}

        Logger.flush()
      end)

    refute log =~ marker
  end

  # A crash is reported by another process, later, so a captured log can miss
  # it. This waits for the report of a crash made after these.
  test "a failure makes no crash report" do
    marker = "ROWMARKER-#{System.unique_integer([:positive])}"
    control = "CONTROL-#{System.unique_integer([:positive])}"
    id = :"kiln_bounded_test_#{System.unique_integer([:positive])}"
    :ok = :logger.add_handler(id, __MODULE__, %{level: :all, config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(id) end)

    capture_log(fn ->
      for fun <- [fn -> raise marker end, fn -> :erlang.error({:badmatch, marker}) end],
          do: assert(Bounded.run(fun, 5_000) == {:error, :crashed})

      spawn(fn -> raise control end)
      assert reports(control, marker) == []
    end)
  end

  # The events up to the first that holds `last`, as text, that hold `marker`.
  defp reports(last, marker, seen \\ []) do
    assert_receive {:logged, event}, 5_000

    if event =~ last,
      do: Enum.filter(seen, &(&1 =~ marker)),
      else: reports(last, marker, [event | seen])
  end

  @doc false
  # The `:logger` handler above.
  def log(event, %{config: %{pid: pid}}),
    do: send(pid, {:logged, inspect(event, limit: :infinity, printable_limit: :infinity)})

  test "nothing the work logs is written, and the caller's own logging is left alone" do
    marker = "LOGMARK-#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        assert Bounded.run(fn -> Logger.error(marker) end, 5_000) == {:ok, :ok}
        Logger.error("caller-#{marker}")
        Logger.flush()
      end)

    refute log =~ ~r/(?<!caller-)#{marker}/
    assert log =~ "caller-#{marker}"
  end

  test "the work dies with a killed caller" do
    test = self()

    caller =
      spawn(fn ->
        Bounded.run(
          fn ->
            send(test, {:worker, self()})
            Process.sleep(:infinity)
          end,
          60_000
        )
      end)

    assert_receive {:worker, worker}
    ref = Process.monitor(worker)
    # It lives as long as its caller does. Asking also waits for the monitor:
    # without that, the kill can get there first, and the reason is `:noproc`.
    assert Process.alive?(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, 5_000
  end
end
