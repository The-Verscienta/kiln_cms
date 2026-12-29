defmodule KilnCMSWeb.UnresolvedClientAccessTest do
  @moduledoc """
  A credential bound to networks, where the request came through a proxy that
  did not say who the client is (ADR 0123). The proxy's own address is inside
  the credential's networks in every case, and must not stand in for the
  client's: over HTTP the credential is refused, as a socket already refuses it.

  The admin allowlist's half is in `KilnCMSWeb.AdminAllowlistTest`; which
  requests count as unresolved is `KilnCMSWeb.Plugs.ClientIpTest`.

  `async: false`: the proxy settings are application config.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.Test.Upgrades, only: [credential!: 1, token: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Security.ScannerGuard
  alias KilnCMSWeb.Plugs.ClientIp

  @moduletag :capture_log

  @proxy {10, 9, 9, 9}
  @networks ["10.0.0.0/8", "203.0.113.0/24"]

  setup do
    for key <- [:trusted_proxies, :trusted_proxy_header, :client_ip_header] do
      previous = Application.fetch_env(:kiln_cms, key)
      Application.delete_env(:kiln_cms, key)

      on_exit(fn -> restore(key, previous) end)
    end

    Application.put_env(:kiln_cms, :trusted_proxies, ["10.9.9.0/24"])
    :ok
  end

  # `{settings, peer, headers}` for each way a client can be unknown.
  defp unresolved do
    named = {"x-forwarded-for", "203.0.113.50"}

    contradiction = [
      trusted_proxies: ["none"],
      client_ip_header: {:refused, "fly-client-ip", "not Fly"}
    ]

    [
      {contradiction, @proxy, [named]},
      {[trusted_proxies: ["none", "10.9.9.0/24"]], @proxy, [named]},
      {[], @proxy, []},
      {[], @proxy, [{"x-forwarded-for", "203.0.113.50, unknown"}]},
      {[], @proxy, [{"x-real-ip", "203.0.113.50"}]},
      {[], {10, 1, 1, 1}, [named]},
      {[trusted_proxies: ["10.9.9.0/33"]], @proxy, [named]},
      {[trusted_proxies: [","]], @proxy, [named]},
      {[trusted_proxies: [], client_ip_header: {:refused, "fly-client-ip", "not Fly"}], @proxy,
       [{"forwarded", "for=203.0.113.50"}]},
      {[trusted_proxy_header: {:refused, "x", "not a header"}], @proxy, [named]},
      {[client_ip_header: {:header, "fly-client-ip"}], @proxy, [named]},
      {[client_ip_header: {:header, "fly-client-ip"}], @proxy, [{"fly-client-ip", "unknown"}]}
    ]
  end

  defp conn_from(peer, headers, token) do
    conn = %{build_conn() | remote_ip: peer, req_headers: headers}

    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp each_unresolved(fun) do
    for {settings, peer, headers} = kase <- unresolved() do
      before = Application.get_all_env(:kiln_cms)
      Application.put_all_env(kiln_cms: settings)
      fun.(peer, headers, inspect(kase))

      for {key, _value} <- settings, do: restore(key, Keyword.fetch(before, key))
    end
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:kiln_cms, key, value)
  defp restore(key, :error), do: Application.delete_env(:kiln_cms, key)

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "uca-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp key(attrs) do
    days = &DateTime.add(DateTime.utc_now(), &1, :day)

    attrs =
      Map.merge(%{access: :draft_write, rotatable_until: days.(90)}, attrs)

    {:ok, key} =
      Accounts.mint_api_key(user(:viewer).id, "uca", days.(7), attrs, actor: user(:admin))

    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  test "a bound API key is refused, on the API and at rotation" do
    bound = key(%{allowed_cidrs: @networks})
    unbound = key(%{})

    each_unresolved(fn peer, headers, label ->
      assert peer |> conn_from(headers, bound) |> get(~p"/api/locales") |> response(401), label

      assert peer |> conn_from(headers, bound) |> post("/api/keys/rotate") |> response(401),
             label

      # A key with no networks never asks where it is used from.
      assert peer |> conn_from(headers, unbound) |> get(~p"/api/locales") |> response(200), label
    end)

    # The same proxy naming a listed client admits the key.
    named = [{"x-forwarded-for", "203.0.113.50"}]
    assert @proxy |> conn_from(named, bound) |> get(~p"/api/locales") |> response(200)
    assert @proxy |> conn_from(named, bound) |> post("/api/keys/rotate") |> response(201)
  end

  test "a bound updater credential is refused" do
    bound = token(credential!(%{name: "bound", allowed_cidrs: @networks}))

    each_unresolved(fn peer, headers, label ->
      assert peer |> conn_from(headers, bound) |> get("/api/updater/request") |> response(401),
             label
    end)

    named = [{"x-forwarded-for", "203.0.113.50"}]
    assert @proxy |> conn_from(named, bound) |> get("/api/updater/request") |> response(200)
  end

  # `TRUSTED_PROXIES=none`: the peer is the client, so its own address decides
  # and a header it sends names nobody else.
  test "with TRUSTED_PROXIES=none a bound key and credential are judged on the peer" do
    Application.put_env(:kiln_cms, :trusted_proxies, ["none"])
    key = key(%{allowed_cidrs: ["203.0.113.0/24"]})
    credential = token(credential!(%{name: "direct", allowed_cidrs: ["203.0.113.0/24"]}))

    for name <- ["x-forwarded-for", "forwarded", "x-real-ip"],
        {peer, claimed, api, updater} <- [
          {{198, 51, 100, 77}, "203.0.113.50", 401, 401},
          {{203, 0, 113, 50}, "198.51.100.77", 200, 200}
        ] do
      value = if name == "forwarded", do: "for=" <> claimed, else: claimed
      headers = [{name, value}]
      label = inspect({peer, headers})

      assert peer |> conn_from(headers, key) |> get(~p"/api/locales") |> response(api), label

      assert peer
             |> conn_from(headers, credential)
             |> get("/api/updater/request")
             |> response(updater),
             label
    end
  end

  # The address is a proxy's: blocking it would block the site.
  test "the scanner guard counts nothing" do
    Application.put_env(:kiln_cms, :scanner_blocking, enabled: true, threshold: 1)
    on_exit(fn -> Application.delete_env(:kiln_cms, :scanner_blocking) end)

    for {settings, peer} <- [
          {[trusted_proxies: ["10.9.9.0/24"]], {198, 51, 100, 77}},
          {[client_ip_header: {:header, "fly-client-ip"}], {198, 51, 100, 77}}
        ] do
      Application.put_all_env(kiln_cms: settings)

      conn =
        %{Plug.Test.conn(:get, "/wp-login.php") | remote_ip: peer}
        |> put_req_header("x-forwarded-for", "203.0.113.50")
        |> assign(:current_org, %{id: Accounts.default_org_id()})
        |> ClientIp.call([])

      for _ <- 1..5, do: assert(:ok = ScannerGuard.record_miss(conn, "/wp-login.php"))
    end

    assert %{rows: [[0]]} =
             KilnCMS.Repo.query!(
               "SELECT count(*) FROM throttle_counters WHERE bucket LIKE 'scanner_%'"
             )
  end
end
