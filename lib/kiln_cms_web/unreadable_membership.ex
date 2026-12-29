defmodule KilnCMSWeb.UnreadableMembership do
  @moduledoc """
  What a browser is served when a gate on its session needs the account's tier
  and the memberships cannot be read (`KilnCMS.Accounts.Scoping.LookupError`).

  The idle timeout and the second-factor gate judge every signed-in request,
  the public site's included. Letting the request through as signed in would
  skip the gate, so:

    * on a **public delivery** route (`public_delivery?/1`) the one request is
      served as an anonymous visitor's: no user, so no gated content. The
      session, its token and the cookies are left as they are, and the next
      request is judged again. The response is `private, no-store`: the page is
      right for this moment only, and no cache, the browser's own included,
      may hand it out once the tier can be read;
    * anywhere else the error is raised, which is a 503.

  `mount/2` is the same for the mount of an anonymous-tolerant public page
  (`/membership`, a plugin's public pages).
  """

  import Plug.Conn

  alias KilnCMS.Accounts.Scoping.LookupError
  alias Phoenix.LiveView

  require Logger

  # Pipelines and live sessions that serve the public site. A plugin's public
  # pages ride `:browser` alone, so they are known by their live session.
  @public_pipelines [:delivery, :media_transform]
  @public_live_sessions [:plugin_public_routes]

  @doc """
  Run `gate` on a request, answering an unreadable tier as the moduledoc says.
  """
  @spec request(Plug.Conn.t(), (-> Plug.Conn.t())) :: Plug.Conn.t()
  def request(conn, gate) when is_function(gate, 0) do
    gate.()
  rescue
    error in LookupError ->
      if public_delivery?(conn),
        do: serve_signed_out(conn, error),
        else: reraise(error, __STACKTRACE__)
  end

  @doc """
  Run `gate`, an `on_mount` step of a public page that tolerates anonymous
  visitors. With an unreadable tier the page mounts with no user.
  """
  @spec mount(LiveView.Socket.t(), (-> {:cont | :halt, LiveView.Socket.t()})) ::
          {:cont | :halt, LiveView.Socket.t()}
  def mount(socket, gate) when is_function(gate, 0) do
    gate.()
  rescue
    error in LookupError ->
      log(error)
      {:cont, Phoenix.Component.assign(socket, :current_user, nil)}
  end

  @doc """
  Whether the request is for the public site, by the route it matched: the
  router's own answer, since its catch-alls match any path.
  """
  @spec public_delivery?(Plug.Conn.t()) :: boolean()
  def public_delivery?(conn) do
    case Phoenix.Router.route_info(KilnCMSWeb.Router, conn.method, conn.path_info, conn.host) do
      %{pipe_through: pipelines} = route ->
        Enum.any?(@public_pipelines, &(&1 in pipelines)) or
          live_session(route) in @public_live_sessions

      _no_route ->
        false
    end
  end

  defp live_session(%{phoenix_live_view: {_view, _action, _opts, %{name: name}}}), do: name
  defp live_session(_controller_route), do: nil

  # Registered by the first plugs of the pipeline, so it runs after whatever
  # the page sets for itself.
  defp serve_signed_out(conn, error) do
    log(error)

    conn
    |> assign(:current_user, nil)
    |> register_before_send(fn conn ->
      conn
      |> delete_resp_header("etag")
      |> put_resp_header("cache-control", "private, no-store")
    end)
  end

  defp log(error),
    do: Logger.warning("Serving one public page as signed out: #{Exception.message(error)}")
end
