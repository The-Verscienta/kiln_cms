defmodule KilnCMSWeb.GuardedAsyncTest do
  use KilnCMSWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias KilnCMSWeb.GuardedAsync

  defmodule View do
    use Phoenix.LiveView

    @impl true
    def mount(_params, %{"test" => test}, socket) do
      {:ok, Phoenix.Component.assign(socket, :test, :erlang.binary_to_term(test))}
    end

    @impl true
    def handle_info({:run, start, what, fun}, socket) do
      Gettext.put_locale(KilnCMSWeb.Gettext, "fr")
      {:noreply, apply(GuardedAsync, start, [socket, :work, what, fun])}
    end

    @impl true
    def handle_async(:work, answer, socket) do
      send(socket.assigns.test, {:answer, answer})
      {:noreply, socket}
    end

    @impl true
    def render(assigns), do: ~H"<p>View</p>"
  end

  setup %{conn: conn} do
    session = %{"test" => :erlang.term_to_binary(self())}
    {:ok, lv, _html} = live_isolated(conn, View, session: session)
    %{lv: lv}
  end

  defp run(lv, start, what \\ "work", fun), do: send(lv.pid, {:run, start, what, fun})

  # As when the browser goes away.
  defp leave(lv) do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(lv.pid)
    GenServer.stop(lv.pid, {:shutdown, :closed})
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  # Work that says where it runs, and then waits to be let go.
  defp held do
    test = self()

    fn ->
      send(test, {:working, self()})

      receive do
        :go -> send(test, :finished)
      end
    end
  end

  for start <- [:start, :start_detached] do
    describe "#{start}/4" do
      test "answers with the result, in the view's language", %{lv: lv} do
        run(lv, unquote(start), fn -> {:error, Gettext.get_locale(KilnCMSWeb.Gettext)} end)
        assert_receive {:answer, {:ok, {:done, {:error, "fr"}}}}, 2_000
      end

      test "stops a raise, a throw and an exit, and logs their kind alone", %{lv: lv} do
        for {fun, kind} <- [
              {fn -> raise ArgumentError, "sentinel" end, "ArgumentError"},
              {fn -> throw("sentinel") end, "throw"},
              {fn -> exit("sentinel") end, "exit"}
            ] do
          log =
            capture_log(fn ->
              run(lv, unquote(start), "guarded #{kind}", fun)
              assert_receive {:answer, {:ok, :stopped}}, 2_000
            end)

          assert log =~ "guarded #{kind} stopped before it finished: #{kind}"
          refute log =~ "sentinel"
        end
      end
    end
  end

  test "start/4 ends with the view", %{lv: lv} do
    run(lv, :start, held())
    assert_receive {:working, work}, 2_000
    ref = Process.monitor(work)

    leave(lv)
    assert_receive {:DOWN, ^ref, _, _, _}, 2_000
    refute_received :finished
  end

  test "start_detached/4 goes on without the view", %{lv: lv} do
    run(lv, :start_detached, held())
    assert_receive {:working, work}, 2_000

    leave(lv)
    send(work, :go)
    assert_receive :finished, 2_000
  end

  test "work that is killed is reported to the view that is still there", %{lv: lv} do
    log =
      capture_log(fn ->
        run(lv, :start_detached, "killed work", held())
        assert_receive {:working, work}, 2_000
        Process.exit(work, :kill)
        assert_receive {:answer, {:ok, :stopped}}, 2_000
      end)

    assert log =~ "killed work stopped before it finished: killed"
  end
end
