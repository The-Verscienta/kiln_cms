defmodule KilnCMSWeb.ScannerGuardDeliveryTest do
  @moduledoc """
  The scanner guard on the real delivery path (#2253): HTML 404s feed it,
  redirect-managed misses do not, browser Fetch Metadata earns ordinary
  misses (and bait hits from another site's page) an allowance, other bait
  hits count as bait, and a blocked address is refused afterwards.

  `async: false`: the guard's settings are application env and the rule cache is
  one named Cachex instance.
  """
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Security.IpBlocklist

  @moduletag :capture_log

  @ip {203, 0, 113, 77}

  setup do
    Application.put_env(:kiln_cms, :scanner_blocking, enabled: true, threshold: 3)
    IpBlocklist.clear()

    on_exit(fn ->
      Application.delete_env(:kiln_cms, :scanner_blocking)
      IpBlocklist.clear()
    end)

    {:ok, conn: %{loopback_conn() | remote_ip: @ip}}
  end

  defp counter_rows do
    %{rows: [[n]]} =
      KilnCMS.Repo.query!("SELECT count(*) FROM throttle_counters WHERE bucket LIKE 'scanner_%'")

    n
  end

  defp rule_count do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "sgd-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    length(CMS.list_ip_block_rules!(actor: admin, tenant: KilnCMS.Accounts.default_org_id()))
  end

  test "repeated 404s render as usual, then the address is refused", %{conn: conn} do
    for n <- 1..4 do
      assert conn |> get("/no-such-page-#{n}") |> response(404)
    end

    assert rule_count() == 1
    assert conn |> get("/no-such-page-5") |> response(403) == ""
  end

  # Fetch Metadata is a client claim: ordinary misses get an allowance of
  # `threshold` per window, then count.
  test "browser 404s are allowed up to the threshold, then counted", %{conn: conn} do
    conn = put_req_header(conn, "sec-fetch-mode", "navigate")

    for n <- 1..6, do: assert(conn |> get("/no-such-page-#{n}") |> response(404))
    assert rule_count() == 0

    assert conn |> get("/no-such-page-7") |> response(404)
    assert rule_count() == 1
    assert conn |> get("/no-such-page-8") |> response(403) == ""
  end

  test "a visitor with a few browser 404s is never blocked", %{conn: conn} do
    conn =
      conn
      |> put_req_header("sec-fetch-mode", "navigate")
      |> put_req_header("sec-fetch-dest", "document")

    for n <- 1..3, do: assert(conn |> get("/old-post-#{n}") |> response(404))

    assert rule_count() == 0
    assert conn |> get("/old-post-4") |> response(404)
  end

  for {label, headers} <- [
        {"Sec-Fetch-Mode: navigate", [{"sec-fetch-mode", "navigate"}]},
        {"a full same-origin browser header set",
         [
           {"sec-fetch-mode", "navigate"},
           {"sec-fetch-dest", "document"},
           {"sec-fetch-site", "same-origin"},
           {"sec-fetch-user", "?1"},
           {"user-agent",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 " <>
              "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"}
         ]}
      ] do
    test "bait hits with #{label} are counted", %{conn: conn} do
      Application.put_env(:kiln_cms, :scanner_blocking,
        enabled: true,
        threshold: 3,
        bait_threshold: 5
      )

      conn =
        Enum.reduce(unquote(Macro.escape(headers)), conn, fn {k, v}, c ->
          put_req_header(c, k, v)
        end)

      for _ <- 1..5, do: assert(conn |> get("/.env") |> response(404))
      assert rule_count() == 0

      assert conn |> get("/.env") |> response(404)
      assert rule_count() == 1
      assert conn |> get("/.env") |> response(403) == ""
    end
  end

  # A bait hit from another site's page is an ordinary browser miss: the
  # allowance (3), then the miss counter (3), then the trip.
  test "cross-site bait hits are counted as ordinary browser misses", %{conn: conn} do
    Application.put_env(:kiln_cms, :scanner_blocking,
      enabled: true,
      threshold: 3,
      bait_threshold: 5
    )

    conn = put_req_header(conn, "sec-fetch-site", "cross-site")

    for _ <- 1..6, do: assert(conn |> get("/.env") |> response(404))
    assert rule_count() == 0

    assert conn |> get("/.env") |> response(404)
    assert rule_count() == 1
    assert conn |> get("/.env") |> response(403) == ""
  end

  test "a redirect-managed path is not a miss", %{conn: conn} do
    page = Ash.Seed.seed!(KilnCMS.CMS.Page, %{title: "T", slug: "sgd-t", state: :published})

    CMS.create_redirect!(
      %{path: "/sgd-old", locale: "en", target_type: "page", target_id: page.id},
      # authorize?: false — test fixture standing in for an editor's rename redirect
      authorize?: false,
      tenant: KilnCMS.Accounts.default_org_id()
    )

    for _ <- 1..6, do: assert(conn |> get("/sgd-old") |> response(301))

    assert counter_rows() == 0
  end

  test "off by default: the same 404s write nothing", %{conn: conn} do
    Application.delete_env(:kiln_cms, :scanner_blocking)

    for n <- 1..6, do: assert(conn |> get("/no-such-page-#{n}") |> response(404))

    assert counter_rows() == 0
  end
end
