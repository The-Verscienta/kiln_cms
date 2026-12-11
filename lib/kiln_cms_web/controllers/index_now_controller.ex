defmodule KilnCMSWeb.IndexNowController do
  @moduledoc """
  `/indexnow.txt` (#2257): the request site's IndexNow key, which search
  engines fetch to check that a submission naming this host came from it.

  Every submission names this file as its `keyLocation`, which the protocol
  accepts anywhere on the host; at the root it vouches for every URL on it.

  404 unless the site has turned IndexNow on (`KilnCMS.CMS.SiteIndexNow`). The
  row is admin-only, so it is read as the `:index_now` system actor and only
  the key is served; the submission status never leaves the settings page.
  """
  use KilnCMSWeb, :controller

  def show(conn, _params) do
    org = KilnCMSWeb.Tenant.current_org(conn)

    case settings(org.id) do
      %{key: key} ->
        conn
        |> put_resp_content_type("text/plain", "utf-8")
        # Revalidated on every read: an engine must see a new key, or the
        # file appearing when IndexNow is turned on, at once.
        |> put_resp_header("cache-control", "no-cache")
        |> send_resp(200, key)

      nil ->
        conn
        |> put_resp_content_type("text/plain", "utf-8")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(404, "Not Found\n")

      :unavailable ->
        conn
        |> put_resp_content_type("text/plain", "utf-8")
        |> put_resp_header("cache-control", "no-store")
        |> put_resp_header("retry-after", "60")
        |> send_resp(503, "Service Unavailable\n")
    end
  end

  # A failed read is "try again", never "no key" (an engine would read a 404
  # as the key withdrawn) and never a 500.
  defp settings(org_id) do
    KilnCMS.IndexNow.settings(org_id)
  rescue
    _error -> :unavailable
  end
end
