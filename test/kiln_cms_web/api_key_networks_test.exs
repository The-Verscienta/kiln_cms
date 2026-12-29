defmodule KilnCMSWeb.ApiKeyNetworksTest do
  @moduledoc """
  An API key bound to its own networks (#2494, `allowed_cidrs`): the mint's
  rules, and the check on every surface a key authenticates on. From outside
  its networks the key gets exactly what an invalid key gets, is neither noted
  as used nor able to rotate, and `api_key_network_refused` is recorded once
  per key per alert window.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Repo
  alias KilnCMS.Security.ApiKeyNetwork

  @inside {198, 51, 100, 20}
  @outside {203, 0, 113, 9}

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "akn-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp days(n), do: DateTime.add(DateTime.utc_now(), n, :day)

  defp mint(attrs, owner \\ user(:viewer)) do
    Accounts.mint_api_key(owner.id, "akn", days(7), attrs, actor: user(:admin))
  end

  defp mint!(attrs, owner \\ user(:viewer)) do
    {:ok, key} = mint(attrs, owner)
    {key, Ash.Resource.get_metadata(key, :plaintext_api_key)}
  end

  defp from(ip, credential, accept \\ "application/json") do
    build_conn()
    |> Map.put(:remote_ip, ip)
    |> put_req_header("accept", accept)
    |> put_req_header("user-agent", "Networks/1.0")
    |> put_req_header("authorization", "Bearer " <> credential)
  end

  defp gql(conn) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/gql", Jason.encode!(%{query: "{ __typename }"}))
  end

  defp mcp(conn) do
    conn
    |> put_req_header("content-type", "application/json")
    |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{}}))
  end

  # The other surfaces `verify_key/3` guards, by the pipeline that runs it:
  # `:api` + `:ash_json_api`, `:feed` and `:api_spec` (#3942).
  @more_surfaces ~w(/api/json/posts /api/json/open_api /api/feed /api/graphql/schema.graphql)

  # `GET /api/feed` streams until it is told to stop, so it runs in a task
  # that is sent the deploy's shutdown message once it is live.
  defp stream_feed(conn) do
    test = self()
    ref = make_ref()
    handler = "akn-feed-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :delivery, :feed, :sse, :connect],
      fn _event, _measurements, %{stream: pid}, _config -> send(test, {ref, pid}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    task = Task.async(fn -> get(conn, "/api/feed") end)
    pid = task.pid
    assert_receive {^ref, ^pid}, 5_000
    send(pid, KilnCMSWeb.FeedStream.shutdown_message())
    Task.await(task)
  end

  defp answer(conn),
    do: {conn.status, conn.resp_body, get_resp_header(conn, "content-type")}

  defp refused_events(key_id) do
    %{rows: rows} =
      Repo.query!(
        "SELECT actor_id, ip, metadata FROM security_events " <>
          "WHERE type = 'api_key_network_refused' AND target_id = $1",
        [Ecto.UUID.dump!(key_id)]
      )

    rows
  end

  defp errors_on(error, field) do
    for %{field: ^field} = e <- Ash.Error.to_error_class(error).errors,
        do: {e.message, Map.new(Map.get(e, :vars) || [])}
  end

  describe "minting" do
    test "entries are normalised and de-duplicated; empty is the default" do
      {key, _} = mint!(%{allowed_cidrs: [" 198.51.100.9/24 ", "2001:DB8::1", "198.51.100.0/24"]})
      assert key.allowed_cidrs == ["198.51.100.0/24", "2001:db8::1/128"]

      {plain, _} = mint!(%{})
      assert plain.allowed_cidrs == []
    end

    test "too broad, loopback and garbage are refused, each named, and nothing is minted" do
      assert {:error, error} = mint(%{allowed_cidrs: ["0.0.0.0/4", "127.0.0.1", "office"]})

      assert [
               {"%{entry} is too broad", %{entry: "0.0.0.0/4"}},
               {"%{entry} includes loopback", %{entry: "127.0.0.1"}},
               {"%{entry} is not an IP address or range", %{entry: "office"}}
             ] = errors_on(error, :allowed_cidrs)
    end

    test "at most #{ApiKey.max_allowed_cidrs()} networks" do
      many = for i <- 0..ApiKey.max_allowed_cidrs(), do: "10.0.#{i}.0/24"
      assert {:error, error} = mint(%{allowed_cidrs: many})
      assert [{"at most %{max} entries", %{max: 100}}] = errors_on(error, :allowed_cidrs)
    end

    test "api_key_created records how many networks, never which" do
      # The console passes the site in the context; no site, no event.
      context = %{KilnCMS.Security.Recorder.tenant_key() => Accounts.default_org_id()}

      {:ok, key} =
        Accounts.mint_api_key(
          user(:viewer).id,
          "akn",
          days(7),
          %{allowed_cidrs: ["198.51.100.0/24", "192.0.2.0/24"]},
          actor: user(:admin),
          context: context
        )

      %{rows: [[metadata]]} =
        Repo.query!(
          "SELECT metadata FROM security_events WHERE type = 'api_key_created' AND target_id = $1",
          [Ecto.UUID.dump!(key.id)]
        )

      assert to_string(metadata["cidrs"]) == "2"
      refute inspect(metadata) =~ "198.51.100"
    end

    test "fixed at mint: no update action takes it" do
      {key, _} = mint!(%{allowed_cidrs: ["198.51.100.0/24"]})

      for action <- [:revoke, :retire_rotated, :touch_last_used] do
        changeset = Ash.Changeset.for_update(key, action, %{allowed_cidrs: []}, authorize?: false)
        refute changeset.valid?
      end
    end
  end

  describe "over HTTP" do
    setup do
      {key, plaintext} = mint!(%{allowed_cidrs: ["198.51.100.0/24"]})
      %{key: key, plaintext: plaintext}
    end

    test "from inside its networks the key works", %{plaintext: plaintext} do
      assert @inside |> from(plaintext) |> get(~p"/api/locales") |> json_response(200)
      assert %{"data" => _} = @inside |> from(plaintext) |> gql() |> json_response(200)
      assert %{"result" => _} = @inside |> from(plaintext) |> mcp() |> json_response(200)
    end

    test "from outside, every surface answers exactly what an invalid key gets", %{
      plaintext: plaintext
    } do
      bogus = "kiln_deadbeef_00"

      for accept <- ["application/json", "*/*"],
          request <- [&get(&1, ~p"/api/locales"), &gql/1, &mcp/1] do
        refused = @outside |> from(plaintext, accept) |> request.()
        invalid = @outside |> from(bogus, accept) |> request.()

        assert refused.status == 401
        assert refused.halted
        assert answer(refused) == answer(invalid)
        assert is_nil(refused.assigns[:current_user])
      end
    end

    test "from inside, the key works on JSON:API, the API docs, the feed and the SDL", %{
      plaintext: plaintext
    } do
      for path <- @more_surfaces -- ["/api/feed"] do
        conn = @inside |> from(plaintext, "*/*") |> get(path)
        assert conn.status == 200, "#{path} answered #{conn.status}"
        assert Ash.PlugHelpers.get_actor(conn), "#{path} ran without the key's owner"
      end

      stream = @inside |> from(plaintext, "text/event-stream") |> stream_feed()
      assert stream.status == 200
      assert stream.resp_body =~ "event: ready"
      assert Ash.PlugHelpers.get_actor(stream)
    end

    test "a refusal whose owner's site can't be read is in no site's log", %{
      key: key,
      plaintext: plaintext
    } do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          KilnCMS.Test.FailingReads.error_reads(:org_membership, fn ->
            assert (@outside |> from(plaintext) |> get("/api/json/pages")).status == 401
          end)
        end)

      assert refused_events(key.id) == []
      assert log =~ "api_key_network_refused for API key #{key.id} (surface api) not recorded"
    end

    test "from outside, those surfaces answer exactly what an invalid key gets", %{
      key: key,
      plaintext: plaintext
    } do
      test = self()
      handler = "akn-refused-#{System.unique_integer([:positive])}"

      # Runs in the requesting process, so other tests' refusals are skipped.
      :telemetry.attach(
        handler,
        [:kiln_cms, :security, :api_key_network_refused],
        fn _event, _measurements, metadata, _config ->
          if self() == test, do: send(test, {:network_refused, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      for {path, result} <- Enum.zip(@more_surfaces, [:noted, :debounced, :debounced, :debounced]) do
        refused = @outside |> from(plaintext, "*/*") |> get(path)
        assert_received {:network_refused, %{surface: :api, result: ^result}}
        invalid = @outside |> from("kiln_deadbeef_00", "*/*") |> get(path)

        assert refused.status == 401, "#{path} answered #{refused.status}"
        assert refused.halted
        assert answer(refused) == answer(invalid)
        assert is_nil(Ash.PlugHelpers.get_actor(refused))
      end

      assert [[nil, "203.0.113.9", %{"surface" => "api"}]] = refused_events(key.id)
    end

    test "a refused request is not noted as the key's use", %{key: key, plaintext: plaintext} do
      on_exit(fn -> KilnCMS.Accounts.ApiKeyUse.forget(key.id) end)
      assert @outside |> from(plaintext) |> get(~p"/api/locales") |> Map.get(:status) == 401
      assert Accounts.get_api_key!(key.id, authorize?: false).last_used_at == nil
    end

    test "the refusal is recorded once per window, with no actor and no entries", %{
      key: key,
      plaintext: plaintext
    } do
      for _ <- 1..3, do: @outside |> from(plaintext) |> get(~p"/api/locales")

      assert [[nil, "203.0.113.9", metadata]] = refused_events(key.id)
      assert metadata == %{"name" => "akn", "surface" => "api"}
    end

    test "an unbound key works from anywhere" do
      {_key, plaintext} = mint!(%{})
      assert @outside |> from(plaintext) |> get(~p"/api/locales") |> json_response(200)
    end
  end

  # A dual-stack listener hands an IPv4 client over as `::ffff:a.b.c.d` (#3942).
  describe "over HTTP, by address family" do
    defp status(ip, plaintext),
      do: ip |> from(plaintext) |> get(~p"/api/locales") |> Map.get(:status)

    test "an IPv4-mapped client is judged as the IPv4 address it carries" do
      {_key, plaintext} = mint!(%{allowed_cidrs: ["198.51.100.0/24"]})

      # ::ffff:198.51.100.20 and ::ffff:203.0.113.9
      assert status({0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6414}, plaintext) == 200
      assert status({0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7109}, plaintext) == 401

      # Only the mapped form counts: the same 32 bits in another IPv6 address
      # (::198.51.100.20, 2001:db8::c633:6414) are not that IPv4 client.
      assert status({0, 0, 0, 0, 0, 0, 0xC633, 0x6414}, plaintext) == 401
      assert status({0x2001, 0xDB8, 0, 0, 0, 0, 0xC633, 0x6414}, plaintext) == 401
    end

    test "an entry written in the mapped form admits the IPv4 client, either way it arrives" do
      {key, plaintext} = mint!(%{allowed_cidrs: ["::ffff:198.51.100.0/120"]})
      assert key.allowed_cidrs == ["198.51.100.0/24"]

      assert status(@inside, plaintext) == 200
      assert status({0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6414}, plaintext) == 200
      assert status(@outside, plaintext) == 401
    end

    test "an IPv6 client is judged on the IPv6 entries" do
      {key, plaintext} = mint!(%{allowed_cidrs: ["2001:db8:1::/48"]})

      assert status({0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}, plaintext) == 200
      assert status({0x2001, 0xDB8, 2, 0, 0, 0, 0, 1}, plaintext) == 401
      assert [[nil, "2001:db8:2::1", _metadata]] = refused_events(key.id)

      # A key with no IPv4 entry admits no IPv4 client, plain or mapped.
      assert status(@inside, plaintext) == 401
      assert status({0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6414}, plaintext) == 401
    end
  end

  describe "rotating (POST /api/keys/rotate)" do
    defp bound_draft_key do
      mint!(%{
        access: :draft_write,
        rotatable_until: days(90),
        allowed_cidrs: ["198.51.100.0/24"]
      })
    end

    test "from outside its networks it is refused as an invalid key and stays live" do
      {key, plaintext} = bound_draft_key()

      conn = @outside |> from(plaintext) |> post("/api/keys/rotate")
      invalid = @outside |> from("kiln_deadbeef_00") |> post("/api/keys/rotate")

      assert conn.status == 401
      assert answer(conn) == answer(invalid)
      assert is_nil(Accounts.get_api_key!(key.id, authorize?: false).revoked_at)
      assert [[nil, "203.0.113.9", %{"surface" => "rotate"}]] = refused_events(key.id)
    end

    test "from inside, the successor is bound to the same networks" do
      {key, plaintext} = bound_draft_key()

      assert %{"data" => %{"id" => successor_id}} =
               @inside |> from(plaintext) |> post("/api/keys/rotate") |> json_response(201)

      successor = Accounts.get_api_key!(successor_id, authorize?: false)
      assert successor.allowed_cidrs == key.allowed_cidrs
    end
  end

  describe "ApiKeyNetwork.check/2" do
    test "judges keys only; a bound key with no address is refused" do
      {_key, plaintext} = mint!(%{allowed_cidrs: ["198.51.100.0/24"]})
      {:ok, actor} = Accounts.actor_from_api_key(plaintext)

      assert ApiKeyNetwork.check(actor, @inside) == :ok
      assert ApiKeyNetwork.check(actor, @outside) == :refused
      assert ApiKeyNetwork.check(actor, nil) == :refused
      assert ApiKeyNetwork.check(user(:admin), @outside) == :ok
      assert ApiKeyNetwork.check(nil, nil) == :ok
    end
  end
end
