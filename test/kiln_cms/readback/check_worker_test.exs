defmodule KilnCMS.Readback.CheckWorkerTest do
  @moduledoc """
  What uses up none of a check's looks (#3951): a node with no socket to spare,
  and a host that is being paced.

  `async: false`: both are application env.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.ReadbackFixtures

  alias KilnCMS.Readback.Throttle
  alias KilnCMS.Test.PinnedFetch

  setup do
    stub_hook()
    admin = user(:admin)
    # A host of its own: the pacing is the node's, not the test's.
    host = "host-#{System.unique_integer([:positive])}.test"
    target!(endpoint!(admin), admin, %{url_template: "https://#{host}/{slug}"})
    page = page!(admin)
    deliver()
    %{host: host, page: page, check: last_check(page)}
  end

  defp configure(key, value) do
    before = Application.get_env(:kiln_cms, key, [])
    Application.put_env(:kiln_cms, key, value)
    on_exit(fn -> Application.put_env(:kiln_cms, key, before) end)
  end

  test "no socket: it comes back, with nothing recorded", %{host: host, check: check} do
    PinnedFetch.enable!([host], fn _request -> %Req.TransportError{reason: :emfile} end)
    configure(KilnCMS.Readback, req_options: PinnedFetch.req_options())

    assert {{:snooze, seconds}, check} = look(check)
    assert seconds in 20..40
    assert %{state: :acknowledged, looks: 0, observations: []} = check

    # Not for ever: after six hours it is said, and the looks run out.
    check =
      Ash.Seed.update!(check, %{acknowledged_at: DateTime.add(DateTime.utc_now(), -6, :hour)})

    assert {{:snooze, _}, %{state: :unreachable, looks: 1} = check} = look(check)
    assert [%{reason: :busy, http_status: nil}] = check.observations
  end

  test "a paced host: no request, and nothing recorded", %{host: host, page: page, check: check} do
    configure(Throttle, per_host: {1, 60_000})
    assert Throttle.check(String.upcase(host)) == :ok
    serve(shows(page))

    assert {{:snooze, seconds}, %{state: :acknowledged, looks: 0}} = look(check)
    assert seconds in 1..63
    refute_received {:looked, _conn}
  end
end
