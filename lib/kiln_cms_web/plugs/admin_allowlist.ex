defmodule KilnCMSWeb.Plugs.AdminAllowlist do
  @moduledoc """
  The HTTP gate of a site's admin allowlist (#2248): refuses a request to the
  console, `/setup`, a sign-in route or a monitoring endpoint
  (`GET /api/security/posture`, #2521; `GET /api/security/plugin-health`,
  #2571) from an address the site has not listed. The socket half is
  `KilnCMSWeb.AdminAllowlist`; the list is `KilnCMS.Security.AdminAllowlist`.

  It is a router pipeline, not an endpoint plug with path prefixes, in four
  flavors: `:admin_allowlist` (the console and `/setup`, HTML),
  `:admin_allowlist_api` (`GET /api/security/posture` and
  `GET /api/security/plugin-health`, JSON),
  `:sign_in_allowlist` (the sign-in family, HTML) and `:sign_in_allowlist_api`
  (`POST /api/auth/sign_in*`, JSON). The sign-in pair asks for the `:sign_in`
  surface, which the site can open while its console stays behind the list
  ("Also restrict sign-in", #2493; `KilnCMS.Security.AdminAllowlist`). The
  option is the format, or `{format, surface}`: which routes are gated is a fact on each
  route (`pipe_through`), pinned by
  `test/kiln_cms_web/admin_allowlist_routes_test.exs`, and public delivery
  never runs it. It comes **first** in each gated `pipe_through`, ahead of the
  session, so a refused request reads no session and is never signed in by a
  remember-me cookie (whose `Set-Cookie` it would otherwise carry).

  The address is `KilnCMSWeb.Plugs.ClientIp.access_ip/1`: `conn.remote_ip` as
  that plug resolved it, or none when the request came through a proxy that did
  not say who the client is, which a list refuses. The endpoint's `KilnCMSWeb.Plugs.IpBlock` has
  already run, so a block always wins over the allowlist.

  ## What a refused request gets

    * HTML: a `403` page saying the site only allows sign-in and its console
      from approved networks, showing the visitor their own address (most
      people refused here are the site's own admins on the wrong network, or
      behind a proxy Kiln does not trust), with a strict CSP of its own,
      `cache-control: no-store` and `x-robots-tag: noindex`.
    * JSON: `403` `network_not_allowed` in the API's error envelope, with
      `cache-control: no-store` and `x-robots-tag: noindex` too. The detail is
      the HTML page's neutral heading, since it answers more than sign-in.
    * When the list cannot be read: `503` with `retry-after: 30`
      (`temporarily_unavailable`), and no address.

  Every refusal emits `kiln_cms.admin_allowlist.refused.count`; one from
  outside the list also records `admin_access_refused`, sampled.

  A request it lets through carries the admitted address on to the page's
  LiveView session (`KilnCMSWeb.AdminAllowlist.stamp_conn/2`), which is how the
  page's socket knows what the HTTP gate saw.
  """
  @behaviour Plug

  use Gettext, backend: KilnCMSWeb.Gettext

  import Plug.Conn

  alias KilnCMS.Security.AdminAllowlist
  alias KilnCMSWeb.AdminAllowlist, as: Gate
  alias KilnCMSWeb.Plugs.ClientIp

  @csp "default-src 'none'; style-src 'self'; img-src 'self'; base-uri 'none'; " <>
         "form-action 'none'; frame-ancestors 'none'"

  @impl true
  def init(format) when format in [:html, :json], do: {format, :console}

  def init({format, surface} = opts)
      when format in [:html, :json] and surface in [:console, :sign_in],
      do: opts

  @impl true
  def call(%Plug.Conn{assigns: %{current_org: %{id: org_id} = org}} = conn, {format, surface})
      when is_binary(org_id) do
    case AdminAllowlist.check(org_id, ClientIp.access_ip(conn), surface) do
      :allowed -> Gate.stamp_conn(conn, org_id)
      reason -> refuse(conn, format, reason, org)
    end
  end

  # `SetTenant` assigns a site to every request it lets through; without one
  # there is no list to apply.
  def call(conn, _format), do: conn

  defp refuse(conn, format, reason, org) do
    surface = if format == :json, do: :api, else: :http
    Gate.count_refusal(surface, reason)

    if reason == :not_listed do
      Gate.record_refusal(
        org.id,
        conn.remote_ip,
        KilnCMS.Security.Recorder.request_context(conn),
        surface
      )
    end

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-robots-tag", "noindex")
    |> respond(format, reason, org)
    |> halt()
  end

  @doc """
  The refusal page for a tab whose page is admitted while a connection it makes
  is not: its collaboration connection (`:collaboration`, #3941), its live one
  (`:connection`, #4093), or a live one Kiln could not check
  (`:connection_unchecked`). The gate's own `403` document with its own wording,
  and no address, since the one this request came from is the listed one.
  """
  @spec send_live_connection_refused(
          Plug.Conn.t(),
          :collaboration | :connection | :connection_unchecked
        ) :: Plug.Conn.t()
  def send_live_connection_refused(%Plug.Conn{assigns: %{current_org: org}} = conn, page)
      when page in [:collaboration, :connection, :connection_unchecked] do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("x-robots-tag", "noindex")
    |> respond(:html, page, org)
  end

  defp respond(conn, :json, :not_listed, _org) do
    KilnCMSWeb.ApiError.send(
      conn,
      :forbidden,
      "network_not_allowed",
      gettext("Not available from this network")
    )
  end

  defp respond(conn, :json, :unavailable, _org) do
    conn
    |> put_resp_header("retry-after", "30")
    |> KilnCMSWeb.ApiError.send(
      :service_unavailable,
      "temporarily_unavailable",
      gettext("Temporarily unavailable")
    )
  end

  defp respond(conn, :html, reason, org) do
    status = if reason == :unavailable, do: 503, else: 403

    conn = if status == 503, do: put_resp_header(conn, "retry-after", "30"), else: conn

    # Rendered through the view like any page (HEEx escapes every value),
    # without the app's layouts: the gate runs ahead of the session and the
    # CSP nonce they need.
    conn
    |> put_resp_header("content-security-policy", @csp)
    |> put_resp_header("x-content-type-options", "nosniff")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_status(status)
    |> Phoenix.Controller.put_format("html")
    |> Phoenix.Controller.put_root_layout(false)
    |> Phoenix.Controller.put_layout(false)
    |> Phoenix.Controller.put_view(html: KilnCMSWeb.AdminAllowlistHTML)
    |> Phoenix.Controller.render(:refused,
      reason: reason,
      ip: ip_text(conn.remote_ip),
      site_url: KilnCMSWeb.Plugs.ConsoleHost.site_url(org),
      locale: Gettext.get_locale(KilnCMSWeb.Gettext)
    )
  end

  defp ip_text(ip), do: ip |> :inet.ntoa() |> to_string()
end
