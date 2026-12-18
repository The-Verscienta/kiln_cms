defmodule KilnCMS.Test.CheckoutHolderLogTest do
  @moduledoc """
  The holder diagnostic `test/test_helper.exs` attaches (#2535). It only ever
  fires on a failure nobody can reproduce on demand, so the one thing that
  must not be assumed is that it names the holder when it does fire.

  Not async: `capture_io(:stderr, …)` swaps the VM-wide standard error, and
  the drop is real (one process holds the test's connection past the
  proxy's queue timeout, about 1 s at most).
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Repo

  test "a dropped checkout writes the holder's pid, stack and $callers, with the waiter's" do
    test_pid = self()
    holder = start_holder()

    {{waiter_pid, result}, stderr} =
      with_io(:stderr, fn ->
        waiter = Task.async(fn -> Repo.query("SELECT 1") end)
        {waiter.pid, Task.await(waiter, 10_000)}
      end)

    release_holder(holder)

    assert {:error, %DBConnection.ConnectionError{reason: :queue_timeout}} = result

    assert stderr =~ "[checkout holder] #{inspect(waiter_pid)} was dropped from the queue"
    assert stderr =~ "  holder: #{inspect(holder.pid)}"
    # Both the holder and the waiter reached the connection through the test.
    assert stderr =~
             ~r/holder: #{Regex.escape(inspect(holder.pid))} \$callers=\[#{Regex.escape(inspect(test_pid))}/

    assert stderr =~
             ~r/waiter: #{Regex.escape(inspect(waiter_pid))} \$callers=\[#{Regex.escape(inspect(test_pid))}/

    # The holder's stack names where it is sitting on the connection. The
    # checkout stack is DBConnection's own record of where it took it, pruned
    # of DBConnection frames (here only the Task's, since `Repo.checkout/1`
    # is that fn's tail call), and must be there rather than empty.
    [_, holder_part] = String.split(stderr, "holder current stacktrace:", parts: 2)
    [current, checkout] = String.split(holder_part, "holder checked the connection out at:")
    assert current =~ "KilnCMS.Test.CheckoutHolderLogTest.hold_connection/0"
    assert checkout =~ "Task.Supervised"
  end

  @tag capture_log: true
  test "a cold sign-in allowlist returns 503 and identifies the holder blocking its courier" do
    org = KilnCMS.OrgFixtures.org("sso-checkout")

    conn =
      Phoenix.ConnTest.build_conn(:get, "/auth/site-sso")
      |> Plug.Conn.assign(:current_org, org)

    # Enter at the gate so earlier tenant queries cannot take the timeout.
    # No registration override is active and the site has no last-known list.
    holder = start_holder()

    {response, stderr} =
      with_io(:stderr, fn ->
        KilnCMSWeb.Plugs.AdminAllowlist.call(conn, {:html, :sign_in})
      end)

    release_holder(holder)

    assert response.halted
    assert response.status == 503
    assert Plug.Conn.get_resp_header(response, "retry-after") == ["30"]
    assert stderr =~ "  holder: #{inspect(holder.pid)}"
    assert stderr =~ "was dropped from the queue"
    assert stderr =~ ~r/waiter: .* \$callers=\[.*#{Regex.escape(inspect(self()))}/

    # A failed read must not poison the cache for the next request.
    assert KilnCMS.Security.AdminAllowlist.policy(org.id, :sign_in) == :off
  end

  defp start_holder do
    test_pid = self()

    holder =
      Task.async(fn ->
        Repo.checkout(fn ->
          send(test_pid, :holding)
          hold_connection()
        end)
      end)

    assert_receive :holding, 5_000
    holder
  end

  defp release_holder(holder) do
    send(holder.pid, :release)
    Task.await(holder, 5_000)
  end

  defp hold_connection do
    receive do
      :release -> :ok
    after
      30_000 -> :ok
    end
  end
end

defmodule KilnCMS.Test.CheckoutHolderLogReportTest do
  @moduledoc """
  `KilnCMS.Test.CheckoutHolderLog`'s handler called directly, writing to a
  `StringIO` rather than the VM's standard error, so these can run async.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Repo
  alias KilnCMS.Test.CheckoutHolderLog

  test "a drop with no ownership proxy still reports the waiter and the raw message" do
    error = DBConnection.ConnectionError.exception("dropped after 1000ms", :queue_timeout)

    # A bare process has no `$callers`, so in manual mode (this module is
    # async) it has no checkout on the sandbox.
    {:ok, device} = StringIO.open("")
    test_pid = self()

    spawn(fn ->
      timed_out(error, device)
      send(test_pid, :reported)
    end)

    assert_receive :reported, 5_000
    {_, stderr} = StringIO.contents(device)

    assert stderr =~ "was dropped from the queue: dropped after 1000ms"
    assert stderr =~ "  connection: no ownership proxy for any of these callers"
    refute stderr =~ "holder:"
  end

  test "an explicit caller replaces the waiter's own sandbox checkout" do
    caller = start_supervised!({Agent, fn -> nil end})
    error = DBConnection.ConnectionError.exception("dropped", :queue_timeout)

    report = CheckoutHolderLog.report(error, [caller: caller], Repo)

    assert report =~ "no ownership proxy for any of these callers"
    refute report =~ "checked out for #{inspect(self())}"
  end

  test "an error that is not a queue timeout writes nothing" do
    error = DBConnection.ConnectionError.exception("connection refused", :error)

    {:ok, device} = StringIO.open("")
    assert :ok = timed_out(error, device)
    assert StringIO.contents(device) == {"", ""}
  end

  defp timed_out(error, device) do
    CheckoutHolderLog.handle_event(
      [:db_connection, :connection_error],
      %{count: 1},
      %{error: error, opts: []},
      %{repo: Repo, device: device}
    )
  end
end
