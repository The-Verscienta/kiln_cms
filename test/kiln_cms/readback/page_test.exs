defmodule KilnCMS.Readback.PageTest do
  @moduledoc """
  The request a look makes (#3951): what is refused, how it is bounded, and what
  is the node's own trouble rather than the page's.

  `async: false`: the pinned path and the time limit are application env.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Readback.{Marker, Page}
  alias KilnCMS.Test.PinnedFetch

  @url "https://page.test/blog/dose"
  @id "3f0c8c1e-7b52-4c6b-9a43-0d0f5d1d2a77"

  defp configure(config) do
    before = Application.get_env(:kiln_cms, KilnCMS.Readback, [])
    Application.put_env(:kiln_cms, KilnCMS.Readback, Keyword.merge(before, config))
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Readback, before) end)
  end

  defp pinned(answer, opts \\ []) do
    PinnedFetch.enable!(["page.test"], answer, opts)
    configure(req_options: PinnedFetch.req_options())
  end

  defp ok(_request), do: Req.Response.new(status: 200, body: meta())
  defp meta, do: ~s(<meta name="kiln-revision" content="#{Marker.value(@id, :withdrawn)}">)

  test "reads the page over the guarded path" do
    pinned(&ok/1)
    assert Page.look(@url) == {:page, 200, [{@id, :withdrawn}]}
    assert_received {:pinned_request, _slot}
  end

  test "an address that resolves to a private network is refused, unasked" do
    for address <- [{10, 0, 0, 1}, {127, 0, 0, 1}, {169, 254, 169, 254}, {192, 168, 1, 1}] do
      pinned(&ok/1, resolve: &PinnedFetch.found(&1, [address]))
      assert Page.look(@url) == {:error, :blocked_address}, inspect(address)
      refute_received {:pinned_request, _slot}
    end
  end

  test "so is one that names such an address" do
    pinned(&ok/1)

    for url <- ["https://127.0.0.1/x", "https://[::1]/x", "https://localhost/x"] do
      assert Page.look(url) == {:error, :blocked_address}, url
      refute_received {:pinned_request, _slot}
    end
  end

  test "a name that does not resolve" do
    pinned(&ok/1, resolve: fn _host -> {:error, :nxdomain} end)
    assert Page.look(@url) == {:error, :dns}
  end

  test "a page that never finishes is stopped at the total limit" do
    test = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(test, {:serving, self()})
      Process.sleep(:infinity)
      conn
    end)

    configure(req_options: [plug: {Req.Test, __MODULE__}], timeout_ms: 200)

    {took, answer} = :timer.tc(fn -> Page.look(@url) end, :millisecond)
    assert answer == {:error, :timeout}
    assert took < 5_000

    assert_received {:serving, fetcher}
    refute Process.alive?(fetcher)
  end

  test "the limit is 30 seconds" do
    assert Page.timeout_ms() == 30_000
  end

  test "no socket to spare on this node is busy, not a fault of the page" do
    pinned(fn _request -> %Req.TransportError{reason: :emfile} end)
    assert Page.look(@url) == :busy
  end

  test "reads a page's beginning, however long it is" do
    configure(req_options: [plug: {Req.Test, __MODULE__}])
    filler = String.duplicate("x", 400_000)

    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, "<head>#{meta()}</head>" <> filler))
    assert Page.look(@url) == {:page, 200, [{@id, :withdrawn}]}

    # Past the limit the marker is not seen, which is never a pass.
    Req.Test.stub(__MODULE__, &Plug.Conn.send_resp(&1, 200, filler <> meta()))
    assert Page.look(@url) == {:page, 200, []}
  end

  test "a transport failure comes back as its code, through the fetch itself" do
    configure(req_options: [plug: {Req.Test, __MODULE__}])

    for {failure, code} <- [timeout: :timeout, econnrefused: :connection, closed: :connection] do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, failure))
      assert Page.look(@url) == {:error, code}, inspect(failure)
    end
  end

  test "a failure comes back as a code, never as its text" do
    assert Page.reason("blocked URL: hostname could not be resolved") == :dns
    assert Page.reason("blocked URL: must not target private addresses") == :blocked_address
    assert Page.reason("request failed: %Req.TransportError{reason: :timeout}") == :timeout

    assert Page.reason("request failed: %Req.TransportError{reason: :econnrefused}") ==
             :connection

    assert Page.reason("anything at all") == :connection
  end
end
