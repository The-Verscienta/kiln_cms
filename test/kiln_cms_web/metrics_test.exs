defmodule KilnCMSWeb.MetricsTest do
  @moduledoc """
  The opt-in Prometheus exporter (#1362): off by default, and when on, a
  `/metrics` listener that actually carries `KilnCMSWeb.Telemetry.metrics/0`.

  `async: false` because the reporter registers a fixed name and attaches
  VM-global telemetry handlers.
  """
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMSWeb.Metrics

  doctest KilnCMSWeb.Telemetry

  @enabled [enabled: true, port: 0, bind: :loopback, token: nil]

  describe "children/1" do
    test "is empty under the shipped config: no reporter, no port" do
      assert Application.get_env(:kiln_cms, Metrics)[:enabled] == false
      assert Metrics.children() == []
    end

    test "binding every interface without a token warns" do
      log = capture_log(fn -> Metrics.children(Keyword.put(@enabled, :bind, :all)) end)
      assert log =~ "KILN_METRICS_BIND=all with no KILN_METRICS_TOKEN"
    end

    test "loopback, or a token, is quiet" do
      assert capture_log(fn -> Metrics.children(@enabled) end) == ""

      assert capture_log(fn ->
               Metrics.children(Keyword.merge(@enabled, bind: :all, token: "s3cret"))
             end) == ""
    end
  end

  describe "the listener" do
    test "serves /metrics on loopback only, and nothing else" do
      port = start_exporter(@enabled)
      :telemetry.execute([:kiln_cms, :cache, :content], %{count: 1}, %{result: :hit})

      assert %{status: 200, body: body} = Req.get!("http://127.0.0.1:#{port}/metrics")
      assert body =~ ~s|kiln_cms_cache_content_count{result="hit"} 1|

      assert %{status: 404} = Req.get!("http://127.0.0.1:#{port}/")
      assert %{status: 404} = Req.post!("http://127.0.0.1:#{port}/metrics", body: "")
    end

    test "requires the bearer token when one is configured" do
      port = start_exporter(Keyword.put(@enabled, :token, "s3cret"))
      url = "http://127.0.0.1:#{port}/metrics"

      assert %{status: 401} = Req.get!(url)
      assert %{status: 401} = Req.get!(url, auth: {:bearer, "wrong"})
      assert %{status: 401} = Req.get!(url, headers: [authorization: "s3cret"])
      assert %{status: 200} = Req.get!(url, auth: {:bearer, "s3cret"})
    end

    # RFC 7235: the scheme is case-insensitive (#2632). Still one value only.
    test "takes the bearer token under any case of the scheme" do
      port = start_exporter(Keyword.put(@enabled, :token, "s3cret"))
      url = "http://127.0.0.1:#{port}/metrics"

      assert %{status: 200} = Req.get!(url, headers: [authorization: "bearer s3cret"])
      assert %{status: 200} = Req.get!(url, headers: [authorization: "BEARER s3cret"])
      assert %{status: 401} = Req.get!(url, headers: [authorization: "bearer wrong"])
      assert %{status: 401} = Req.get!(url, headers: [authorization: "bearer"])
    end

    # docs/observability.md documents the `cache` label as the instance's bare
    # name, not the atom's `inspect` form (#2972).
    test "the fill guard's counters label the cache by its bare name" do
      port = start_exporter(@enabled)
      cache = KilnCMS.Cache.Hosts.cache_name()

      :telemetry.execute([:kiln_cms, :cache, :fill_discarded], %{count: 1}, %{
        cache: cache,
        reason: :busted
      })

      :telemetry.execute([:kiln_cms, :cache, :bust_unmarked], %{count: 1}, %{
        cache: cache,
        reason: :mark_failed
      })

      assert %{status: 200, body: body} = Req.get!("http://127.0.0.1:#{port}/metrics")

      assert body =~
               ~s|kiln_cms_cache_fill_discarded_count{cache="kiln_cms_host_cache",reason="busted"} 1|

      assert body =~
               ~s|kiln_cms_cache_bust_unmarked_count{cache="kiln_cms_host_cache",reason="mark_failed"} 1|
    end
  end

  describe "what a scrape carries" do
    setup do
      start_exporter(@enabled)
      :ok
    end

    test "request latency as a histogram, labelled by route pattern", %{conn: conn} do
      conn |> get(~p"/api/locales") |> json_response(200)

      body = scrape()
      assert body =~ "# TYPE phoenix_router_dispatch_stop_duration histogram"
      assert body =~ ~s|phoenix_router_dispatch_stop_duration_bucket{route="/api/locales",le="|
      assert body =~ ~s|phoenix_router_dispatch_stop_duration_count{route="/api/locales"} 1|
    end

    test "a compiled content type keeps its name; an admin-defined one is folded" do
      for type <- ["page", "acme_recipe"] do
        :telemetry.execute(
          [:kiln_cms, :delivery, :render],
          %{duration: System.convert_time_unit(3, :millisecond, :native), count: 1},
          %{type: type, status: 200}
        )
      end

      body = scrape()
      assert body =~ ~s|kiln_cms_delivery_render_duration_count{status="200",type="page"} 1|
      assert body =~ ~s|kiln_cms_delivery_render_duration_count{status="200",type="dynamic"} 1|
      refute body =~ "acme_recipe"
    end

    # The removal gate for KILN_API_REJECT_INVALID_BEARER (ADR 0017, #2635),
    # from the plug and from the GraphQL socket's path. The event's `read?`
    # is exported as `read`, and the token never reaches the scrape.
    test "a bearer that does not verify is counted, without the token", %{conn: conn} do
      conn
      |> put_req_header("accept", "application/vnd.api+json")
      |> put_req_header("authorization", "Bearer garbage")
      |> get("/api/json/posts")

      KilnCMSWeb.Plugs.ApiKeyAuth.note_invalid_bearer("garbage", :graphql, true)

      body = scrape()

      assert body =~
               ~r/^kiln_cms_api_invalid_bearer_count\{enforced="true",read="true",reason="malformed",surface="json_api"\} 1$/m

      assert body =~
               ~r/^kiln_cms_api_invalid_bearer_count\{enforced="true",read="true",reason="malformed",surface="graphql"\} 1$/m

      refute body =~ "garbage"
      refute body =~ "read?"
      refute body =~ "?="
    end

    # Account-recovery requests dropped by a full task supervisor (#2511): the
    # only place a drop shows, since the requester was answered either way.
    test "dropped unlock and recovery requests are counted, without an address" do
      :telemetry.execute([:kiln_cms, :accounts, :sign_in_unlock_shed], %{count: 1}, %{})

      :telemetry.execute(
        [:kiln_cms, :accounts, :recovery_request_shed],
        %{count: 1},
        %{kind: :magic_link}
      )

      body = scrape()
      assert body =~ ~r/^kiln_cms_accounts_sign_in_unlock_shed_count 1$/m
      assert body =~ ~r/^kiln_cms_accounts_recovery_request_shed_count\{kind="magic_link"\} 1$/m
    end

    # Kills against grace saves when the search budget cuts a sweep (#2614).
    test "a cut search sweep sums the sections that returned and the ones killed" do
      KilnCMS.Search.Budget.run(
        [
          quick: fn _sweep -> Process.sleep(80) end,
          wedged: fn _sweep -> Process.sleep(5_000) end
        ],
        KilnCMS.Search.Budget.deadline(30),
        concurrency: 2,
        stall_timeout: 5_000,
        grace: 200
      )

      body = scrape()
      assert body =~ ~r/^kiln_cms_search_budget_cut_returned 1$/m
      assert body =~ ~r/^kiln_cms_search_budget_cut_killed 1$/m
    end
  end

  describe "KilnCMSWeb.Telemetry.metrics/0" do
    test "has no summaries — the exporter would drop them" do
      summaries =
        for %Telemetry.Metrics.Summary{name: name} <- KilnCMSWeb.Telemetry.metrics(), do: name

      assert summaries == []
    end

    test "tags nothing unbounded" do
      unbounded = [:org_id, :content_id, :user_id, :actor_id, :id, :slug, :path, :request_path]

      offenders =
        for metric <- KilnCMSWeb.Telemetry.metrics(),
            tag <- metric.tags,
            tag in unbounded,
            do: {metric.name, tag}

      assert offenders == []
    end

    # Peep writes a tag's name into the scrape unsanitized, and one invalid
    # label name (`read?`, say) makes Prometheus reject the whole scrape.
    test "every tag is a valid Prometheus label name" do
      offenders =
        for metric <- KilnCMSWeb.Telemetry.metrics(),
            tag <- metric.tags,
            name = Atom.to_string(tag),
            not Regex.match?(~r/^[a-zA-Z_][a-zA-Z0-9_]*$/, name) or
              String.starts_with?(name, "__"),
            do: {metric.name, tag}

      assert offenders == []
    end
  end

  # Starts the reporter and its listener as `children/1` returns them, on an
  # ephemeral port, and returns that port.
  defp start_exporter(config) do
    [peep, bandit] = Metrics.children(config)
    start_supervised!(peep)
    listener = start_supervised!(bandit)
    {:ok, {{127, 0, 0, 1}, port}} = ThousandIsland.listener_info(listener)
    port
  end

  defp scrape do
    conn = Metrics.call(Plug.Test.conn(:get, "/metrics"), Metrics.init([]))
    assert conn.status == 200
    conn.resp_body
  end
end
