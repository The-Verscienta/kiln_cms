defmodule KilnCMS.Accounts.IdleTimeoutWarningCapTest do
  @moduledoc """
  The "Session activity could not be read" warning is capped per node (#3519):
  logged once when a database outage starts, silent on every later unreadable
  read, and logged afresh once a read has succeeded and a new outage begins.

  `async: false` on purpose: the latch is node-global (an `:atomics` array in
  `:persistent_term`), so a sibling test reading a session successfully would
  clear it mid-assertion. The sync phase runs these alone, and each test resets
  the latch around itself.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts.IdleTimeout

  @warning "Session activity could not be read"

  setup do
    IdleTimeout.reset_unreadable_latch()
    on_exit(&IdleTimeout.reset_unreadable_latch/0)
    :ok
  end

  defp uniq, do: System.unique_integer([:positive])

  # A jti that is not a string fails the action's argument before any query is
  # built, so `read/3` answers `:error` the way it does for a database outage —
  # deterministically, in this process, and recoverably (the next read is fine).
  defp bad_jti, do: {:not_a_jti, uniq()}

  defp unreadable_read, do: IdleTimeout.read(bad_jti(), IdleTimeout.off(), warn?: true)

  # A read that reaches the database (there is no such row) and clears the latch.
  defp reachable_read, do: IdleTimeout.read("idle-cap-missing-#{uniq()}", IdleTimeout.off())

  defp occurrences(log, substring),
    do: log |> String.split(substring) |> length() |> Kernel.-(1)

  test "the first unreadable read warns; the rest stay silent" do
    log =
      capture_log(fn ->
        for _ <- 1..3, do: assert(unreadable_read() == :error)
      end)

    assert occurrences(log, @warning) == 1
  end

  test "a successful read re-arms the warning for the next outage" do
    first = capture_log(fn -> assert unreadable_read() == :error end)
    assert occurrences(first, @warning) == 1

    # Reaching the database clears the latch...
    assert {:ok, nil} = reachable_read()

    # ...so a new outage warns afresh.
    second = capture_log(fn -> assert unreadable_read() == :error end)
    assert occurrences(second, @warning) == 1
  end

  test "warn?: false never warns, even on the first unreadable read" do
    log =
      capture_log(fn ->
        assert IdleTimeout.read(bad_jti(), IdleTimeout.off(), warn?: false) == :error
      end)

    assert occurrences(log, @warning) == 0
  end
end
