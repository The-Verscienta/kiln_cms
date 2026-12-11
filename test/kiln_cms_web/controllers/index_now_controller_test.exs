defmodule KilnCMSWeb.IndexNowControllerTest do
  @moduledoc """
  `/indexnow.txt` (#2257): the request site's key when it has turned IndexNow
  on, 404 otherwise, and never another site's key or the submission status.
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS

  setup do
    %{org: org("indexnow-key"), other: org("indexnow-key-other")}
  end

  test "404 until the site turns IndexNow on", %{conn: conn, org: org} do
    assert conn |> org_conn(org) |> get(~p"/indexnow.txt") |> response(404)

    CMS.save_site_index_now!(%{enabled: false}, authorize?: false, tenant: org.id)
    assert build_conn() |> org_conn(org) |> get(~p"/indexnow.txt") |> response(404)
  end

  test "serves the key, and only the key, as text/plain", %{conn: conn, org: org} do
    row = CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    CMS.record_index_now_submission!(row, %{last_error: "HTTP 403 secret detail"},
      authorize?: false,
      tenant: org.id
    )

    conn = conn |> org_conn(org) |> get(~p"/indexnow.txt")
    assert response(conn, 200) == row.key
    assert response_content_type(conn, :txt)
    # Revalidated every time, so a new key is seen at once.
    assert get_resp_header(conn, "cache-control") == ["no-cache"]
  end

  test "the 404 is never cached, so turning IndexNow on shows at once", %{conn: conn, org: org} do
    conn = conn |> org_conn(org) |> get(~p"/indexnow.txt")
    assert response(conn, 404)
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  test "each host serves its own site's key", %{conn: conn, org: org, other: other} do
    mine = CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    assert conn |> org_conn(org) |> get(~p"/indexnow.txt") |> response(200) == mine.key
    assert build_conn() |> org_conn(other) |> get(~p"/indexnow.txt") |> response(404)
  end
end
