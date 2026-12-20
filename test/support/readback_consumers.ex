defmodule KilnCMS.ReadbackConsumers do
  @moduledoc """
  Three consumers of Kiln, as separate sites are built (#3951). Each verifies
  the signed webhook it is sent, reads the real artifact endpoint, and serves a
  page with the revision marker taken from the artifact it rendered:

    * `:request_time` — renders each page as it is asked for. The webhook is
      only acknowledged.
    * `:cached` — keeps what it rendered, and revalidates behind the reader:
      the webhook marks a page stale, the next request still gets the old one
      and renders the new one for whoever comes after.
    * `:static` — the webhook queues a build and is acknowledged at once. The
      old files are served until `build/1` runs.

  A page whose document is gone is answered 404, or, for `withdrawn: :marker`,
  200 with the withdrawn marker.
  """
  alias KilnCMS.Readback.Marker
  alias KilnCMS.Webhooks

  require Phoenix.ConnTest

  @endpoint KilnCMSWeb.Endpoint
  @origin "https://www.example.com/blog/"

  @doc """
  Starts one and stubs both directions: Kiln's webhooks to it, and Kiln's
  looks at its pages.
  """
  def start(kind, secret, opts \\ []) do
    {:ok, state} =
      Agent.start_link(fn ->
        %{
          kind: kind,
          secret: secret,
          withdrawn: Keyword.get(opts, :withdrawn, :gone),
          pages: %{},
          stale: MapSet.new(),
          ids: %{}
        }
      end)

    Req.Test.stub(KilnCMS.Webhooks, &webhook(state, &1))
    Req.Test.stub(KilnCMS.Readback, &page(state, &1))
    state
  end

  @doc "Run the builds a static site has queued."
  def build(state) do
    for slug <- Agent.get(state, & &1.stale), do: store(state, slug)
    :ok
  end

  defp webhook(state, conn) do
    {:ok, body, conn} = Plug.Conn.read_body(conn)
    [signature] = Plug.Conn.get_req_header(conn, Webhooks.timestamped_signature_header())
    :ok = Webhooks.verify(Agent.get(state, & &1.secret), body, signature)
    %{"data" => %{"slug" => slug, "id" => id}} = Jason.decode!(body)

    Agent.update(state, fn s ->
      %{s | stale: MapSet.put(s.stale, slug), ids: Map.put(s.ids, slug, id)}
    end)

    Plug.Conn.send_resp(conn, 202, "")
  end

  defp page(state, conn) do
    slug = String.replace_prefix("https://#{conn.host}#{conn.request_path}", @origin, "")
    {status, body} = state |> Agent.get(& &1) |> serve(state, slug)
    Plug.Conn.send_resp(conn, status, body)
  end

  defp serve(%{kind: :request_time} = s, _state, slug), do: render(s, slug)

  defp serve(%{kind: :cached} = s, state, slug) do
    case s.pages do
      %{^slug => old} ->
        if slug in s.stale, do: store(state, slug)
        old

      _not_rendered_yet ->
        store(state, slug)
        Agent.get(state, & &1.pages[slug])
    end
  end

  defp serve(%{kind: :static} = s, _state, slug), do: Map.get(s.pages, slug, {404, "Not found"})

  defp store(state, slug) do
    page = state |> Agent.get(& &1) |> render(slug)

    Agent.update(state, fn s ->
      %{s | pages: Map.put(s.pages, slug, page), stale: MapSet.delete(s.stale, slug)}
    end)
  end

  defp render(s, slug) do
    conn =
      Phoenix.ConnTest.get(KilnCMSWeb.ConnCase.build_conn(), "/api/content/page/#{slug}")

    case conn do
      %{status: 200} ->
        artifact = Jason.decode!(conn.resp_body)
        # The artifact's own `updated_at`, so the marker names what is on the
        # page and not what the webhook announced.
        {200, document(artifact["title"], s.ids[slug] <> "@" <> artifact["updated_at"])}

      _gone when s.withdrawn == :marker ->
        {200, document("Withdrawn", Marker.value(s.ids[slug], :withdrawn))}

      _gone ->
        {404, "Not found"}
    end
  end

  defp document(title, marker) do
    ~s(<!doctype html><html><head><title>#{title}</title>) <>
      ~s(<meta name="kiln-revision" content="#{marker}"></head><body>#{title}</body></html>)
  end
end
