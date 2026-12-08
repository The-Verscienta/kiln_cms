defmodule KilnCMS.Jobs.LoggerTest do
  @moduledoc """
  `KilnCMS.Jobs.Logger` (#3668): job lifecycle lines name the worker and the
  job, never its arguments, and a failure is still logged with its error.

  These run against the handler `KilnCMS.Application` attaches, so they also
  prove it is the one in place. `async: false`: another module
  (`KilnCMS.Backups.OperationHoldKeepTest`) detaches and re-attaches that
  VM-wide handler while it runs.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Jobs.Logger, as: JobLogger
  alias KilnCMS.Mail.DeliveryWorker

  @address "ada.recipient@example.com"

  defmodule RaisingWorker do
    @moduledoc false
    use Oban.Worker, queue: :default, max_attempts: 3

    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"to" => to}}), do: raise("could not reach #{to}")
  end

  defmodule ErrorWorker do
    @moduledoc false
    use Oban.Worker, queue: :default, max_attempts: 3

    @impl Oban.Worker
    def perform(%Oban.Job{args: %{"to" => to}}), do: {:error, {:bounced, to}}
  end

  # The test config logs at `:warning`; the lifecycle lines are `:info`.
  defp capture_info(fun) do
    previous = Logger.level()
    Logger.configure(level: :info)

    try do
      capture_log([level: :info], fun)
    after
      Logger.configure(level: previous)
    end
  end

  defp lines(log), do: log |> String.split("\n") |> Enum.filter(&(&1 =~ ~s("source":"oban")))

  describe "a mail job" do
    test "is logged by worker and id, without its recipient's address" do
      job =
        %{"withheld" => "erased", "to" => ["Ada", @address], "subject" => "Your sign-in link"}
        |> DeliveryWorker.new()
        |> Oban.insert!()

      log =
        capture_info(fn ->
          assert %{success: 1} = Oban.drain_queue(queue: :mail)
        end)

      assert [start, stop] = lines(log)
      assert start =~ ~s("event":"job:start")
      assert stop =~ ~s("event":"job:stop")
      assert stop =~ ~s("state":"success")

      for line <- [start, stop] do
        assert line =~ ~s("worker":"KilnCMS.Mail.DeliveryWorker")
        assert line =~ ~s("id":#{job.id})
        assert line =~ ~s("queue":"mail")
        assert line =~ ~s("attempt":1)
        assert line =~ ~s("max_attempts":8)
      end

      refute log =~ @address
      refute log =~ "sign-in link"
      refute log =~ ~s("args")
      refute log =~ ~s("meta")
      refute log =~ ~s("tags")
    end
  end

  describe "a failing job" do
    test "a raise is logged at warning with its worker, id and error, not the address" do
      job = RaisingWorker.new(%{"to" => @address}) |> Oban.insert!()

      log =
        capture_log([level: :warning], fn ->
          assert %{failure: 1} = Oban.drain_queue(queue: :default)
        end)

      assert [line] = lines(log)
      assert log =~ "[warning]"
      assert line =~ ~s("event":"job:exception")
      assert line =~ ~s("worker":"KilnCMS.Jobs.LoggerTest.RaisingWorker")
      assert line =~ ~s("id":#{job.id})
      assert line =~ ~s("state":"failure")
      assert line =~ ~s("error_kind":"error")
      assert line =~ ~s|"error":"** (RuntimeError) could not reach <redacted>"|
      refute log =~ @address
    end

    test "an error return is logged with its reason, the address redacted" do
      job = ErrorWorker.new(%{"to" => @address}) |> Oban.insert!()

      log =
        capture_log([level: :warning], fn ->
          assert %{failure: 1} = Oban.drain_queue(queue: :default)
        end)

      assert [line] = lines(log)
      assert line =~ ~s("id":#{job.id})
      assert line =~ "(Oban.PerformError)"
      assert line =~ "failed with {:error, {:bounced,"
      assert line =~ "<redacted>"
      refute log =~ @address
    end
  end

  describe "error_banner/2" do
    test "drops the arguments a FunctionClauseError was blamed with" do
      {error, _stack} =
        try do
          Enum.each([%{"to" => @address}], &String.upcase/1)
        rescue
          error -> Exception.blame(:error, error, __STACKTRACE__)
        end

      assert %FunctionClauseError{args: [_ | _]} = error
      banner = JobLogger.error_banner(:error, error)
      assert banner =~ "** (FunctionClauseError) no function clause matching in String.upcase/2"
      refute banner =~ "example.com"
    end

    test "withholds the term a MatchError quotes, and a thrown value" do
      error = %MatchError{term: %{"token" => "s3cret"}}
      assert JobLogger.error_banner(:error, error) == "** (MatchError) message withheld"
      assert JobLogger.error_banner(:throw, %{"token" => "s3cret"}) == "** (throw) value withheld"
    end

    test "drops the map a KeyError was raised on, keeping the key" do
      error = %KeyError{key: "to", term: %{"token" => "s3cret"}}
      banner = JobLogger.error_banner(:error, error)
      assert banner =~ ~s(key "to" not found)
      refute banner =~ "s3cret"
    end

    test "cuts a long message" do
      banner =
        JobLogger.error_banner(:error, %RuntimeError{message: String.duplicate("x", 5_000)})

      assert String.length(banner) < 1_100
    end
  end
end
