defmodule KilnCMS.Accounts.RecoveryRequestAsyncTest do
  @moduledoc """
  The headless recovery request's hand-off (#2511), with the task supervisor it
  really uses. The rest of the suite runs it inline (`config/test.exs`); here
  it is turned back on, so the reset and magic-link requests run in a task
  under `KilnCMS.Accounts.RecoveryRequest.TaskSupervisor`, which reaches this
  test's sandbox connection through shared mode.

  `async: false`: it turns the hand-off on with `Application.put_env/3`, and it
  fills a node-wide supervisor.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.EnumerationAssertions, only: [count_calls: 2]
  import KilnCMS.Test.Eventually
  import Swoosh.TestAssertions

  alias AshAuthentication.Strategy
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RecoveryRequest
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.Recorder

  setup do
    config = Application.get_env(:kiln_cms, RecoveryRequest, [])
    Application.put_env(:kiln_cms, RecoveryRequest, Keyword.put(config, :async, true))
    on_exit(fn -> Application.put_env(:kiln_cms, RecoveryRequest, config) end)

    # The mail budgets are hourly; a boundary mid-test would refill one.
    KilnCMS.ChallengeFixtures.pin_windows!([:mail])
  end

  defp email, do: "recovery-async-#{System.unique_integer([:positive])}@example.com"

  defp user! do
    address = email()

    Ash.Seed.seed!(User, %{
      email: address,
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })

    address
  end

  defp ctx do
    %{
      Recorder.tenant_key() => Accounts.default_org_id(),
      Recorder.context_key() => %{ip: "203.0.113.10", user_agent: nil}
    }
  end

  # Every hand-off has finished, so nothing touches the sandbox after the test.
  defp settle do
    eventually(fn -> Task.Supervisor.children(RecoveryRequest.task_supervisor()) == [] end)
  end

  for kind <- [:password_reset, :magic_link] do
    test "#{kind}: a known account is mailed through the real hand-off" do
      address = user!()

      assert :ok = RecoveryRequest.request(unquote(kind), address, ctx())
      settle()
      drain_oban()

      assert_email_sent(fn mail -> mail.to == [{"", address}] end)
    end

    test "#{kind}: the request process does the same work for a known and an unknown address" do
      known = user!()
      unknown = email()

      traced = [
        {Task.Supervisor, :start_child, 2},
        {Strategy, :action, 4},
        {Accounts, :get_user_by_email, 2}
      ]

      {:ok, known_calls} =
        count_calls(fn -> RecoveryRequest.request(unquote(kind), known, ctx()) end, traced)

      settle()

      {:ok, unknown_calls} =
        count_calls(fn -> RecoveryRequest.request(unquote(kind), unknown, ctx()) end, traced)

      settle()

      assert known_calls == unknown_calls
      # The hand-off, and nothing that looks at the address, ran here.
      assert known_calls[{Task.Supervisor, :start_child, 2}] == 1
      assert known_calls[{Strategy, :action, 4}] == 0

      # The task did the work for the known address, off the request process.
      drain_oban()
      assert_email_sent(fn mail -> mail.to == [{"", known}] end)
      refute_email_sent()
    end
  end

  test "a full supervisor drops the request, answers :ok, counts it and logs once" do
    address = user!()
    supervisor = RecoveryRequest.task_supervisor()
    parent = self()
    handler = "recovery-shed-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :accounts, :recovery_request_shed],
      fn _event, measurements, metadata, _config ->
        send(parent, {:shed, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # Fill every slot with a task that waits to be told to finish.
    blockers =
      Stream.repeatedly(fn ->
        Task.Supervisor.start_child(supervisor, fn ->
          receive do
            :finish -> :ok
          end
        end)
      end)
      |> Enum.take_while(&match?({:ok, _}, &1))
      |> Enum.map(fn {:ok, pid} -> pid end)

    on_exit(fn -> Enum.each(blockers, &send(&1, :finish)) end)
    assert length(blockers) == 20

    log =
      capture_log(fn ->
        assert :ok = RecoveryRequest.request(:password_reset, address, ctx())
        assert :ok = RecoveryRequest.request(:magic_link, address, ctx())
      end)

    assert_received {:shed, %{count: 1}, %{kind: :password_reset}}
    assert_received {:shed, %{count: 1}, %{kind: :magic_link}}
    # Two drops, at most one line: the log is throttled to once a minute.
    assert length(String.split(log, "Dropped a headless recovery request")) <= 2

    Enum.each(blockers, &send(&1, :finish))
    settle()
    drain_oban()
    refute_email_sent()
  end

  test "input that names no address is refused before any hand-off" do
    for bad <- [nil, "", "   ", 42, %{"a" => "b"}] do
      assert {:error, :invalid} = RecoveryRequest.request(:password_reset, bad, ctx())
    end

    assert Task.Supervisor.children(RecoveryRequest.task_supervisor()) == []
  end
end
