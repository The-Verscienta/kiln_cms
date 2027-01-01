defmodule KilnCMSWeb.Plugs.E2EAllowlist do
  @moduledoc """
  Puts a site's admin allowlist and the server's trusted proxies in force for
  the browser E2E suite (#4093).

  `config/e2e.exs` sets no `:trusted_proxies` and the seeded site has no list, so
  every other spec reaches the console from anywhere, and
  `e2e/tests/api_key_form.spec.js` can be a proxy nobody configured.
  `e2e/tests/refused_live_connection.spec.js` needs the opposite: a proxy that is
  trusted, and says one address for the page and another for its socket. It sets
  both here and puts the previous values back afterwards. The proxies are
  VM-global, which is safe only because the suite runs one spec at a time
  (`workers: 1`).

  `POST` with `cidrs` and `trusted_proxies`, each a list of strings, and the
  `address` the admin saves from, as the site's signed-in admin. The answer is
  `{"cidrs": [...], "trusted_proxies": [...], "was": {"cidrs": [...],
  "trusted_proxies": [...]}}`, and the caller posts `was` back. The address is
  given because the browser suite comes from loopback, which no list may name. A
  list must admit it: the save goes through the resource's own lock-out check,
  and its confirmation too.

  Mounted only inside the router's compile-gated dev-tools scope, like
  `KilnCMSWeb.Plugs.E2ECollab`, which `KilnCMS.Application` refuses in `:prod`.
  That scope runs `protect_from_forgery`, so the spec sends a signed-in page's
  CSRF token.
  """

  @behaviour Plug

  import Plug.Conn

  alias KilnCMS.CMS

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(%Plug.Conn{method: "POST"} = conn, _opts) do
    with %{"cidrs" => cidrs, "trusted_proxies" => proxies, "address" => address} <- conn.params,
         true <- strings?([address]) and strings?(cidrs) and strings?(proxies),
         {:ok, ip} <- :inet.parse_strict_address(String.to_charlist(address)),
         %{current_org: %{} = org} <- conn.assigns,
         opts = [actor: conn.assigns[:current_user], tenant: org],
         {:ok, rows} <- CMS.list_site_admin_allowlist([authorize_with: :error] ++ opts),
         {:ok, _row} <- put_in_force(cidrs, ip, opts) do
      was = %{
        cidrs: Enum.flat_map(rows, & &1.cidrs),
        trusted_proxies: Application.get_env(:kiln_cms, :trusted_proxies, [])
      }

      Application.put_env(:kiln_cms, :trusted_proxies, proxies)
      reply(conn, 200, %{cidrs: cidrs, trusted_proxies: proxies, was: was})
    else
      {:error, %Ash.Error.Forbidden{}} -> reply(conn, 403, %{error: "not the site's admin"})
      {:error, %{} = error} -> reply(conn, 422, %{error: Exception.message(error)})
      _other -> reply(conn, 400, %{error: "needs cidrs, trusted_proxies and an address"})
    end
  end

  def call(conn, _opts) do
    conn
    |> put_resp_header("allow", "POST")
    |> reply(405, %{error: "POST only"})
  end

  # As an admin does it: save, then confirm what the save left pending.
  defp put_in_force(cidrs, ip, opts) do
    saved =
      CMS.save_site_admin_allowlist(
        %{cidrs: cidrs, restrict_sign_in: true},
        [context: %{client_ip: ip}] ++ opts
      )

    with {:ok, %{pending_at: %DateTime{} = at} = row} <- saved do
      CMS.confirm_site_admin_allowlist(
        row,
        %{pending_at: at},
        [context: %{client_ip: ip, socket_ip: ip}] ++ opts
      )
    end
  end

  defp strings?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)

  defp reply(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
