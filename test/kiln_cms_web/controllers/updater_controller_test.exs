defmodule KilnCMSWeb.UpdaterControllerTest do
  @moduledoc """
  The updater's three endpoints (ADR 0121, `KilnCMSWeb.UpdaterController`)
  and the plug in front of them (`KilnCMSWeb.Plugs.UpdaterAuth`): what each
  answers, the one refusal every request without a live updater token gets,
  and that the token opens nothing else.

  `async: false`: there is one open upgrade request for the installation (a
  unique index), so two tests' uncommitted inserts would wait on each other;
  and one test sets a rate limit with `Application.put_env`
  (`KilnCMS.RateLimitHelpers.put_limit/3`).
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.Test.Upgrades

  alias KilnCMS.Accounts
  alias KilnCMS.RateLimitHelpers
  alias KilnCMS.Security
  alias KilnCMSWeb.UpdaterJSON

  @moduletag :capture_log

  @iso ~r/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/

  # A request from a client address of this conn's own, as the updater's.
  defp as_updater(token), do: authorized(build_conn(), token)

  defp authorized(conn, token) do
    conn
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer " <> token)
  end

  defp post_json(conn, path, body) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp new_token, do: token(credential!())

  defp api_key(role, access) do
    owner = user(role)

    {:ok, key} =
      Accounts.mint_api_key(
        owner.id,
        "updater-test",
        DateTime.add(DateTime.utc_now(), 7, :day),
        %{access: access},
        actor: user(:admin)
      )

    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  defp jwt(user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
    token
  end

  # A browser session of `user`, signed in with the password `user/1` set.
  defp signed_in(conn, user) do
    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(Accounts.User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(signed_in)
  end

  # What a refusal is, whole: status, body and the headers that matter.
  defp answer(conn) do
    {conn.status, conn.resp_body, get_resp_header(conn, "www-authenticate"),
     get_resp_header(conn, "content-type"), get_resp_header(conn, "cache-control")}
  end

  defp routes(conn) do
    [
      fn -> get(conn, "/api/updater/request") end,
      fn -> post_json(conn, "/api/updater/request/claim", %{claim_id: claim_id()}) end,
      fn ->
        post_json(conn, "/api/updater/reports", %{
          outcome: "refused",
          reason: "not_signed",
          trigger: "button"
        })
      end
    ]
  end

  defp error_code(conn, status) do
    assert %{"errors" => [%{"status" => text, "code" => code, "detail" => detail}]} =
             json_response(conn, status)

    assert text == Integer.to_string(status)
    assert is_binary(detail)
    code
  end

  describe "GET /api/updater/request" do
    test "answers null when no request is open" do
      conn = get(as_updater(new_token()), "/api/updater/request")

      assert json_response(conn, 200) == %{"version" => 1, "request" => nil}
      assert UpdaterJSON.version() == 1
    end

    test "answers the pending request, which nobody holds" do
      request = request!("1.19.0")
      conn = get(as_updater(new_token()), "/api/updater/request")

      assert %{"version" => 1, "request" => body} = json_response(conn, 200)

      assert Map.keys(body) |> Enum.sort() ==
               ~w(claimed_by_me expires_at id state target_version)

      assert body["id"] == request.id
      assert body["target_version"] == "1.19.0"
      assert body["state"] == "pending"
      assert body["claimed_by_me"] == false
      assert body["expires_at"] =~ @iso
    end

    test "says whether this credential holds the claim" do
      mine = credential!()
      other = credential!()
      request = request!()

      claimed =
        post_json(as_updater(token(mine)), "/api/updater/request/claim", %{claim_id: claim_id()})

      assert json_response(claimed, 200)["request"]["claimed_by_me"] == true

      assert %{"request" => %{"state" => "claimed", "claimed_by_me" => true, "id" => id}} =
               as_updater(token(mine)) |> get("/api/updater/request") |> json_response(200)

      assert id == request.id

      assert %{"request" => %{"state" => "claimed", "claimed_by_me" => false}} =
               as_updater(token(other)) |> get("/api/updater/request") |> json_response(200)
    end

    test "a request out of time, cancelled or closed is not open" do
      token = new_token()
      admin = user(:admin)

      time_out!(request!("1.19.0", admin))

      assert as_updater(token) |> get("/api/updater/request") |> json_response(200) ==
               %{"version" => 1, "request" => nil}

      Security.cancel_upgrade_request!(request!("1.19.0", admin), actor: admin)

      assert as_updater(token) |> get("/api/updater/request") |> json_response(200) ==
               %{"version" => 1, "request" => nil}
    end

    test "writes nothing and records nothing, however often it is asked" do
      token = new_token()
      request = request!()
      before = {stored(request), event_counts()}

      for _n <- 1..5, do: as_updater(token) |> get("/api/updater/request") |> json_response(200)

      assert {stored(request), event_counts()} == before
    end

    test "never says who holds the claim, under what id, or which credential asked" do
      credential = credential!()
      id = claim_id()
      request!()

      post_json(as_updater(token(credential)), "/api/updater/request/claim", %{claim_id: id})
      body = as_updater(token(credential)) |> get("/api/updater/request") |> response(200)

      refute body =~ id
      refute body =~ credential.id
      refute body =~ "credential"
    end
  end

  describe "POST /api/updater/request/claim" do
    test "claims the open request" do
      credential = credential!()
      request = request!("1.19.0")
      id = claim_id()

      conn =
        post_json(as_updater(token(credential)), "/api/updater/request/claim", %{claim_id: id})

      assert %{"version" => 1, "request" => body} = json_response(conn, 200)
      assert body["id"] == request.id
      assert body["state"] == "claimed"
      assert body["claimed_by_me"] == true
      assert body["target_version"] == "1.19.0"

      assert stored(request).claim_id == id
      assert [event] = events(:upgrade_request_claimed)
      assert event.metadata["credential_id"] == credential.id
      assert is_binary(event.ip)
    end

    test "the same claim id from the same credential again answers the same request, unchanged" do
      token = new_token()
      request = request!()
      body = %{claim_id: claim_id()}

      first = as_updater(token) |> post_json("/api/updater/request/claim", body)
      was = stored(request)
      second = as_updater(token) |> post_json("/api/updater/request/claim", body)

      assert json_response(second, 200) == json_response(first, 200)
      assert stored(request) == was
      assert length(events(:upgrade_request_claimed)) == 1
    end

    test "another claim id, or another credential, is a conflict" do
      mine = new_token()
      request = request!()
      id = claim_id()

      as_updater(mine)
      |> post_json("/api/updater/request/claim", %{claim_id: id})
      |> json_response(200)

      was = stored(request)

      other_id =
        as_updater(mine) |> post_json("/api/updater/request/claim", %{claim_id: claim_id()})

      assert error_code(other_id, 409) == "claimed_by_another"

      other_credential =
        as_updater(new_token()) |> post_json("/api/updater/request/claim", %{claim_id: id})

      assert error_code(other_credential, 409) == "claimed_by_another"
      assert stored(request) == was
    end

    # The plug admitted the credential; by the time the claim holds the
    # request's lock it is no longer live. Made here by a claim sent as an
    # actor whose credential is revoked, past the plug.
    test "a credential found revoked by the claim itself gets the plug's own 401" do
      admin = user(:admin)
      credential = credential!(%{}, admin)
      request!("1.18.2", admin)
      refused = as_updater(new_token() <> "x") |> get("/api/updater/request")

      Security.revoke_updater_credential!(credential, actor: admin)

      conn =
        build_conn()
        |> put_req_header("accept", "application/json")
        |> put_req_header("content-type", "application/json")
        |> Ash.PlugHelpers.set_actor(KilnCMS.Security.Updater.new(credential.id))
        |> KilnCMSWeb.UpdaterController.claim(%{"claim_id" => claim_id()})

      assert conn.status == 401
      assert conn.halted
      assert conn.resp_body == refused.resp_body

      assert get_resp_header(conn, "www-authenticate") ==
               get_resp_header(refused, "www-authenticate")

      assert Security.open_upgrade_request!(actor: admin).state == :pending
    end

    test "with nothing open is not found: none asked for, out of time, cancelled, closed" do
      token = new_token()
      admin = user(:admin)

      claim = fn ->
        as_updater(token) |> post_json("/api/updater/request/claim", %{claim_id: claim_id()})
      end

      assert error_code(claim.(), 404) == "no_open_request"

      time_out!(request!("1.19.0", admin))
      assert error_code(claim.(), 404) == "no_open_request"

      Security.cancel_upgrade_request!(request!("1.19.0", admin), actor: admin)
      assert error_code(claim.(), 404) == "no_open_request"

      assert events(:upgrade_request_claimed) == []
    end

    test "a body without a usable claim id is unprocessable, open request or not" do
      token = new_token()

      bodies = [
        %{},
        %{claim_id: nil},
        %{claim_id: ""},
        %{claim_id: "short"},
        %{claim_id: String.duplicate("a", 65)},
        %{claim_id: "has spaces in it, sixteen"},
        %{claim_id: 1_234_567_890_123_456},
        %{claim_id: ["0123456789abcdef"]},
        %{claim_id: %{"id" => "0123456789abcdef"}},
        %{claimId: claim_id()}
      ]

      for body <- bodies do
        conn = as_updater(token) |> post_json("/api/updater/request/claim", body)
        assert error_code(conn, 422) == "invalid_claim_id", inspect(body)
      end

      request = request!()

      for body <- bodies do
        conn = as_updater(token) |> post_json("/api/updater/request/claim", body)
        assert error_code(conn, 422) == "invalid_claim_id", inspect(body)
      end

      assert stored(request).state == "pending"
    end
  end

  describe "POST /api/updater/reports" do
    test "stores a report, and says what was stored" do
      credential = credential!()

      conn =
        post_json(as_updater(token(credential)), "/api/updater/reports", %{
          outcome: "upgraded",
          trigger: "automatic",
          from_version: "1.18.2",
          to_version: "1.18.3"
        })

      assert %{"version" => 1, "report" => body, "closed_request" => false} =
               json_response(conn, 201)

      assert Map.keys(body) |> Enum.sort() ==
               ~w(from_version id outcome reason reported_at request_id to_version trigger)

      assert body["outcome"] == "upgraded"
      assert body["reason"] == nil
      assert body["trigger"] == "automatic"
      assert body["from_version"] == "1.18.2"
      assert body["to_version"] == "1.18.3"
      assert body["request_id"] == nil
      assert body["reported_at"] =~ @iso

      assert [report] = Security.list_upgrade_reports!(actor: user(:admin), page: false)
      assert report.id == body["id"]
      assert report.credential_id == credential.id
      refute conn.resp_body =~ credential.id
    end

    test "a terminal report closes the request its credential claimed" do
      token = new_token()
      request = request!("1.19.0")

      as_updater(token)
      |> post_json("/api/updater/request/claim", %{claim_id: claim_id()})
      |> json_response(200)

      conn =
        post_json(as_updater(token), "/api/updater/reports", %{
          outcome: "upgraded",
          trigger: "button",
          from_version: "1.18.2",
          to_version: "1.19.0",
          request_id: request.id
        })

      assert %{"closed_request" => true, "report" => %{"request_id" => id}} =
               json_response(conn, 201)

      assert id == request.id
      assert stored(request).state == "closed"

      assert as_updater(token) |> get("/api/updater/request") |> json_response(200) ==
               %{"version" => 1, "request" => nil}
    end

    test "a refusal closes a pending request at once, with no versions" do
      request = request!()

      conn =
        post_json(as_updater(new_token()), "/api/updater/reports", %{
          outcome: "refused",
          reason: "not_signed",
          trigger: "button",
          request_id: request.id
        })

      assert %{"closed_request" => true, "report" => %{"reason" => "not_signed"}} =
               json_response(conn, 201)

      assert stored(request).state == "closed"
    end

    test "a report naming a request it may not close is stored, and closes nothing" do
      holder = new_token()
      request = request!()

      as_updater(holder)
      |> post_json("/api/updater/request/claim", %{claim_id: claim_id()})
      |> json_response(200)

      report = %{
        outcome: "failed",
        reason: "boot_failed",
        trigger: "button",
        from_version: "1.18.2",
        to_version: "1.19.0"
      }

      another =
        post_json(
          as_updater(new_token()),
          "/api/updater/reports",
          Map.put(report, :request_id, request.id)
        )

      assert %{"closed_request" => false} = json_response(another, 201)
      assert stored(request).state == "claimed"

      missing =
        post_json(
          as_updater(holder),
          "/api/updater/reports",
          Map.put(report, :request_id, Ash.UUID.generate())
        )

      assert %{"closed_request" => false} = json_response(missing, 201)
      assert stored(request).state == "claimed"
    end

    test "an outcome, reason or trigger this release has no name for is accepted" do
      request = request!()

      conn =
        post_json(as_updater(new_token()), "/api/updater/reports", %{
          outcome: "paused_for_window",
          reason: "moon_phase",
          trigger: "scheduled",
          request_id: request.id
        })

      assert %{
               "closed_request" => false,
               "report" => %{"outcome" => "unknown", "reason" => "other", "trigger" => "unknown"}
             } = json_response(conn, 201)

      refute conn.resp_body =~ "paused_for_window"
      assert stored(request).state == "pending"
    end

    test "a malformed report is unprocessable, and nothing is stored" do
      token = new_token()

      good = %{
        outcome: "upgraded",
        trigger: "button",
        from_version: "1.18.2",
        to_version: "1.19.0"
      }

      bodies = [
        %{},
        Map.delete(good, :outcome),
        Map.delete(good, :trigger),
        Map.delete(good, :to_version),
        %{good | outcome: "Upgraded"},
        %{good | outcome: "up graded"},
        %{good | outcome: String.duplicate("a", 65)},
        %{good | outcome: 1},
        %{good | outcome: ["upgraded"]},
        %{good | trigger: %{"is" => "button"}},
        %{good | to_version: "1.19"},
        %{good | to_version: "1.19.0-rc.1"},
        %{good | from_version: 1.18},
        Map.put(good, :reason, "Not Signed"),
        Map.put(good, :reason, true),
        Map.put(good, :request_id, "not-a-uuid"),
        Map.put(good, :request_id, 7)
      ]

      for body <- bodies do
        conn = as_updater(token) |> post_json("/api/updater/reports", body)
        assert error_code(conn, 422) == "invalid_report", inspect(body)
      end

      assert Security.list_upgrade_reports!(actor: user(:admin), page: false) == []
      assert events(:upgrade_report_received) == []
    end

    # `Security.with_actor(nil, ...)` takes the log's writer away, so the
    # report's event cannot be written: nothing is wrong with the report.
    test "a well-formed report that cannot be stored is 503 to send again, not 422" do
      credential = credential!()

      body = %{
        outcome: "upgraded",
        trigger: "button",
        from_version: "1.18.2",
        to_version: "1.19.0"
      }

      conn =
        Security.with_actor(nil, fn ->
          as_updater(token(credential)) |> post_json("/api/updater/reports", body)
        end)

      assert error_code(conn, 503) == "temporarily_unavailable"
      assert get_resp_header(conn, "retry-after") == ["5"]
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert Security.list_upgrade_reports!(actor: user(:admin), page: false) == []

      # The same report, with the log writable, is stored.
      conn = as_updater(token(credential)) |> post_json("/api/updater/reports", body)
      assert %{"report" => %{"outcome" => "upgraded"}} = json_response(conn, 201)
    end

    test "a field it does not take is ignored: the credential is the actor's own" do
      credential = credential!()
      other = Ash.UUID.generate()

      conn =
        post_json(as_updater(token(credential)), "/api/updater/reports", %{
          outcome: "refused",
          trigger: "automatic",
          credential_id: other,
          reported_at: "2020-01-01T00:00:00Z",
          log: "secret output"
        })

      assert json_response(conn, 201)
      assert [report] = Security.list_upgrade_reports!(actor: user(:admin), page: false)
      assert report.credential_id == credential.id
      assert report.reported_at.year > 2020
    end
  end

  describe "the whole flow" do
    test "an admin asks, the updater reads, claims and reports, and the next request is allowed" do
      admin = user(:admin)
      token = new_token()
      request = Security.request_upgrade!(%{target_version: "1.19.0"}, actor: admin)

      assert {:error, _already_open} =
               Security.request_upgrade(%{target_version: "1.19.1"}, actor: admin)

      assert %{"request" => %{"id" => id, "state" => "pending", "target_version" => "1.19.0"}} =
               as_updater(token) |> get("/api/updater/request") |> json_response(200)

      assert id == request.id

      assert %{"request" => %{"state" => "claimed", "claimed_by_me" => true}} =
               as_updater(token)
               |> post_json("/api/updater/request/claim", %{claim_id: claim_id()})
               |> json_response(200)

      assert %Security.UpgradeRequest{state: :claimed} =
               Security.open_upgrade_request!(actor: admin)

      assert %{"closed_request" => true} =
               as_updater(token)
               |> post_json("/api/updater/reports", %{
                 outcome: "upgraded",
                 trigger: "button",
                 from_version: "1.18.2",
                 to_version: "1.19.0",
                 request_id: id
               })
               |> json_response(201)

      assert Security.open_upgrade_request!(actor: admin) == nil
      assert Security.get_upgrade_request!(id, actor: admin).state == :closed

      assert event_counts() == %{
               upgrade_requested: 1,
               upgrade_request_claimed: 1,
               upgrade_request_closed: 1,
               upgrade_report_received: 1
             }

      assert %Security.UpgradeRequest{state: :pending} =
               Security.request_upgrade!(%{target_version: "1.19.1"}, actor: admin)

      assert %{"request" => %{"target_version" => "1.19.1", "state" => "pending"}} =
               as_updater(token) |> get("/api/updater/request") |> json_response(200)
    end
  end

  describe "the one refusal" do
    test "is 401 with the same body, whatever is wrong with the request" do
      admin = user(:admin)
      live = credential!(%{}, admin)

      revoked = credential!(%{}, admin)
      Security.revoke_updater_credential!(revoked, actor: admin)

      expired = credential!(%{}, admin)
      credential_time!(expired, "expires_at", -1)

      bound = credential!(%{allowed_cidrs: ["203.0.113.0/24"]}, admin)
      token = token(live)

      presentations = [
        none: fn conn -> put_req_header(conn, "accept", "application/json") end,
        bare_bearer: &put_req_header(&1, "authorization", "Bearer"),
        empty_bearer: &put_req_header(&1, "authorization", "Bearer "),
        malformed: &authorized(&1, "kilnup_"),
        garbage: &authorized(&1, "not a token"),
        unknown: &authorized(&1, "kilnup_deadbeef_" <> String.duplicate("a", 52)),
        truncated: &authorized(&1, String.slice(token, 0..-2//1)),
        extended: &authorized(&1, token <> "a"),
        upper_case: &authorized(&1, String.upcase(token)),
        basic_scheme: &put_req_header(&1, "authorization", "Basic " <> token),
        no_scheme: &put_req_header(&1, "authorization", token),
        in_another_header: &put_req_header(&1, "x-api-key", token),
        revoked: &authorized(&1, token(revoked)),
        expired: &authorized(&1, token(expired)),
        outside_its_networks: &authorized(&1, token(bound)),
        read_api_key: &authorized(&1, api_key(:admin, :read)),
        read_write_api_key: &authorized(&1, api_key(:admin, :read_write)),
        admin_jwt: &authorized(&1, jwt(admin)),
        admin_session: &signed_in(&1, admin)
      ]

      request!()

      answers =
        for {what, present} <- presentations, route <- routes(present.(build_conn())) do
          conn = route.()
          assert conn.status == 401, "#{what} was answered #{conn.status}"
          assert conn.halted
          {what, answer(conn)}
        end

      assert [{401, body, ["Bearer error=\"invalid_token\""], [type], ["private, no-store"]}] =
               answers |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

      assert type =~ "application/json"

      assert Jason.decode!(body) == %{
               "errors" => [
                 %{
                   "status" => "401",
                   "code" => "invalid_updater_token",
                   "detail" => "A valid updater token is required."
                 }
               ]
             }

      # Nothing was claimed or reported by any of them.
      assert Security.open_upgrade_request!(actor: admin).state == :pending
      assert Security.list_upgrade_reports!(actor: admin, page: false) == []
    end

    test "a token in a query string or a body is not read" do
      token = new_token()

      assert build_conn() |> get("/api/updater/request?token=#{token}") |> response(401)
      assert build_conn() |> get("/api/updater/request", %{authorization: token}) |> response(401)

      assert build_conn()
             |> post_json("/api/updater/reports", %{
               token: token,
               outcome: "refused",
               trigger: "button"
             })
             |> response(401)
    end

    test "the scheme in any case and a second authorization value still find the token" do
      token = new_token()

      for scheme <- ["bearer", "BEARER", "Bearer"] do
        conn =
          build_conn()
          |> put_req_header("authorization", scheme <> "  " <> token)
          |> get("/api/updater/request")

        assert json_response(conn, 200)
      end

      conn =
        build_conn()
        |> Map.update!(
          :req_headers,
          &(&1 ++ [{"authorization", "Basic abc"}, {"authorization", "Bearer " <> token}])
        )
        |> get("/api/updater/request")

      assert json_response(conn, 200)
    end

    test "a bound credential is admitted from inside its networks only, and the refusal is recorded" do
      credential = credential!(%{name: "bound", allowed_cidrs: ["203.0.113.0/24"]})
      from = fn ip -> build_conn() |> Map.put(:remote_ip, ip) |> authorized(token(credential)) end

      assert from.({203, 0, 113, 77}) |> get("/api/updater/request") |> json_response(200)
      assert from.({198, 51, 100, 77}) |> get("/api/updater/request") |> response(401)
      assert from.({198, 51, 100, 77}) |> get("/api/updater/request") |> response(401)

      assert [event] = events(:updater_credential_network_refused)
      assert event.target_id == credential.id
      assert event.ip == "198.51.100.77"
      assert event.metadata == %{"name" => "bound"}
    end

    # No trusted proxy is configured in test, so the peer is the client and
    # a header the client wrote is not an address.
    test "a forged X-Forwarded-For inside the networks does not admit a peer outside them" do
      assert Application.get_env(:kiln_cms, :client_ip_header) in [nil, :none]
      credential = credential!(%{name: "bound", allowed_cidrs: ["203.0.113.0/24"]})

      forged = fn header ->
        build_conn()
        |> Map.put(:remote_ip, {198, 51, 100, 77})
        |> put_req_header(header, "203.0.113.77")
        |> authorized(token(credential))
      end

      for header <- ~w(x-forwarded-for x-real-ip forwarded fly-client-ip x-kiln-client-ip),
          route <- routes(forged.(header)) do
        assert error_code(route.(), 401) == "invalid_updater_token", header
      end

      assert [%{ip: "198.51.100.77"}] = events(:updater_credential_network_refused)
    end

    test "a refused presentation records nothing, a made-up token included" do
      revoked = credential!()
      Security.revoke_updater_credential!(revoked, actor: user(:admin))
      before = length(events(:updater_credential_network_refused))

      for token <- [token(revoked), "kilnup_deadbeef_" <> String.duplicate("b", 52)] do
        assert as_updater(token) |> get("/api/updater/request") |> response(401)
      end

      assert length(events(:updater_credential_network_refused)) == before
    end
  end

  describe "the answers' headers" do
    test "every answer is no-store, and none grants a cross-origin read" do
      token = new_token()
      request!()

      conns =
        routes(as_updater(token) |> put_req_header("origin", "https://front.example.com")) ++
          routes(build_conn() |> put_req_header("origin", "https://front.example.com"))

      for route <- conns do
        conn = route.()
        assert get_resp_header(conn, "cache-control") == ["private, no-store"]

        for {name, _value} <- conn.resp_headers do
          refute String.starts_with?(name, "access-control-"), "#{name} on #{conn.request_path}"
        end

        assert get_resp_header(conn, "set-cookie") == []
      end
    end

    test "an allowed origin is granted nothing either, and a preflight gets no answer" do
      was = Application.get_env(:kiln_cms, :cors_origins)
      Application.put_env(:kiln_cms, :cors_origins, ["https://front.example.com"])
      on_exit(fn -> Application.put_env(:kiln_cms, :cors_origins, was) end)

      # The same origin is granted the ordinary API.
      allowed =
        build_conn()
        |> put_req_header("origin", "https://front.example.com")
        |> get("/api/site")

      assert get_resp_header(allowed, "access-control-allow-origin") == [
               "https://front.example.com"
             ]

      conn =
        as_updater(new_token())
        |> put_req_header("origin", "https://front.example.com")
        |> get("/api/updater/request")

      assert json_response(conn, 200)
      assert get_resp_header(conn, "access-control-allow-origin") == []

      for {path, method} <- [
            {"/api/updater/request", "GET"},
            {"/api/updater/request/claim", "POST"},
            {"/api/updater/reports", "POST"}
          ] do
        preflight =
          build_conn()
          |> put_req_header("origin", "https://front.example.com")
          |> put_req_header("access-control-request-method", method)
          |> put_req_header("access-control-request-headers", "authorization")
          |> dispatch(@endpoint, :options, path)

        assert preflight.status in [401, 404, 405], "#{path}: #{preflight.status}"

        for {name, _value} <- preflight.resp_headers do
          refute String.starts_with?(name, "access-control-"), "#{name} on #{path}"
        end
      end
    end

    test "a client that does not take JSON is not served" do
      assert_error_sent 406, fn ->
        as_updater(new_token())
        |> put_req_header("accept", "text/html")
        |> get("/api/updater/request")
      end
    end
  end

  describe "the rate limit" do
    setup do
      RateLimitHelpers.restore_limits_on_exit()
    end

    test "is the auth bucket's, charged before the token is judged" do
      RateLimitHelpers.put_limit(:auth, 3, :timer.hours(24 * 365 * 100))
      token = new_token()
      {conn, ip} = RateLimitHelpers.client_conn(Phoenix.ConnTest.build_conn())

      before = RateLimitHelpers.spent(:auth, ip)

      assert conn |> authorized(token) |> get("/api/updater/request") |> json_response(200)
      assert conn |> authorized("kilnup_nope") |> get("/api/updater/request") |> response(401)
      assert conn |> authorized(token) |> get("/api/updater/request") |> json_response(200)
      assert RateLimitHelpers.spent(:auth, ip) == before + 3

      refused = conn |> authorized(token) |> get("/api/updater/request")

      assert error_code(refused, 429) == "too_many_requests"
      assert [_seconds] = get_resp_header(refused, "retry-after")
      assert get_resp_header(refused, "cache-control") == ["private, no-store"]

      # Another address is not held by it.
      assert as_updater(token) |> get("/api/updater/request") |> json_response(200)
    end
  end

  describe "the token opens nothing else" do
    test "the ordinary API routes answer it 401, never data" do
      token = new_token()
      conn = fn -> as_updater(token) end

      refusals = [
        {"JSON:API read", fn -> get(conn.(), "/api/json/pages") end},
        {"content API", fn -> get(conn.(), "/api/content/pages") end},
        {"site", fn -> get(conn.(), "/api/site") end},
        {"search", fn -> get(conn.(), "/api/search?q=kiln") end},
        {"change feed", fn -> get(conn.(), "/api/feed") end},
        {"posture", fn -> get(conn.(), "/api/security/posture") end},
        {"plugin health", fn -> get(conn.(), "/api/security/plugin-health") end},
        {"GraphQL", fn -> post_json(conn.(), "/gql", %{query: "{ __typename }"}) end},
        {"MCP",
         fn ->
           post_json(conn.(), "/mcp", %{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{}})
         end},
        {"key rotation", fn -> post(conn.(), "/api/keys/rotate") end}
      ]

      for {what, request} <- refusals do
        answered = request.()
        assert answered.status == 401, "#{what} answered #{answered.status}"
        refute answered.resp_body =~ "\"data\"", what
      end
    end

    test "and an API key or a JWT opens no updater route, a platform admin's included" do
      admin = user(:admin)
      request!()

      for credential <- [api_key(:admin, :read_write), api_key(:editor, :read), jwt(admin)],
          route <- routes(authorized(build_conn(), credential)) do
        conn = route.()
        assert error_code(conn, 401) == "invalid_updater_token"
        refute conn.resp_body =~ "target_version"
      end
    end
  end
end
