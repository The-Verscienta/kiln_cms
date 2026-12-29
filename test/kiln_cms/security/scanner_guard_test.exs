defmodule KilnCMS.Security.ScannerGuardTest do
  @moduledoc """
  Smart 404 blocking (#2253): thresholds, bait paths, expiry and the
  false-positive guards.

  `async: false`: the guard reads its settings from application env, the rule
  cache is one named Cachex instance, and `:trusted_proxies` is global.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.Test.Eventually

  alias KilnCMS.CMS
  alias KilnCMS.CrawlerVerification
  alias KilnCMS.CrawlerVerification.InFlight
  alias KilnCMS.CrawlerVerification.Ranges
  alias KilnCMS.Security
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.IpBlocklist
  alias KilnCMS.Security.ScannerGuard
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.PublicAddress
  alias KilnCMS.Test.StubCrawlerResolver
  alias KilnCMSWeb.Plugs.ClientIp

  @moduletag :capture_log

  @ip {203, 0, 113, 9}
  @ua "curl/8.4"

  setup do
    previous_proxies = Application.get_env(:kiln_cms, :trusted_proxies)
    # Search-engine claims here are settled by DNS answers the tests plant;
    # no range list left by another test may answer first (#2586).
    KilnCMS.CrawlerVerification.Ranges.clear()

    Application.put_env(:kiln_cms, :scanner_blocking,
      enabled: true,
      threshold: 3,
      bait_threshold: 2
    )

    IpBlocklist.clear()

    on_exit(fn ->
      Application.delete_env(:kiln_cms, :scanner_blocking)

      if previous_proxies,
        do: Application.put_env(:kiln_cms, :trusted_proxies, previous_proxies),
        else: Application.delete_env(:kiln_cms, :trusted_proxies)

      IpBlocklist.clear()
    end)

    :ok
  end

  defp org_id, do: KilnCMS.Accounts.default_org_id()

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "sg-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp conn(opts \\ []) do
    org = Keyword.get(opts, :org_id, org_id())

    conn =
      "GET"
      |> Plug.Test.conn(Keyword.get(opts, :path, "/nope"))
      |> Map.put(:remote_ip, Keyword.get(opts, :ip, @ip))
      |> Plug.Conn.put_req_header("user-agent", Keyword.get(opts, :ua, @ua))

    conn = if org, do: Plug.Conn.assign(conn, :current_org, %{id: org}), else: conn
    conn = if user = opts[:user], do: Plug.Conn.assign(conn, :current_user, user), else: conn
    conn = if m = opts[:method], do: %{conn | method: m}, else: conn

    Enum.reduce(Keyword.get(opts, :headers, []), conn, fn {k, v}, c ->
      Plug.Conn.put_req_header(c, k, v)
    end)
  end

  defp miss(times, path \\ "/nope", opts \\ []) do
    for _ <- 1..times do
      assert :ok = ScannerGuard.record_miss(conn(opts), path)
    end

    :ok
  end

  defp rules(tenant \\ org_id()), do: CMS.list_ip_block_rules!(actor: admin(), tenant: tenant)

  defp events(tenant \\ org_id()) do
    Security.list_events!(%{type: :ip_auto_blocked}, actor: admin(), tenant: tenant)
  end

  defp claim_rows, do: bucket_rows("scanner_404_claim")
  defp miss_rows, do: bucket_rows("scanner_404")

  defp bucket_rows(bucket) do
    %{rows: [[n]]} =
      KilnCMS.Repo.query!("SELECT count(*) FROM throttle_counters WHERE bucket = $1", [bucket])

    n
  end

  # Fresh, with no first sighting before or after the test (#2852).
  defp listed_out(ip \\ PublicAddress.v4()) do
    CrawlerVerification.forget_listing(ip)
    on_exit(fn -> CrawlerVerification.forget_listing(ip) end)
    fresh_ip(ip)
  end

  defp counter_rows do
    %{rows: [[n]]} =
      KilnCMS.Repo.query!("SELECT count(*) FROM throttle_counters WHERE bucket LIKE 'scanner_%'")

    n
  end

  # Forgets every resolver-health signal, then has one lookup answered, so
  # `CrawlerVerification.resolver_failing?/0` is false: the resolver works.
  defp healthy_resolver do
    CrawlerVerification.reset_health()
    on_exit(&CrawlerVerification.reset_health/0)

    answered = KilnCMS.Test.PublicAddress.v4()
    CrawlerVerification.forget(answered)
    on_exit(fn -> CrawlerVerification.forget(answered) end)

    eventually(fn ->
      CrawlerVerification.check(:google, answered) == {:unverified, :failed}
    end)

    refute CrawlerVerification.resolver_failing?()
  end

  # Fresh IPv6 addresses in one /64 no other test has used: no cached result,
  # no planted answer, no mark, before or after the test.
  defp in_one_64(count) do
    {a, b, c, d, _, _, _, _} = PublicAddress.v6()
    for k <- 1..count, do: fresh_v6({a, b, c, d, 0x1000 + k, 0, 0, 1})
  end

  defp fresh_v6(ip) do
    CrawlerVerification.forget_network(ip)
    on_exit(fn -> CrawlerVerification.forget_network(ip) end)
    fresh_ip(ip)
  end

  # Fresh in the verifier's result cache and the DNS stub (either family).
  defp fresh_ip(ip) do
    CrawlerVerification.forget(ip)
    StubCrawlerResolver.reset(ip)

    on_exit(fn ->
      CrawlerVerification.forget(ip)
      StubCrawlerResolver.reset(ip)
    end)

    ip
  end

  defp slash_64(ip) do
    {:ok, cidr} = Cidr.parse("#{:inet.ntoa(ip)}/64")
    Cidr.format(cidr)
  end

  # Network lookup caps for this test; the describe's setup restores the entry.
  defp put_prefix_caps(caps) do
    config = Application.get_env(:kiln_cms, CrawlerVerification, [])

    Application.put_env(
      :kiln_cms,
      CrawlerVerification,
      Keyword.put(config, :prefix_lookups_per_minute, caps)
    )
  end

  # Starts `ip`'s lookup and holds it on its PTR query, so the claim stays
  # pending and its lookup writes no mark of its own.
  defp block_lookup(ip) do
    StubCrawlerResolver.put_ptr(ip, {:block, self()})
    assert CrawlerVerification.check(:google, ip) == {:unverified, :pending}
    assert_receive {StubCrawlerResolver, :blocked, resolver, _callers, :ptr, ^ip}, 2_000
    on_exit(fn -> StubCrawlerResolver.release(resolver) end)
    resolver
  end

  # Plants a PTR answer naming `template` (its `N` made unique) whose forward
  # query times out. Unless `pending?: false`, also runs the lookup and waits
  # until `engine`'s claim is a forward error (#2588, #3451).
  defp forward_error(engine, ip, template, opts \\ []) do
    host = String.replace(template, "N", "#{System.unique_integer([:positive])}")
    StubCrawlerResolver.put_ptr(ip, [host])
    StubCrawlerResolver.put_addresses(host, {:error, :timeout})
    on_exit(fn -> StubCrawlerResolver.reset(ip) end)

    if Keyword.get(opts, :pending?, true) do
      eventually(fn ->
        CrawlerVerification.check(engine, ip) == {:unverified, :forward_error}
      end)

      # The result is readable before the lookup has recorded that the
      # resolver answered (#2840); its claim is released last.
      eventually(fn -> not InFlight.in_flight?(ip) end)
    end

    host
  end

  # No lookup has answered, and the canary gets no answer either.
  defp failing_resolver do
    CrawlerVerification.reset_health()
    on_exit(&CrawlerVerification.reset_health/0)
    canary = PublicAddress.v4()
    StubCrawlerResolver.put_ptr(canary, {:error, :timeout})
    on_exit(fn -> StubCrawlerResolver.reset(canary) end)
    config = Application.get_env(:kiln_cms, CrawlerVerification, [])

    Application.put_env(
      :kiln_cms,
      CrawlerVerification,
      Keyword.put(config, :canary_address, canary)
    )

    eventually(fn -> CrawlerVerification.resolver_failing?() end)
  end

  describe "thresholds" do
    test "the miss after the threshold blocks the address for the block window" do
      miss(3)
      assert rules() == []
      assert events() == []

      miss(1)
      assert [rule] = rules()
      # Written by the guard's own actor, so its refusals raise no alert (#2810).
      assert rule.source == :scanner_guard
      assert rule.cidr == "203.0.113.9/32"
      assert rule.note == ScannerGuard.note()

      seconds = DateTime.diff(rule.expires_at, DateTime.utc_now())
      assert seconds in 3_500..3_601
      assert IpBlocklist.blocked?(org_id(), @ip)
    end

    test "a window rollover forgets earlier misses" do
      miss(3)
      KilnCMS.Repo.query!("UPDATE throttle_counters SET window_index = window_index - 1")
      miss(1)

      assert rules() == []
    end

    test "a path is not needed to be distinct and a trailing slash does not hide a bait path" do
      miss(2, "/wp-login.php/")
      assert rules() == []
      miss(1, "/WP-LOGIN.PHP")
      assert [_] = rules()
    end
  end

  describe "bait paths" do
    test "trip at the bait threshold, well below the miss threshold" do
      miss(2, "/wp-login.php")
      assert rules() == []
      miss(1, "/wp-login.php")

      assert [_] = rules()
      assert [event] = events()
      assert event.metadata["reason"] == "bait_path"
    end

    test "a directory under a bait path counts, a lookalike does not" do
      miss(3, "/.git/config")
      assert [_] = rules()
    end

    test "ordinary missing pages do not trip the bait threshold" do
      miss(2, "/old-post")
      assert rules() == []
      miss(1, "/wp-login-help")
      assert rules() == []
    end
  end

  describe "expiry" do
    test "an expired block stops matching and a fresh trip blocks again" do
      miss(4)
      assert [first] = rules()

      KilnCMS.Repo.query!(
        "UPDATE ip_block_rules SET expires_at = now() - interval '1 minute' WHERE id = $1",
        [Ecto.UUID.dump!(first.id)]
      )

      IpBlocklist.clear()
      refute IpBlocklist.blocked?(org_id(), @ip)

      # The next block window: the trip claim is per window.
      KilnCMS.Repo.query!("DELETE FROM throttle_counters WHERE bucket = 'scanner_trip'")
      miss(1)

      assert [second] = rules()
      refute second.id == first.id
      assert DateTime.compare(second.expires_at, DateTime.utc_now()) == :gt
      assert IpBlocklist.blocked?(org_id(), @ip)
      assert length(events()) == 2
    end
  end

  describe "false-positive guards" do
    test "off by default: nothing is counted or written" do
      Application.delete_env(:kiln_cms, :scanner_blocking)
      refute ScannerGuard.enabled?()

      miss(10)
      miss(5, "/wp-login.php")

      assert counter_rows() == 0
      assert rules() == []
    end

    test "loopback, private, unique-local and CGNAT addresses are never counted" do
      for ip <- [
            {127, 0, 0, 1},
            {10, 0, 0, 5},
            {172, 20, 1, 1},
            {192, 168, 1, 1},
            {169, 254, 1, 1},
            {100, 64, 1, 1},
            {0xFD00, 0, 0, 0, 0, 0, 0, 1},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 1}
          ] do
        miss(10, "/wp-login.php", ip: ip)
      end

      assert counter_rows() == 0
      assert rules() == []
    end

    test "a signed-in visitor is not counted" do
      miss(10, "/wp-login.php", user: %{id: "u"})
      assert counter_rows() == 0
    end

    test "a same-origin or direct fetch with no other Sec-Fetch header still counts" do
      miss(4, "/nope", headers: [{"sec-fetch-site", "same-origin"}])
      assert [_] = rules()
    end

    test "only GET and HEAD are counted" do
      miss(10, "/wp-login.php", method: "POST")
      assert counter_rows() == 0

      miss(4, "/nope", method: "HEAD")
      assert [_] = rules()
    end

    test "a trusted proxy range is never counted" do
      Application.put_env(:kiln_cms, :trusted_proxies, ["203.0.113.0/24"])
      miss(10, "/wp-login.php")
      assert counter_rows() == 0
    end

    test "a forwarding header with no trusted proxy configured is never counted" do
      Application.put_env(:kiln_cms, :trusted_proxies, [])
      miss(10, "/wp-login.php", headers: [{"x-forwarded-for", "198.51.100.7"}])
      assert counter_rows() == 0
    end

    # Through the plug, as a request arrives: the guard reads what it recorded.
    defp forwarded_miss(times, path, opts \\ []) do
      headers = [{"x-forwarded-for", "198.51.100.7"}, {"forwarded", "for=198.51.100.7"}]
      conn = conn(Keyword.put_new(opts, :headers, headers))
      for _ <- 1..times, do: ScannerGuard.record_miss(ClientIp.call(conn, []), path)
      :ok
    end

    test "with TRUSTED_PROXIES=none a forwarded miss counts against the address that connected" do
      Application.put_env(:kiln_cms, :trusted_proxies, ["none"])

      forwarded_miss(3, "/nope")
      assert rules() == []

      forwarded_miss(1, "/nope")
      assert [%{cidr: "203.0.113.9/32"}] = rules()
      assert [%{metadata: %{"reason" => "miss_threshold"}, ip: "203.0.113.9"}] = events()
    end

    test "with TRUSTED_PROXIES=none a forwarded bait hit counts too" do
      Application.put_env(:kiln_cms, :trusted_proxies, ["none"])

      forwarded_miss(2, "/wp-login.php")
      assert rules() == []

      forwarded_miss(1, "/wp-login.php")
      assert [%{cidr: "203.0.113.9/32"}] = rules()
      assert [%{metadata: %{"reason" => "bait_path"}}] = events()
    end

    test "with TRUSTED_PROXIES unset a forwarded miss is not counted, bait or not" do
      for unset <- [
            &Application.delete_env(:kiln_cms, &1),
            &Application.put_env(:kiln_cms, &1, [])
          ] do
        unset.(:trusted_proxies)
        forwarded_miss(10, "/nope")
        forwarded_miss(10, "/wp-login.php")
      end

      assert counter_rows() == 0
    end

    test "TRUSTED_PROXIES=none never gets a private address blocked" do
      Application.put_env(:kiln_cms, :trusted_proxies, ["none"])

      for ip <- [{127, 0, 0, 1}, {10, 1, 2, 3}, {100, 64, 0, 1}],
          do: forwarded_miss(10, "/wp-login.php", ip: ip)

      assert counter_rows() == 0
    end

    test "TRUSTED_PROXIES=none beside an address, or a refused CLIENT_IP_HEADER, counts nothing" do
      previous = Application.fetch_env(:kiln_cms, :client_ip_header)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, :client_ip_header, value)
          :error -> Application.delete_env(:kiln_cms, :client_ip_header)
        end
      end)

      Application.put_env(:kiln_cms, :trusted_proxies, ["none", "10.0.0.0/8"])
      forwarded_miss(10, "/wp-login.php")

      Application.put_env(:kiln_cms, :trusted_proxies, ["none"])
      Application.put_env(:kiln_cms, :client_ip_header, {:refused, "fly-client-ip", "not Fly"})
      forwarded_miss(10, "/wp-login.php")

      assert counter_rows() == 0
    end

    test "an address the list already blocks is not counted further" do
      CMS.create_ip_block_rule!(%{cidr: "203.0.113.9", confirm_self_block: true},
        actor: admin(),
        tenant: org_id()
      )

      IpBlocklist.clear()
      miss(10)
      assert counter_rows() == 0
    end

    test "a request with no resolved site is not counted" do
      miss(10, "/nope", org_id: nil)
      assert counter_rows() == 0
    end

    test "an address that signed in here recently is not blocked, an old sign-in does not protect it" do
      Ash.Seed.seed!(Security.Event, %{
        org_id: org_id(),
        type: :sign_in,
        ip: "203.0.113.9",
        inserted_at: DateTime.add(DateTime.utc_now(), -3_600, :second)
      })

      miss(4)
      assert rules() == []
      assert events() == []

      KilnCMS.Repo.query!("DELETE FROM throttle_counters WHERE bucket = 'scanner_trip'")
      KilnCMS.Repo.query!("DELETE FROM security_events")

      Ash.Seed.seed!(Security.Event, %{
        org_id: org_id(),
        type: :sign_in,
        ip: "203.0.113.9",
        inserted_at: DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)
      })

      miss(1)
      assert [_] = rules()
    end
  end

  # Fetch Metadata is a client claim: it sizes an allowance for ordinary
  # misses and never stops a bait hit counting.
  describe "browser Fetch Metadata" do
    @browser_ua "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 " <>
                  "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"
    @navigate [{"sec-fetch-mode", "navigate"}]
    @googlebot "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
    @duckduckbot "DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)"

    for {label, headers, ua} <- [
          {"Sec-Fetch-Mode: navigate", [{"sec-fetch-mode", "navigate"}], "curl/8.4"},
          {"Sec-Fetch-Dest: document", [{"sec-fetch-dest", "document"}], "curl/8.4"},
          {"an unknown Sec-Fetch-Dest value", [{"sec-fetch-dest", "x"}], "curl/8.4"},
          {"a full same-origin browser header set",
           [
             {"sec-fetch-mode", "navigate"},
             {"sec-fetch-dest", "document"},
             {"sec-fetch-site", "same-origin"},
             {"sec-fetch-user", "?1"}
           ], @browser_ua}
        ] do
      test "bait hits count as bait with #{label}" do
        ip = PublicAddress.v4()
        opts = [ip: ip, headers: unquote(Macro.escape(headers)), ua: unquote(ua)]

        miss(2, "/wp-login.php", opts)
        assert rules() == []

        miss(1, "/wp-login.php", opts)
        assert [rule] = rules()
        assert rule.cidr == "#{:inet.ntoa(ip)}/32"
        assert [event] = events()
        assert event.metadata["reason"] == "bait_path"
        assert event.metadata["fetch_metadata"] == true
      end
    end

    # threshold 3: hits 1-3 fill the allowance, 4-6 charge the miss counter
    # up to the threshold, the 7th crosses it. The bait counter is not charged.
    for {label, headers, ua} <- [
          {"Sec-Fetch-Site: cross-site", [{"sec-fetch-site", "cross-site"}], "curl/8.4"},
          {"Sec-Fetch-Site: same-site", [{"sec-fetch-site", "same-site"}], "curl/8.4"},
          {"mixed-case values",
           [{"sec-fetch-site", "Cross-Site"}, {"sec-fetch-mode", "NAVIGATE"}], "curl/8.4"},
          {"a full cross-site browser header set",
           [
             {"sec-fetch-mode", "navigate"},
             {"sec-fetch-dest", "image"},
             {"sec-fetch-site", "cross-site"}
           ], @browser_ua}
        ] do
      test "bait hits with #{label} count as ordinary browser misses" do
        ip = PublicAddress.v4()
        opts = [ip: ip, headers: unquote(Macro.escape(headers)), ua: unquote(ua)]

        miss(6, "/wp-login.php", opts)
        assert rules() == []
        assert bucket_rows("scanner_bait") == 0

        miss(1, "/wp-login.php", opts)
        assert [rule] = rules()
        assert rule.cidr == "#{:inet.ntoa(ip)}/32"
        assert [event] = events()
        assert event.metadata["reason"] == "miss_threshold"
        assert event.metadata["fetch_metadata"] == true
      end
    end

    test "a HEAD bait hit with browser headers counts" do
      miss(3, "/.env", method: "HEAD", headers: @navigate)
      assert [_] = rules()
    end

    test "bait hits rotating through one IPv6 /64 trip as one client" do
      ips = in_one_64(3)
      for ip <- ips, do: miss(1, "/wp-login.php", ip: ip, headers: @navigate)

      assert [rule] = rules()
      assert rule.cidr == slash_64(hd(ips))
    end

    # threshold 3: misses 1-3 fill the allowance, 4-6 charge the miss counter
    # up to the threshold, the 7th crosses it.
    test "ordinary misses get an allowance of the threshold, then count" do
      miss(6, "/nope", headers: @navigate)
      assert rules() == []
      assert claim_rows() > 0

      miss(1, "/nope", headers: @navigate)
      assert [_] = rules()
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
      assert event.metadata["fetch_metadata"] == true
    end

    test "a visitor with fewer browser misses than the threshold is never blocked" do
      miss(3, "/old-post", headers: @navigate)
      assert rules() == []
      assert miss_rows() == 0
    end

    test "plain misses and browser misses sum once the allowance is full" do
      miss(3, "/nope")
      miss(3, "/nope", headers: @navigate)
      assert rules() == []

      miss(1, "/nope", headers: @navigate)
      assert [_] = rules()
    end

    test "a /wp-includes miss is an ordinary miss, not a bait hit" do
      miss(3, "/wp-includes/js/jquery/jquery.min.js", headers: [{"sec-fetch-dest", "script"}])
      miss(3, "/wp-includes/css/dist/block-library/style.min.css")

      assert rules() == []
      assert bucket_rows("scanner_bait") == 0
    end

    test "a recent sign-in from the address still prevents the block" do
      Ash.Seed.seed!(Security.Event, %{
        org_id: org_id(),
        type: :sign_in,
        ip: "203.0.113.9",
        inserted_at: DateTime.add(DateTime.utc_now(), -3_600, :second)
      })

      miss(3, "/wp-login.php", headers: @navigate)
      assert rules() == []
    end

    test "a crawler claim and browser headers share one allowance in a /64" do
      ips = in_one_64(7)
      {first_six, [seventh]} = Enum.split(ips, 6)

      for {ip, k} <- Enum.with_index(first_six, 1) do
        if rem(k, 2) == 1,
          do: miss(1, "/gone", ua: @duckduckbot, ip: ip),
          else: miss(1, "/gone", ip: ip, headers: @navigate)

        assert rules() == [], "blocked after #{k} misses"
      end

      miss(1, "/gone", ip: seventh, headers: @navigate)
      assert [rule] = rules()
      assert rule.cidr == slash_64(seventh)
    end

    test "a claim DNS proved false gets no allowance for its headers" do
      ip = fresh_ip(PublicAddress.v4())
      CrawlerVerification.put_result(:google, ip, {:rejected, :wrong_domain})

      miss(3, "/gone", ua: @googlebot, ip: ip, headers: @navigate)
      assert rules() == []
      assert claim_rows() == 0
      assert miss_rows() == 1

      miss(1, "/gone", ua: @googlebot, ip: ip, headers: @navigate)
      assert [_] = rules()
    end

    test "a verified claim with browser headers stays exempt from misses, not from bait" do
      ip = fresh_ip(PublicAddress.v4())
      CrawlerVerification.put_result(:google, ip, :verified)

      miss(10, "/gone", ua: @googlebot, ip: ip, headers: @navigate)
      assert rules() == []
      assert claim_rows() == 0

      miss(3, "/wp-login.php", ua: @googlebot, ip: ip, headers: @navigate)
      assert [_] = rules()
    end

    test "with verification off, a request naming no engine gets the allowance only with headers" do
      previous = Application.get_env(:kiln_cms, CrawlerVerification)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, CrawlerVerification, previous),
          else: Application.delete_env(:kiln_cms, CrawlerVerification)
      end)

      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.put(previous || [], :enabled, false)
      )

      browser = PublicAddress.v4()
      miss(6, "/gone", ip: browser, headers: @navigate)
      assert rules() == []
      miss(1, "/gone", ip: browser, headers: @navigate)
      assert [_] = rules()

      plain = PublicAddress.v4()
      miss(4, "/gone", ip: plain)
      assert length(rules()) == 2
    end

    test "a trip from a request with no Fetch Metadata does not carry the key" do
      miss(4)
      assert [event] = events()
      refute Map.has_key?(event.metadata, "fetch_metadata")
    end
  end

  describe "search-engine claims (#2254)" do
    @googlebot "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"

    # Each test gets an address of its own (results are cached per address)
    # and a rate-limit scope of its own (lookup budgets are per network, and
    # every address here is in 66.249/16).
    setup do
      previous = Application.get_env(:kiln_cms, CrawlerVerification)

      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.put(previous || [], :rate_scope, "sg-cv-#{System.unique_integer([:positive])}")
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, CrawlerVerification, previous),
          else: Application.delete_env(:kiln_cms, CrawlerVerification)
      end)

      ip = KilnCMS.Test.PublicAddress.v4()
      CrawlerVerification.forget(ip)
      StubCrawlerResolver.reset(ip)
      on_exit(fn -> CrawlerVerification.forget(ip) end)

      %{ip: ip}
    end

    test "a verified claim is exempt from the miss threshold, not from bait paths", %{ip: ip} do
      CrawlerVerification.put_result(:google, ip, :verified)

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      miss(3, "/wp-login.php", ua: @googlebot, ip: ip)
      assert [_] = rules()
    end

    test "a claim whose lookup has not finished is exempt", %{ip: ip} do
      StubCrawlerResolver.put_ptr(ip, {:block, self()})

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      # One lookup, still waiting on DNS, for all ten misses.
      assert_receive {StubCrawlerResolver, :blocked, resolver, _callers, :ptr, ^ip}
      assert StubCrawlerResolver.calls(:ptr, ip) == 1
      StubCrawlerResolver.release(resolver)
    end

    @duckduckbot "DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)"

    test "DuckDuckBot inside its fresh published list is exempt (#2586)", %{ip: ip} do
      on_exit(&KilnCMS.CrawlerVerification.Ranges.clear/0)
      {a, b, c, _} = ip
      KilnCMS.CrawlerVerification.Ranges.put_fixture(:duckduckgo, ["#{a}.#{b}.#{c}.0/24"])

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
    end

    # #3503: with no list the claim goes to the claim tally, per address.
    test "DuckDuckBot with no fresh list is tallied and blocked on miss 2N + 1", %{ip: ip} do
      KilnCMS.CrawlerVerification.Ranges.clear()

      miss(6, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
    end

    test "a claim DNS proved false is counted like any other client", %{ip: ip} do
      CrawlerVerification.put_result(:google, ip, {:rejected, :wrong_domain})

      miss(3, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @googlebot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    # #2588: a scanner on an address whose reverse zone never answers must not
    # keep the exemption while this node's resolver answers everyone else.
    test "a silent reverse zone is counted while the resolver answers other lookups",
         %{ip: ip} do
      CrawlerVerification.put_result(:google, ip, {:error, :timeout})
      healthy_resolver()

      miss(3, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @googlebot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    # #2588: the PTR answered with a name in Google's own zone and only the
    # forward query for it went unanswered. A scanner cannot silence Google's
    # zone, so a real crawler keeps its exemption even while the resolver
    # answers everyone else.
    test "a forward query unanswered in the engine's own zone keeps the exemption",
         %{ip: ip} do
      host = "crawl-#{System.unique_integer([:positive])}.googlebot.com"
      StubCrawlerResolver.put_ptr(ip, [host])
      StubCrawlerResolver.put_addresses(host, {:error, :timeout})
      on_exit(fn -> StubCrawlerResolver.reset(ip) end)

      eventually(fn ->
        CrawlerVerification.check(:google, ip) == {:unverified, :forward_error}
      end)

      healthy_resolver()

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
    end

    # A scanner's own reverse zone can answer with a googlebot.com name late
    # enough that the forward query runs out of time. That failure is the
    # scanner's doing, so it counts while the resolver answers others.
    test "a forward query starved by a slow PTR answer gets no forward-error exemption",
         %{ip: ip} do
      # The describe's setup restores the whole entry on exit.
      config = Application.get_env(:kiln_cms, CrawlerVerification)

      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.merge(config, deadline_ms: 1_200, query_timeout_ms: 1_000)
      )

      host = "crawl-#{System.unique_integer([:positive])}.googlebot.com"
      StubCrawlerResolver.put_ptr(ip, {:block, self(), [host]})
      StubCrawlerResolver.put_addresses(host, {:error, :timeout})
      on_exit(fn -> StubCrawlerResolver.reset(ip) end)

      assert CrawlerVerification.check(:google, ip) == {:unverified, :pending}
      assert_receive {StubCrawlerResolver, :blocked, resolver, _callers, :ptr, ^ip}, 2_000
      Process.sleep(300)
      StubCrawlerResolver.release(resolver)

      eventually(fn -> CrawlerVerification.check(:google, ip) == {:unverified, :error} end)
      healthy_resolver()

      miss(3, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @googlebot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    # #3451: only the host names each vendor documents for its crawlers keep
    # the forward-error exemption. Any other name under the broad suffix can
    # be delegated to anyone and left lame, so its silence counts while the
    # resolver answers others.
    for {engine, ua, lame, crawl} <- [
          {:yandex, "Mozilla/5.0 (compatible; YandexBot/3.0; +http://yandex.com/bots)",
           "lame-N.yandex.net", "N.spider.yandex.com"},
          {:baidu,
           "Mozilla/5.0 (compatible; Baiduspider/2.0; +http://www.baidu.com/search/spider.html)",
           "x-N.baidu.com", "baiduspider-N.crawl.baidu.com"},
          {:seznam,
           "Mozilla/5.0 (compatible; SeznamBot/4.0; +https://o-seznam.cz/napoveda/vyhledavani/en/seznambot-crawler/)",
           "mail-N.seznam.cz", "fulltextrobot-N.seznam.cz"}
        ] do
      test "#{engine}: a forward error for #{lame} is counted while the resolver answers",
           %{ip: ip} do
        forward_error(unquote(engine), ip, unquote(lame))
        healthy_resolver()

        miss(3, "/gone", ua: unquote(ua), ip: ip)
        assert rules() == []
        miss(1, "/gone", ua: unquote(ua), ip: ip)
        assert [event] = events()
        assert event.metadata["reason"] == "miss_threshold"
      end

      test "#{engine}: a forward error for #{crawl} keeps the exemption", %{ip: ip} do
        forward_error(unquote(engine), ip, unquote(crawl))
        healthy_resolver()

        miss(10, "/gone", ua: unquote(ua), ip: ip)
        assert rules() == []
      end
    end

    @yandexbot "Mozilla/5.0 (compatible; YandexBot/3.0; +http://yandex.com/bots)"

    # Read as `:error`: exempt only while this node's own resolver fails. In
    # an outage of the vendor's zone alone the canary is answered, and it counts.
    # `failing_resolver/0` clears the health state, as if the lookup's own PTR
    # answer had aged out of the health window.
    test "a forward error for a name that is not a crawl host is exempt while the resolver " <>
           "fails, once its own PTR answer has aged out",
         %{ip: ip} do
      forward_error(:yandex, ip, "lame-N.yandex.net")
      failing_resolver()

      miss(10, "/gone", ua: @yandexbot, ip: ip)
      assert rules() == []
    end

    # #2840: that lookup's PTR query was answered, so the resolver answers.
    test "a forward error for a name that is not a crawl host counts at once, " <>
           "though the canary had found the resolver failing",
         %{ip: ip} do
      failing_resolver()
      forward_error(:yandex, ip, "lame-N.yandex.net")

      miss(3, "/gone", ua: @yandexbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @yandexbot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "bait paths count for a forward error in a documented crawl host", %{ip: ip} do
      forward_error(:yandex, ip, "N.spider.yandex.com")
      healthy_resolver()

      miss(2, "/wp-login.php", ua: @yandexbot, ip: ip)
      assert rules() == []
      miss(1, "/wp-login.php", ua: @yandexbot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "bait_path"
    end

    test "a PTR outside the engine's domain gets no forward-error exemption", %{ip: ip} do
      host = "crawl-#{System.unique_integer([:positive])}.example.net"
      StubCrawlerResolver.put_ptr(ip, [host])
      StubCrawlerResolver.put_addresses(host, {:error, :timeout})
      on_exit(fn -> StubCrawlerResolver.reset(ip) end)

      eventually(fn -> CrawlerVerification.check(:google, ip) == {:unverified, :failed} end)
      healthy_resolver()

      miss(3, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @googlebot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "a resolver error keeps the exemption while the resolver itself is failing",
         %{ip: ip} do
      CrawlerVerification.reset_health()
      on_exit(&CrawlerVerification.reset_health/0)
      CrawlerVerification.put_result(:google, ip, {:error, :timeout})

      # No lookup has answered, and the canary gets no answer either.
      canary = KilnCMS.Test.PublicAddress.v4()
      StubCrawlerResolver.put_ptr(canary, {:error, :timeout})
      on_exit(fn -> StubCrawlerResolver.reset(canary) end)
      previous = Application.get_env(:kiln_cms, CrawlerVerification, [])

      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.put(previous, :canary_address, canary)
      )

      eventually(fn -> CrawlerVerification.resolver_failing?() end)

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
    end

    test "with verification off, the engine's name is enough, and nothing is looked up",
         %{ip: ip} do
      previous = Application.get_env(:kiln_cms, CrawlerVerification, [])
      Application.put_env(:kiln_cms, CrawlerVerification, Keyword.put(previous, :enabled, false))

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      assert StubCrawlerResolver.calls(:ptr, ip) == 0

      miss(3, "/wp-login.php", ua: @googlebot, ip: ip)
      assert [_] = rules()
    end

    # The engines #2468 added: with verification off the rate limiter gives
    # them the search-engine ceiling, so the 404 guard must agree.
    for ua <- [
          "Mozilla/5.0 (compatible; Storebot-Google/1.0; +http://www.google.com/storebot.html)",
          "Mozilla/5.0 (compatible; SeznamBot/4.0; +https://o-seznam.cz/napoveda/vyhledavani/en/seznambot-crawler/)",
          "Mozilla/5.0 (compatible; MojeekBot/0.11; +https://www.mojeek.com/bot.html)"
        ] do
      test "with verification off, #{ua |> String.split(["; ", "/"]) |> Enum.at(2)} is exempt too",
           %{ip: ip} do
        previous = Application.get_env(:kiln_cms, CrawlerVerification, [])

        Application.put_env(
          :kiln_cms,
          CrawlerVerification,
          Keyword.put(previous, :enabled, false)
        )

        miss(10, "/gone", ua: unquote(ua), ip: ip)
        assert rules() == []
      end
    end

    test "with verification off, a planted failure is not read", %{ip: ip} do
      CrawlerVerification.put_result(:google, ip, {:rejected, :no_ptr})
      previous = Application.get_env(:kiln_cms, CrawlerVerification, [])
      Application.put_env(:kiln_cms, CrawlerVerification, Keyword.put(previous, :enabled, false))

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
    end

    for ua <- [
          "facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)",
          "Twitterbot/1.0",
          "LinkedInBot/1.0 (compatible; Mozilla/5.0; Apache-HttpClient +http://www.linkedin.com)",
          "Mozilla/5.0 (compatible; Yahoo! Slurp; http://help.yahoo.com/help/us/ysearch/slurp)"
        ] do
      test "#{ua |> String.split(["/", " "]) |> hd()} is not exempt", %{ip: ip} do
        miss(4, "/gone", ua: unquote(ua), ip: ip)
        assert [_] = rules()
        assert StubCrawlerResolver.calls(:ptr, ip) == 0
      end
    end

    test "a link-preview fetcher is not exempt with verification off either", %{ip: ip} do
      previous = Application.get_env(:kiln_cms, CrawlerVerification, [])
      Application.put_env(:kiln_cms, CrawlerVerification, Keyword.put(previous, :enabled, false))

      miss(4, "/gone", ua: "facebookexternalhit/1.1", ip: ip)
      assert [_] = rules()
    end
  end

  # #2838: the guard counts an IPv6 client as its /64, so a claim nothing has
  # proven either way loses the exemption once another address in that /64
  # failed its own lookup.
  describe "a marked IPv6 /64 (#2838)" do
    @googlebot "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"
    @duckduckbot "DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)"
    @yandexbot "Mozilla/5.0 (compatible; YandexBot/3.0; +http://yandex.com/bots)"

    setup do
      previous = Application.get_env(:kiln_cms, CrawlerVerification)

      # A rate scope of the describe's own, and an hour-long window so the cap
      # tests never see their budget reset by crossing a minute boundary.
      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.merge(previous || [],
          rate_scope: "sg-net-#{System.unique_integer([:positive])}",
          rate_window_ms: :timer.hours(1)
        )
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, CrawlerVerification, previous),
          else: Application.delete_env(:kiln_cms, CrawlerVerification)
      end)

      :ok
    end

    test "a spoofer rotating through its /64 is counted once one of its lookups fails" do
      [first | rest] = in_one_64(5)

      miss(1, "/gone", ua: @googlebot, ip: first)
      assert counter_rows() == 0
      eventually(fn -> CrawlerVerification.network_flagged?(first) end)

      # Each a new address whose lookup is still running, so each claim is
      # pending, and each is counted.
      for ip <- rest do
        block_lookup(ip)
        miss(1, "/gone", ua: @googlebot, ip: ip)
      end

      assert [rule] = rules()
      assert rule.cidr == slash_64(first)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "an attacker spending the /48 and /32 lookup caps from other /64s never marks " <>
           "a real crawler's /64" do
      put_prefix_caps(inet6: [{64, 30}, {48, 2}, {32, 3}])
      n = rem(System.unique_integer([:positive]), 0xFFF0)
      [x1, x2, x3] = for k <- 0..2, do: fresh_v6({0x2001, 0x4860, 0x4900, n + k, 0, 0, 0, 1})
      [y1, y2] = for k <- 0..1, do: fresh_v6({0x2001, 0x4860, 0x4901, n + k, 0, 0, 0, 1})

      # Three /64s of the attacker's: two in one /48, a third in another /48
      # of the same /32. Each lookup fails and marks its own /64.
      for ip <- [x1, x2, y1] do
        miss(1, "/gone", ua: @googlebot, ip: ip)
        eventually(fn -> CrawlerVerification.network_flagged?(ip) end)
      end

      # A real crawler in a third /64 of each: DNS would verify it, but the
      # /48's cap (x3) or the /32's (y2) turns its lookup away.
      for ip <- [x3, y2] do
        host = "crawl-#{System.unique_integer([:positive])}.googlebot.com"
        StubCrawlerResolver.put_ptr(ip, [host])
        StubCrawlerResolver.put_addresses(host, [ip])

        miss(10, "/gone", ua: @googlebot, ip: ip)
        assert CrawlerVerification.check(:google, ip) == {:unverified, :skipped}
        assert StubCrawlerResolver.calls(:ptr, ip) == 0
        refute CrawlerVerification.network_flagged?(ip)
      end

      assert rules() == []
    end

    test "a real crawler's verified addresses stay exempt in a marked /64; bait still counts" do
      ips = in_one_64(3)
      for ip <- ips, do: CrawlerVerification.put_result(:google, ip, :verified)

      for ip <- ips, do: miss(4, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      CrawlerVerification.put_network_mark(hd(ips), :failed)
      assert CrawlerVerification.network_flagged?(hd(ips))

      for ip <- ips, do: miss(4, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      miss(3, "/wp-login.php", ua: @googlebot, ip: hd(ips))
      assert [event] = events()
      assert event.metadata["reason"] == "bait_path"
    end

    test "a real crawler's first misses from an unmarked /64 stay exempt while its lookups run" do
      ips = in_one_64(3)
      host = "crawl-#{System.unique_integer([:positive])}.googlebot.com"
      StubCrawlerResolver.put_addresses(host, ips)
      for ip <- ips, do: StubCrawlerResolver.put_ptr(ip, {:block, self(), [host]})

      for ip <- ips, do: miss(4, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      resolvers =
        for ip <- ips do
          assert_receive {StubCrawlerResolver, :blocked, resolver, _callers, :ptr, ^ip}, 2_000
          resolver
        end

      Enum.each(resolvers, &StubCrawlerResolver.release/1)

      for ip <- ips do
        eventually(fn -> CrawlerVerification.check(:google, ip) == :verified end)
      end

      refute CrawlerVerification.network_flagged?(hd(ips))
      for ip <- ips, do: miss(4, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
    end

    test "a silent mark counts a pending claim while the resolver answers others" do
      [marked, ip] = in_one_64(2)
      CrawlerVerification.put_network_mark(marked, :silent)
      healthy_resolver()
      resolver = block_lookup(ip)

      miss(3, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @googlebot, ip: ip)
      assert [_rule] = rules()

      StubCrawlerResolver.release(resolver)
    end

    test "a silent mark is not read while the resolver itself is failing" do
      [marked, ip] = in_one_64(2)
      CrawlerVerification.put_network_mark(marked, :silent)
      failing_resolver()
      resolver = block_lookup(ip)

      miss(10, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []

      StubCrawlerResolver.release(resolver)
    end

    test "a resolver error counts in a failed /64 even while the resolver is failing" do
      [marked, ip] = in_one_64(2)
      CrawlerVerification.put_network_mark(marked, :failed)
      CrawlerVerification.put_result(:google, ip, {:error, :timeout})
      failing_resolver()

      miss(4, "/gone", ua: @googlebot, ip: ip)
      assert [_rule] = rules()
    end

    # Unmarked, the claim goes to the claim tally (#3450); marked, every miss
    # counts at once, tally or not.
    test "a DuckDuckBot claim nothing can check counts at once in a marked /64" do
      [marked, ip] = in_one_64(2)
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert claim_rows() == 1
      assert miss_rows() == 0

      CrawlerVerification.put_network_mark(marked, :failed)
      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == slash_64(ip)
    end

    test "IPv4 is unchanged: rotating or skipped claims in one /24 keep the exemption" do
      {_, _, c, _} = PublicAddress.v4_own_24()
      ips = for d <- 1..10, do: fresh_ip({66, 248, c, d})

      for ip <- ips, do: miss(1, "/gone", ua: @googlebot, ip: ip)
      assert rules() == []
      assert counter_rows() == 0
      for ip <- ips, do: refute(CrawlerVerification.network_flagged?(ip))

      {_, _, c, _} = PublicAddress.v4_own_24()
      put_prefix_caps(inet: [{24, 1}, {16, 100}])
      [first | skipped] = for d <- 1..10, do: fresh_ip({66, 248, c, d})

      miss(1, "/gone", ua: @googlebot, ip: first)
      eventually(fn -> CrawlerVerification.check(:google, first) == {:unverified, :failed} end)

      for ip <- skipped do
        assert CrawlerVerification.check(:google, ip) == {:unverified, :skipped}
        miss(1, "/gone", ua: @googlebot, ip: ip)
      end

      assert rules() == []
    end

    # #3451: a lame name under the engine's suffix marks the /64 like an
    # unanswered PTR query, so a scanner using each address once is counted.
    test "a spoofer rotating through its /64 is counted once a lame forward error marks it" do
      healthy_resolver()
      [first | rest] = in_one_64(5)
      forward_error(:yandex, first, "lame-N.yandex.net", pending?: false)

      miss(1, "/gone", ua: @yandexbot, ip: first)
      assert counter_rows() == 0
      eventually(fn -> CrawlerVerification.network_flagged?(first) end)

      for ip <- rest do
        block_lookup(ip)
        miss(1, "/gone", ua: @yandexbot, ip: ip)
      end

      assert [rule] = rules()
      assert rule.cidr == slash_64(first)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "a lame forward error counts in a failed /64 even while the resolver is failing" do
      [marked, ip] = in_one_64(2)
      CrawlerVerification.put_network_mark(marked, :failed)
      forward_error(:yandex, ip, "lame-N.yandex.net")
      failing_resolver()

      miss(3, "/gone", ua: @yandexbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @yandexbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == slash_64(ip)
    end

    test "with the guard off nothing is counted, marked /64 or not" do
      Application.delete_env(:kiln_cms, :scanner_blocking)
      [first | rest] = in_one_64(5)
      CrawlerVerification.put_network_mark(first, :failed)

      for ip <- [first | rest], do: miss(2, "/gone", ua: @googlebot, ip: ip)

      assert counter_rows() == 0
      assert rules() == []
    end
  end

  # #2852: an address outside DuckDuckGo's list may be a crawler the list
  # does not name yet. It counts once the list has had its grace to name it.
  describe "list-only evidence (#2852)" do
    @duckduckbot "DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)"
    @grace :timer.hours(24)
    @range_v4 "45.143.200.0/24"
    @range_v6 "2a01:4f8:1::/48"

    # `now` (monotonic) and `wall` are read together; the guard reads the
    # real clocks a moment later, so a sighting is put a margin either side
    # of the grace rather than on it (`CrawlerVerificationTest` holds the
    # exact boundary, with both clocks pinned).
    setup do
      on_exit(&Ranges.clear/0)
      %{now: System.monotonic_time(:millisecond), wall: System.system_time(:millisecond)}
    end

    test "outside a fresh list, exempt during the grace", %{now: now} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert counter_rows() == 0
      assert {_first_seen, _ttl} = CrawlerVerification.first_seen(:duckduckgo, ip)
    end

    test "still outside a list fetched a full grace after the first miss: counted and blocked",
         %{now: now, wall: wall} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()
      CrawlerVerification.put_first_seen(:duckduckgo, ip, wall - @grace - 1_000)

      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
      assert claim_rows() == 0
    end

    # The sighting is the instance's: a deploy that wiped this node's copy
    # does not give the spoofer another day.
    test "a day-old sighting still counts after this node's copy is wiped",
         %{now: now, wall: wall} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()
      CrawlerVerification.put_first_seen(:duckduckgo, ip, wall - @grace - 1_000)
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      Cachex.clear(CrawlerVerification.listing_cache_name())

      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
    end

    test "a list fetched within the grace is not believed yet", %{now: now, wall: wall} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()
      CrawlerVerification.put_first_seen(:duckduckgo, ip, wall - @grace + 60_000)

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
    end

    test "outside the list in a marked IPv6 /64: counted during the grace", %{now: now} do
      Ranges.put_fixture(:duckduckgo, [@range_v4, @range_v6], now: now)
      [marked, ip] = in_one_64(2)
      listed_out(ip)
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :not_listed}
      CrawlerVerification.put_network_mark(marked, :failed)

      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == slash_64(ip)
    end

    test "bait paths count during the grace", %{now: now} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()

      miss(2, "/wp-login.php", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/wp-login.php", ua: @duckduckbot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "bait_path"
    end

    test "a real DuckDuckBot the list names later is never blocked", %{now: now, wall: wall} do
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now - 10)
      ip = listed_out()

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []

      # A day on, the vendor's list names it.
      CrawlerVerification.put_first_seen(:duckduckgo, ip, wall - @grace - 1_000)
      {a, b, c, _d} = ip
      Ranges.put_fixture(:duckduckgo, [@range_v4, "#{a}.#{b}.#{c}.0/24"], now: now)
      assert CrawlerVerification.check(:duckduckgo, ip) == :verified

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert counter_rows() == 0
    end

    # #3503: a stale list cannot vouch either way, so the sighting is not
    # read and the address's own misses go to the claim tally.
    test "with a stale list the claim is unverifiable and tallied over IPv4",
         %{now: now, wall: wall} do
      max_age = Ranges.config()[:max_age_ms]
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now, age_ms: max_age + 1)
      ip = listed_out()
      CrawlerVerification.put_first_seen(:duckduckgo, ip, wall - @grace - max_age - 1_000)
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      miss(6, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert claim_rows() == 1
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "with the guard off nothing is recorded", %{now: now} do
      Application.delete_env(:kiln_cms, :scanner_blocking)
      Ranges.put_fixture(:duckduckgo, [@range_v4], now: now)
      ip = listed_out()

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert CrawlerVerification.first_seen(:duckduckgo, ip) == nil
      assert counter_rows() == 0
    end
  end

  # #3450, #3503: a DuckDuckBot claim with no list to answer it has nothing
  # to be checked against, so the client's own misses are the evidence: the
  # /64's over IPv6, the address's over IPv4.
  describe "claims with nothing to check (#3450)" do
    @duckduckbot "DuckDuckBot/1.1; (+http://duckduckgo.com/duckduckbot.html)"
    @duckduckbot_https "Mozilla/5.0 (compatible; DuckDuckBot-Https/1.1; https://duckduckgo.com/duckduckbot)"

    # No list: DuckDuckBot over IPv6 is `:unverifiable` (`in_one_64/1` gives
    # each test a /64 with no mark).
    setup do
      Ranges.clear()
      :ok
    end

    # threshold 3: misses 1-3 fill the tally, 4-6 charge the miss counter up
    # to the threshold, the 7th crosses it.
    test "a DuckDuckBot UA rotating through an unmarked /64 is blocked on miss 2N + 1" do
      ips = in_one_64(7)
      {first_six, [seventh]} = Enum.split(ips, 6)

      for {ip, k} <- Enum.with_index(first_six, 1) do
        assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}
        miss(1, "/gone", ua: @duckduckbot, ip: ip)
        assert rules() == [], "blocked after #{k} misses"
        if k == 3, do: assert(miss_rows() == 0)
      end

      miss(1, "/gone", ua: @duckduckbot, ip: seventh)
      assert [rule] = rules()
      assert rule.cidr == slash_64(seventh)
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "every DuckDuckBot user agent in one /64 shares the tally" do
      ips = in_one_64(7)

      for {ip, k} <- Enum.with_index(ips) do
        ua = if rem(k, 2) == 0, do: @duckduckbot, else: @duckduckbot_https
        miss(1, "/gone", ua: ua, ip: ip)
      end

      assert [_rule] = rules()
    end

    test "tallied misses sum with the /64's counted ones once the tally is full" do
      [ip | _] = in_one_64(1)

      miss(3, "/gone", ua: @duckduckbot, ip: ip)
      miss(3, "/gone", ip: ip)
      assert rules() == []

      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [_rule] = rules()
    end

    test "N tallied and N counted misses in one window trip nothing" do
      [ip | _] = in_one_64(1)

      miss(2, "/gone", ip: ip)
      miss(2, "/gone", ua: @duckduckbot, ip: ip)
      miss(1, "/gone", ip: ip)
      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
    end

    test "a window rollover forgets the tally" do
      [ip | _] = in_one_64(1)

      miss(3, "/gone", ua: @duckduckbot, ip: ip)

      KilnCMS.Repo.query!(
        "UPDATE throttle_counters SET window_index = window_index - 1 " <>
          "WHERE bucket = 'scanner_404_claim'"
      )

      miss(4, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
    end

    # #3503: over IPv4 the tally is per address, so it is blocked on miss 2N + 1.
    defp assert_ipv4_trip(ip) do
      for k <- 1..6 do
        miss(1, "/gone", ua: @duckduckbot, ip: ip)
        assert rules() == [], "blocked after #{k} misses"
        assert claim_rows() == 1
      end

      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
      assert [event] = events()
      assert event.metadata["reason"] == "miss_threshold"
    end

    test "over IPv4, a list never fetched: tallied per address, blocked on miss 2N + 1" do
      ip = fresh_ip(PublicAddress.v4())
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      assert_ipv4_trip(ip)
    end

    test "over IPv4, a stale list: tallied, blocked on miss 2N + 1" do
      on_exit(&Ranges.clear/0)
      max_age = Ranges.config()[:max_age_ms]
      Ranges.put_fixture(:duckduckgo, ["45.143.200.0/24"], age_ms: max_age + 1)
      ip = fresh_ip(PublicAddress.v4())
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      assert_ipv4_trip(ip)
    end

    # `KILN_CRAWLER_RANGES=false`.
    test "over IPv4, ranges turned off: tallied, blocked on miss 2N + 1" do
      previous = Application.get_env(:kiln_cms, Ranges)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, Ranges, previous),
          else: Application.delete_env(:kiln_cms, Ranges)
      end)

      on_exit(&Ranges.clear/0)
      ip = fresh_ip(PublicAddress.v4())
      {a, b, c, _} = ip
      Ranges.put_fixture(:duckduckgo, ["#{a}.#{b}.#{c}.0/24"])
      Application.put_env(:kiln_cms, Ranges, Keyword.put(previous || [], :enabled, false))
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      assert_ipv4_trip(ip)
    end

    test "over IPv4, a fresh list holding no IPv4 range: tallied, blocked on miss 2N + 1" do
      on_exit(&Ranges.clear/0)
      Ranges.put_fixture(:duckduckgo, ["2a01:4f8:1::/48"])
      ip = fresh_ip(PublicAddress.v4())
      assert CrawlerVerification.check(:duckduckgo, ip) == {:unverified, :unverifiable}

      assert_ipv4_trip(ip)
    end

    test "over IPv4 the tally is per address, not per network" do
      {_, _, c, _} = PublicAddress.v4_own_24()
      [one, other] = for d <- [1, 2], do: fresh_ip({66, 248, c, d})

      for ip <- [one, other], do: miss(6, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert claim_rows() == 2

      miss(1, "/gone", ua: @duckduckbot, ip: other)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(other)}/32"
    end

    test "an IPv4-mapped address shares its IPv4 address's tally" do
      {a, b, c, d} = ip = fresh_ip(PublicAddress.v4())
      mapped = {0, 0, 0, 0, 0, 0xFFFF, Bitwise.bsl(a, 8) + b, Bitwise.bsl(c, 8) + d}
      assert CrawlerVerification.check(:duckduckgo, mapped) == {:unverified, :unverifiable}

      miss(4, "/gone", ua: @duckduckbot, ip: mapped)
      miss(2, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert claim_rows() == 1

      miss(1, "/gone", ua: @duckduckbot, ip: ip)
      assert [rule] = rules()
      assert rule.cidr == "#{:inet.ntoa(ip)}/32"
    end

    # The #3502 reading, unchanged, now over IPv4 too.
    test "over IPv4, N tallied and N counted misses trip nothing; one more of either trips" do
      for extra_ua <- [@duckduckbot, @ua] do
        ip = fresh_ip(PublicAddress.v4())

        miss(3, "/gone", ua: @duckduckbot, ip: ip)
        miss(3, "/gone", ip: ip)
        assert [] = Enum.filter(rules(), &(&1.cidr == "#{:inet.ntoa(ip)}/32"))

        miss(1, "/gone", ua: extra_ua, ip: ip)
        assert [_rule] = Enum.filter(rules(), &(&1.cidr == "#{:inet.ntoa(ip)}/32"))
      end
    end

    test "over IPv4, bait paths count for a claim nothing can check" do
      ip = fresh_ip(PublicAddress.v4())

      miss(2, "/wp-login.php", ua: @duckduckbot, ip: ip)
      assert rules() == []
      miss(1, "/wp-login.php", ua: @duckduckbot, ip: ip)
      assert [event] = events()
      assert event.metadata["reason"] == "bait_path"
    end

    test "with verification off, a DuckDuckBot user agent is exempt and nothing is tallied" do
      previous = Application.get_env(:kiln_cms, CrawlerVerification)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, CrawlerVerification, previous),
          else: Application.delete_env(:kiln_cms, CrawlerVerification)
      end)

      Application.put_env(
        :kiln_cms,
        CrawlerVerification,
        Keyword.put(previous || [], :enabled, false)
      )

      ip = fresh_ip(PublicAddress.v4())
      assert CrawlerVerification.check(:duckduckgo, ip) == :disabled

      miss(10, "/gone", ua: @duckduckbot, ip: ip)
      assert rules() == []
      assert counter_rows() == 0
    end

    test "the trip is the ordinary miss-threshold block, with the ordinary event" do
      test_pid = self()
      handler = "sg-claim-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :scanner_guard, :blocked],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:blocked, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
      [ip | _] = in_one_64(1)

      miss(7, "/gone", ua: @duckduckbot, ip: ip)

      assert_received {:blocked, %{count: 1}, %{reason: "miss_threshold"}}
      assert [event] = events()

      assert event.metadata == %{
               "reason" => "miss_threshold",
               "count" => 3,
               "window_minutes" => 10,
               "block_minutes" => 60
             }
    end

    test "with the guard off no tally is written" do
      Application.delete_env(:kiln_cms, :scanner_blocking)
      [ip | _] = in_one_64(1)
      ipv4 = fresh_ip(PublicAddress.v4())

      for address <- [ip, ipv4], do: miss(10, "/gone", ua: @duckduckbot, ip: address)
      assert counter_rows() == 0
    end
  end

  describe "isolation" do
    test "one org's trip does not block the same address in another" do
      other = org("sg-other")

      miss(4)
      assert [_] = rules()

      assert rules(other.id) == []
      refute IpBlocklist.blocked?(other.id, @ip)

      # Its own misses are counted separately, not carried over.
      miss(2, "/nope", org_id: other.id)
      assert rules(other.id) == []
    end

    test "an IPv6 client is counted and blocked as its /64" do
      miss(2, "/nope", ip: {0x2001, 0xDB8, 1, 2, 0, 0, 0, 5})
      miss(2, "/nope", ip: {0x2001, 0xDB8, 1, 2, 9, 9, 9, 9})

      assert [rule] = rules()
      assert rule.cidr == "2001:db8:1:2::/64"
    end
  end

  describe "the event" do
    test "carries the address and only the allowlisted metadata, never the path" do
      miss(3, "/wp-login.php")

      assert [event] = events()
      assert event.type == :ip_auto_blocked
      assert event.ip == "203.0.113.9"
      assert event.actor_id == nil

      assert event.metadata == %{
               "reason" => "bait_path",
               "count" => 2,
               "window_minutes" => 10,
               "block_minutes" => 60
             }

      refute inspect(event.metadata) =~ "wp-login"
    end

    test "a second trip in the same block window writes no second rule or event" do
      miss(4)
      KilnCMS.Repo.query!("DELETE FROM ip_block_rules")
      IpBlocklist.clear()

      miss(3)

      assert rules() == []
      assert length(events()) == 1
    end

    test "a sampled telemetry counter fires once per block" do
      test_pid = self()
      handler = "sg-blocked-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :scanner_guard, :blocked],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:blocked, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      miss(4)
      assert_received {:blocked, %{count: 1}, %{reason: "miss_threshold"}}
    end
  end

  describe "the cap" do
    # An automatic rule as the guard writes it: its own actor (so `source` is
    # `:scanner_guard`, #2810) and its note.
    defp guard_rule!(cidr, seconds) do
      CMS.create_ip_block_rule!(
        %{
          cidr: cidr,
          note: ScannerGuard.note(),
          expires_at: DateTime.add(DateTime.utc_now(), seconds, :second),
          confirm_self_block: true
        },
        actor: SystemActor.resolve(:scanner_guard),
        tenant: org_id()
      )
    end

    # A create cannot set a past expiry; lapse the row the guard wrote.
    defp lapse!(rule) do
      KilnCMS.Repo.query!(
        "UPDATE ip_block_rules SET expires_at = now() - interval '1 minute' WHERE id = $1",
        [Ecto.UUID.dump!(rule.id)]
      )

      IpBlocklist.clear()
    end

    test "at the cap a new trip is skipped, not an old rule evicted" do
      Application.put_env(:kiln_cms, :scanner_blocking,
        enabled: true,
        threshold: 3,
        max_auto_rules: 2
      )

      for n <- 1..2, do: guard_rule!("198.51.100.#{n}/32", 600)

      # An operator's own rule and an expired automatic one do not count.
      Ash.Seed.seed!(CMS.IpBlockRule, %{cidr: "198.51.100.50/32", org_id: org_id()})

      miss(4)
      assert length(rules()) == 3
      refute IpBlocklist.blocked?(org_id(), @ip)
      assert events() == []
    end

    test "below the cap, expired and manual rules are not counted against it" do
      Application.put_env(:kiln_cms, :scanner_blocking,
        enabled: true,
        threshold: 3,
        max_auto_rules: 1
      )

      "198.51.100.1/32" |> guard_rule!(600) |> lapse!()

      Ash.Seed.seed!(CMS.IpBlockRule, %{cidr: "198.51.100.2/32", note: "mine", org_id: org_id()})

      miss(4)
      assert IpBlocklist.blocked?(org_id(), @ip)
    end

    # #3499: the cap is classified by the actor-set `source`, not the note. An
    # admin rule carrying the guard's exact note is :admin, so it must not
    # consume a cap slot; only live :scanner_guard rules count.
    test "counts live :scanner_guard rules, not an admin rule with the guard's note" do
      Application.put_env(:kiln_cms, :scanner_blocking,
        enabled: true,
        threshold: 3,
        max_auto_rules: 2
      )

      # One live scanner-guard rule, and one live admin rule that types the
      # guard's exact note. By note alone both would fill the cap of 2; by
      # source only the scanner-guard rule does, so the trip still blocks.
      guard_rule!("198.51.100.1/32", 600)

      CMS.create_ip_block_rule!(
        %{
          cidr: "198.51.100.2/32",
          note: ScannerGuard.note(),
          expires_at: DateTime.add(DateTime.utc_now(), 600, :second),
          confirm_self_block: true
        },
        actor: admin(),
        tenant: org_id()
      )

      miss(4)

      assert IpBlocklist.blocked?(org_id(), @ip)
      by_source = Enum.group_by(rules(), & &1.source)
      assert length(Map.fetch!(by_source, :scanner_guard)) == 2
      assert [%{cidr: "198.51.100.2/32"}] = Map.fetch!(by_source, :admin)
    end
  end

  describe "failure" do
    test "a refused block (lost grant) is swallowed and nothing is written" do
      SystemActor.with_override(:scanner_guard, nil, fn ->
        assert :ok = ScannerGuard.record_miss(conn(), "/nope")
        miss(4)
      end)

      assert rules() == []
      assert events() == []
    end

    test "a malformed call still returns :ok" do
      assert :ok = ScannerGuard.record_miss(%Plug.Conn{remote_ip: nil, method: "GET"}, "/x")
      assert :ok = ScannerGuard.record_miss(:not_a_conn, "/x")
    end
  end

  describe "policy: the sign-in read" do
    test "only :scanner_guard may run sign_in_from_ip; other system actors and people are refused" do
      since = DateTime.add(DateTime.utc_now(), -3_600, :second)

      Ash.Seed.seed!(Security.Event, %{
        org_id: org_id(),
        type: :sign_in,
        ip: "203.0.113.9"
      })

      assert {:ok, [_]} =
               Security.sign_in_events_from_ip("203.0.113.9", since,
                 actor: SystemActor.new(:scanner_guard),
                 tenant: org_id(),
                 authorize_with: :error
               )

      for actor <- [SystemActor.new(:security), SystemActor.new(:ip_block), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.sign_in_events_from_ip("203.0.113.9", since,
                   actor: actor,
                   tenant: org_id(),
                   authorize_with: :error
                 )
      end

      # And the guard cannot read the plain log.
      assert {:error, %Ash.Error.Forbidden{}} =
               Security.list_events(
                 actor: SystemActor.new(:scanner_guard),
                 tenant: org_id(),
                 authorize_with: :error
               )
    end
  end
end
