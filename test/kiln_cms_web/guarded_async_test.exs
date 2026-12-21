defmodule KilnCMSWeb.GuardedAsyncTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias KilnCMSWeb.GuardedAsync

  test "answers with the result" do
    assert GuardedAsync.run("work", fn -> {:error, :no} end) == {:done, {:error, :no}}
  end

  test "stops a raise, a throw and an exit, and logs their kind alone" do
    for {fun, kind} <- [
          {fn -> raise ArgumentError, "sentinel" end, "ArgumentError"},
          {fn -> throw("sentinel") end, "throw"},
          {fn -> exit("sentinel") end, "exit"}
        ] do
      log =
        capture_log(fn -> assert GuardedAsync.run("custom_fields: a change", fun) == :stopped end)

      assert log =~ "custom_fields: a change stopped before it finished: #{kind}"
      refute log =~ "sentinel"
    end
  end
end
