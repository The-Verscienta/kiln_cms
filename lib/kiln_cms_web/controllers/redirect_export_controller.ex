defmodule KilnCMSWeb.RedirectExportController do
  @moduledoc """
  The site's redirects as a CSV download (part of #2260) —
  `GET /editor/redirects/export.csv`.

  Every redirect of the site, automatic slug-change rows and manual ones
  alike, as `path,locale,target_type,target_slug`: the file
  `/editor/redirects` imports back (`KilnCMSWeb.RedirectCSV`).

  Admin-gated, the same tier as `KilnCMSWeb.RedirectLive` itself, and charged
  to the `:export` rate bucket per actor. Reads run as the actor in the
  site's tenant, so another site's redirects never appear. Over
  `RedirectCSV.max_export/0` rows the answer is 413, never a truncated file;
  a failed read answers 503.
  Cells go through `KilnCMSWeb.CSV`'s formula guard. No security event is
  recorded: a redirect is served to anyone who requests the old URL and listed
  by the public JSON:API. The one thing here that may not be public is the
  slug of a target that is a draft or in the trash.
  """
  use KilnCMSWeb, :controller

  alias KilnCMSWeb.CSV
  alias KilnCMSWeb.Plugs.RateLimit, as: RateLimitPlug
  alias KilnCMSWeb.RateLimit
  alias KilnCMSWeb.RedirectCSV

  # The body is a text/csv attachment, never a document.
  # sobelow_skip ["XSS.SendResp"]
  def export_csv(conn, _params) do
    actor = conn.assigns[:current_user]
    org = KilnCMSWeb.Tenant.current_org(conn)

    with :ok <- require_admin(conn),
         :ok <- charge(actor),
         {:ok, lines} <- RedirectCSV.export(actor, org) do
      conn
      |> put_resp_content_type("text/csv")
      |> put_resp_header(
        "content-disposition",
        ~s(attachment; filename="redirects-#{Date.utc_today()}.csv")
      )
      |> send_resp(200, [CSV.bom() | lines])
    else
      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{error: "admin_required"})

      {:deny, retry_after_ms} ->
        RateLimitPlug.deny(conn, retry_after_ms)

      {:error, :unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{
          error: "unavailable",
          message: gettext("Couldn't read this site's redirects. Try again.")
        })

      {:error, :too_many} ->
        conn
        |> put_status(:request_entity_too_large)
        |> json(%{
          error: "too_many_rows",
          message:
            gettext("This site has more than %{max} redirects, too many for one export.",
              max: RedirectCSV.max_export()
            )
        })
    end
  end

  defp require_admin(conn) do
    if KilnCMSWeb.LiveUserAuth.effective_tier(conn) == :admin,
      do: :ok,
      else: {:error, :forbidden}
  end

  defp charge(actor) do
    case RateLimit.check(:export, "actor:" <> actor.id) do
      :allow -> :ok
      {:deny, retry_after_ms} -> {:deny, retry_after_ms}
    end
  end
end
