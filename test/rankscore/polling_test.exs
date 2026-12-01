defmodule Rankscore.PollingTest do
  @moduledoc "What starts, and what doesn't, with and without settings."
  # async: false - the settings come from the system environment.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Rankscore.Poller
  alias Rankscore.SyncWorker

  @names ~w(RANKSCORE_API_KEY RANKSCORE_SITE RANKSCORE_ACTOR_ID RANKSCORE_POLL_MINUTES)

  setup do
    before = Map.new(@names, &{&1, System.get_env(&1)})
    Enum.each(@names, &System.delete_env/1)
    on_exit(fn -> System.put_env(before) end)
  end

  test "without a key nothing polls, and a job left in the queue is cancelled" do
    assert Poller.init([]) == :ignore
    assert {:cancel, _reason} = SyncWorker.perform(%Oban.Job{})
  end

  test "a half-finished setup doesn't poll, and says why" do
    System.put_env("RANKSCORE_API_KEY", "rs_test_key")
    log = capture_log(fn -> assert Poller.init([]) == :ignore end)

    assert log =~ "RANKSCORE_SITE is not set"
    refute log =~ "rs_test_key"
    assert {:cancel, "RANKSCORE_SITE is not set"} = SyncWorker.perform(%Oban.Job{})
  end

  test "with settings it polls at the chosen interval" do
    System.put_env(%{
      "RANKSCORE_API_KEY" => "rs_test_key",
      "RANKSCORE_SITE" => "default",
      "RANKSCORE_ACTOR_ID" => Ecto.UUID.generate(),
      "RANKSCORE_POLL_MINUTES" => "5"
    })

    assert Poller.init([]) == {:ok, :timer.minutes(5)}
  end
end
