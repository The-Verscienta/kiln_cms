defmodule KilnCMSWeb.AccountController do
  @moduledoc """
  Self-service account data export (GDPR Art. 15/20, #212).

  `GET /editor/account/export.json` streams the signed-in user's own profile and
  notification preferences as a downloadable JSON file. Authenticated users only;
  the payload is scoped to `current_user`, so a request can only ever export the
  caller's own data.

  ## Which sites it covers

  Every site, unless the console shares an origin with several organizations' sites
  (`KilnCMSWeb.Tenant.console_origin_refusal/0`, which fails closed). This address is
  then served on each site's own host, where the site's injected code can fetch it as the
  person who visits. So the file holds what this site has about them, and no other
  site's, as `/account` does (`KilnCMSWeb.AccountLive`). `covers` says which it is, and
  doesn't say whether there is more.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Accounts
  alias KilnCMSWeb.Tenant

  def export(conn, _params) do
    # Never kept by the browser: a script on a site could ask it for the copy.
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    case conn.assigns[:current_user] do
      nil ->
        conn
        |> put_status(:unauthorized)
        |> text("You must be signed in to export your data.")

      user ->
        body = conn |> export_for(user) |> Jason.encode!(pretty: true)

        conn
        |> put_resp_content_type("application/json")
        |> put_resp_header(
          "content-disposition",
          ~s(attachment; filename="kiln-account-export.json")
        )
        |> send_resp(200, body)
    end
  end

  defp export_for(conn, user) do
    if Tenant.console_origin_refusal() do
      org_id = Tenant.current_org_id(conn)

      user
      |> Accounts.export_user_data(only_org: org_id)
      |> Map.put(:covers, %{
        every_site: false,
        org_id: org_id,
        note:
          "This file holds what this site has about you, without your account's role " <>
            "and settings, which apply to every site. If you use other sites with the same account, download " <>
            "the file there too, or ask the operator for one file with everything."
      })
    else
      user |> Accounts.export_user_data() |> Map.put(:covers, %{every_site: true})
    end
  end
end
