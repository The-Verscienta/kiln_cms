defmodule KilnCMSWeb.BridgeSocketTest do
  @moduledoc """
  The visual-editing live-preview push socket (#355): connect authorization
  (draft visibility follows the preview token, or the API key) and forwarding of
  `{:preview_update, …}` broadcasts as JSON frames.
  """
  # async: false — one test toggles the global `:visual_editing_enabled` config.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.PreviewToken
  alias KilnCMSWeb.BridgeSocket
  alias KilnCMSWeb.PreviewLive

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "bs-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp key(owner) do
    k =
      Accounts.mint_api_key!(
        owner.id,
        "bs",
        DateTime.add(DateTime.utc_now(), 30, :day),
        %{access: :read},
        actor: user(:admin)
      )

    Ash.Resource.get_metadata(k, :plaintext_api_key)
  end

  # The minted `%ApiKey{}` record alongside its one-time plaintext: the record
  # is what a test writes to directly (`Ash.Seed.update!`) to expire or revoke
  # the key without running an action, and the plaintext is what connects.
  defp api_key_for(owner) do
    k =
      Accounts.mint_api_key!(
        owner.id,
        "bs",
        DateTime.add(DateTime.utc_now(), 30, :day),
        %{access: :read},
        actor: user(:admin)
      )

    {k, Ash.Resource.get_metadata(k, :plaintext_api_key)}
  end

  defp draft(admin) do
    KilnCMS.CMS.create_post!(
      %{title: "Draft", slug: "bs-#{System.unique_integer([:positive])}"},
      actor: admin
    )
  end

  # A preview token signed at `signed_at` (unix seconds) — the only way to hold
  # one that is about to lapse, or already has, without waiting 15 minutes. The
  # salt and claim shape are `PreviewToken.sign/1`'s.
  defp token_signed_at(record, signed_at) do
    Phoenix.Token.sign(
      KilnCMSWeb.Endpoint,
      "content preview",
      %{type: ContentTypes.type_name_for(record), id: record.id, org_id: record.org_id},
      signed_at: signed_at
    )
  end

  defp expired_token(record),
    do: token_signed_at(record, System.system_time(:second) - PreviewToken.max_age_seconds() - 1)

  # `victim`'s claims under `signed`'s signature: what an attacker holding a
  # token for one document writes to reach another.
  defp forge(signed, victim) do
    [protected, _payload, signature] = String.split(signed, ".")
    [_, payload, _] = String.split(victim, ".")
    Enum.join([protected, payload, signature], ".")
  end

  defp connect_with_token(type, id, token, extra \\ %{}) do
    BridgeSocket.connect(
      Map.merge(%{params: %{"type" => type, "id" => id, "preview_token" => token}}, extra)
    )
  end

  test "an editor key can connect to a draft and receives forwarded preview updates" do
    admin = user(:admin)
    post = draft(admin)

    assert {:ok, state} =
             BridgeSocket.connect(%{
               params: %{"type" => "post", "id" => post.id, "api_key" => key(admin)}
             })

    # The actor rides along so `init/1` can subscribe to that user's eviction
    # topic — this socket is a raw transport with no `id/1` callback, so it has
    # to listen for its own disconnect (#675) — and the org so the periodic
    # re-check re-reads the document under the tenant it was authorized against
    # (#775).
    assert %{type: "post", id: id, actor: %{id: actor_id}, org: %{}} = state
    assert id == post.id
    assert actor_id == admin.id

    # init subscribes THIS process to the editor's preview topic.
    assert {:ok, ^state} = BridgeSocket.init(state)

    payload = %{title: "New title", excerpt: false, blocks: []}

    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      PreviewLive.topic("post", post.id),
      {:preview_update, payload}
    )

    assert_receive {:preview_update, ^payload}, 2_000

    assert {:push, {:text, json}, ^state} =
             BridgeSocket.handle_info({:preview_update, payload}, state)

    assert %{
             "event" => "update",
             "type" => "post",
             "id" => id,
             "title" => "New title",
             "excerpt" => nil
           } =
             Jason.decode!(json)

    assert id == post.id
  end

  test "a dynamic-type entry connects and receives forwarded updates (#355 tail)" do
    admin = user(:admin)

    definition =
      KilnCMS.CMS.create_type_definition!(
        %{name: "bs#{System.unique_integer([:positive])}", label: "BS"},
        actor: admin
      )

    entry =
      KilnCMS.CMS.ContentTypes.create!(
        definition.name,
        %{title: "Entry", slug: "bs-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    # The bridge connects with the dynamic type NAME — the same value the entry
    # editor uses as its `kind`, so the preview topic matches.
    assert {:ok, state} =
             BridgeSocket.connect(%{
               params: %{"type" => definition.name, "id" => entry.id, "api_key" => key(admin)}
             })

    assert {:ok, ^state} = BridgeSocket.init(state)

    payload = %{title: "Edited", excerpt: false, blocks: []}

    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      PreviewLive.topic(definition.name, entry.id),
      {:preview_update, payload}
    )

    assert_receive {:preview_update, ^payload}, 2_000

    assert {:push, {:text, json}, ^state} =
             BridgeSocket.handle_info({:preview_update, payload}, state)

    assert %{"event" => "update", "type" => type, "title" => "Edited"} = Jason.decode!(json)
    assert type == definition.name
  end

  test "an anonymous connection is refused for a draft but allowed once published" do
    admin = user(:admin)
    post = draft(admin)

    # No key → anonymous → a draft is not readable → refuse.
    assert :error = BridgeSocket.connect(%{params: %{"type" => "post", "id" => post.id}})

    KilnCMS.CMS.publish_post!(post, %{}, actor: admin)

    assert {:ok, _} = BridgeSocket.connect(%{params: %{"type" => "post", "id" => post.id}})
  end

  # The broadcast carries the editor's UNSAVED title and excerpt. A published
  # row is world-readable, so an anonymous watcher passes the connect check;
  # it must get the signal to re-fetch, not the next headline.
  test "an anonymous or viewer watcher of a published document gets the bare signal" do
    admin = user(:admin)
    post = draft(admin)
    KilnCMS.CMS.publish_post!(post, %{}, actor: admin)
    payload = %{title: "Unannounced headline", excerpt: "Embargoed", blocks: []}

    for params <- [
          %{"type" => "post", "id" => post.id},
          %{"type" => "post", "id" => post.id, "api_key" => key(user(:viewer))}
        ] do
      assert {:ok, state} = BridgeSocket.connect(%{params: params})

      assert {:push, {:text, json}, ^state} =
               BridgeSocket.handle_info({:preview_update, payload}, state)

      assert Jason.decode!(json) == %{"event" => "update", "type" => "post", "id" => post.id}
      refute json =~ "Unannounced"
      refute json =~ "Embargoed"
    end

    # An editor's key still gets the fields.
    assert {:ok, state} =
             BridgeSocket.connect(%{
               params: %{"type" => "post", "id" => post.id, "api_key" => key(admin)}
             })

    assert {:push, {:text, json}, ^state} =
             BridgeSocket.handle_info({:preview_update, payload}, state)

    assert %{"title" => "Unannounced headline"} = Jason.decode!(json)
  end

  test "unknown type or missing params are refused" do
    assert :error =
             BridgeSocket.connect(%{params: %{"type" => "bogus", "id" => Ash.UUID.generate()}})

    assert :error = BridgeSocket.connect(%{params: %{"type" => "post"}})
    assert :error = BridgeSocket.connect(%{params: %{}})
  end

  test "refused when visual editing is disabled" do
    admin = user(:admin)
    post = draft(admin)
    Application.put_env(:kiln_cms, :visual_editing_enabled, false)
    on_exit(fn -> Application.delete_env(:kiln_cms, :visual_editing_enabled) end)

    assert :error =
             BridgeSocket.connect(%{
               params: %{"type" => "post", "id" => post.id, "api_key" => key(admin)}
             })
  end

  describe "preview tokens" do
    test "a token minted for the draft connects with no actor and streams its updates" do
      admin = user(:admin)
      post = draft(admin)

      {:ok, %{token: token}} =
        PreviewToken.mint(:post, post.id, actor: admin, tenant: post.org_id)

      assert {:ok, state} = connect_with_token("post", post.id, token)
      assert %{type: "post", actor: nil, org: %{}} = state
      assert state.id == post.id

      # Kept for the re-check, but never where an inspected or crash-reported
      # state would print it.
      assert is_function(state.preview_token, 0)
      refute inspect(state) =~ token

      assert {:ok, ^state} = BridgeSocket.init(state)

      payload = %{title: "Token-watched", excerpt: false, blocks: []}

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        PreviewLive.topic("post", post.id),
        {:preview_update, payload}
      )

      assert_receive {:preview_update, ^payload}, 2_000

      assert {:push, {:text, json}, ^state} =
               BridgeSocket.handle_info({:preview_update, payload}, state)

      assert %{"event" => "update", "title" => "Token-watched"} = Jason.decode!(json)
    end

    test "a dynamic-type entry's token names its type and connects" do
      admin = user(:admin)

      definition =
        KilnCMS.CMS.create_type_definition!(
          %{name: "bt#{System.unique_integer([:positive])}", label: "BT"},
          actor: admin
        )

      entry =
        ContentTypes.create!(
          definition.name,
          %{title: "Entry", slug: "bt-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      assert {:ok, %{type: type}} =
               connect_with_token(definition.name, entry.id, PreviewToken.sign(entry))

      assert type == definition.name
    end

    test "a token for another document, or another type, is refused" do
      admin = user(:admin)
      post = draft(admin)
      other = draft(admin)
      token = PreviewToken.sign(post)

      assert :error = connect_with_token("post", other.id, token)
      assert :error = connect_with_token("page", post.id, token)

      # The negative control: the same token on its own document.
      assert {:ok, _} = connect_with_token("post", post.id, token)
    end

    test "an expired token is refused" do
      post = draft(user(:admin))

      assert :error = connect_with_token("post", post.id, expired_token(post))
    end

    test "a tampered token is refused" do
      admin = user(:admin)
      mine = draft(admin)
      theirs = draft(admin)

      # A genuine token for `mine` with its claims swapped for `theirs`: the
      # signature no longer covers the payload.
      forged = forge(PreviewToken.sign(mine), PreviewToken.sign(theirs))

      assert :error = connect_with_token("post", theirs.id, forged)
      assert :error = connect_with_token("post", theirs.id, "garbage")
    end

    test "a token is the only credential consulted when present" do
      # A bad token next to a good key is a refusal, not a quiet fall back to
      # the key: a front end whose token lapsed must find out.
      admin = user(:admin)
      post = draft(admin)

      assert :error =
               BridgeSocket.connect(%{
                 params: %{
                   "type" => "post",
                   "id" => post.id,
                   "preview_token" => expired_token(post),
                   "api_key" => key(admin)
                 }
               })

      # Nor to an anonymous read of a document that is public anyway.
      KilnCMS.CMS.publish_post!(post, %{}, actor: admin)
      assert :error = connect_with_token("post", post.id, expired_token(post))
    end

    test "a token minted on another site is refused on this host (#336)" do
      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Org BT",
          slug: "bt-org-#{System.unique_integer([:positive])}",
          status: :active
        })

      post =
        KilnCMS.CMS.create_post!(
          %{title: "Other-site", slug: "bt-t-#{System.unique_integer([:positive])}"},
          actor: user(:admin),
          tenant: org
        )

      token = PreviewToken.sign(post)

      # The default host serves the default org, which is not the token's.
      assert :error = connect_with_token("post", post.id, token)

      uri = URI.parse("wss://#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}/ws/bridge")

      assert {:ok, %{org: %{id: org_id}}} =
               connect_with_token("post", post.id, token, %{connect_info: %{uri: uri}})

      assert org_id == org.id
    end
  end

  describe "periodic re-authorization (#775)" do
    setup do
      previous = Application.get_env(:kiln_cms, :socket_reauth_interval_ms)
      Application.put_env(:kiln_cms, :socket_reauth_interval_ms, 50)

      on_exit(fn ->
        case previous do
          nil -> Application.delete_env(:kiln_cms, :socket_reauth_interval_ms)
          value -> Application.put_env(:kiln_cms, :socket_reauth_interval_ms, value)
        end
      end)

      :ok
    end

    test "init schedules the check, and a still-authorized stream survives it" do
      # A raw transport handles its own messages, so the timer lands here and
      # `handle_info/2` is called directly — the same path the WebSock adapter
      # takes. The negative control first: nothing about this connection has
      # changed, so it keeps streaming.
      admin = user(:admin)
      post = draft(admin)

      assert {:ok, state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => key(admin)}
               })

      assert {:ok, state} = BridgeSocket.init(state)
      assert_receive :reauthorize, 1_000
      assert {:ok, state} = BridgeSocket.handle_info(:reauthorize, state)

      # And it rescheduled, rather than checking once and going quiet.
      assert_receive :reauthorize, 1_000
      assert {:ok, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end

    test "a stream stops when its actor's grant is narrowed, with nothing evicting" do
      # `Ash.Seed.update!` writes the row directly, so no action runs and
      # `SessionEviction` never fires. The demoted account can no longer read a
      # draft, and the stream that was pushing it one stops.
      admin = user(:admin)
      post = draft(admin)

      assert {:ok, state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => key(admin)}
               })

      assert {:ok, state} = BridgeSocket.init(state)

      Ash.Seed.update!(admin, %{role: :viewer})

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end

    test "an ANONYMOUS stream stops when the document stops being public" do
      # The case eviction can never reach: an anonymous watcher holds no grant to
      # revoke, so a document unpublished under an open stream kept being pushed
      # to them until the tab closed. Only the document-side re-read catches it.
      admin = user(:admin)
      post = draft(admin) |> then(&KilnCMS.CMS.publish_post!(&1, %{}, actor: admin))

      assert {:ok, state} = BridgeSocket.connect(%{params: %{"type" => "post", "id" => post.id}})
      assert state.actor == nil

      assert {:ok, state} = BridgeSocket.init(state)

      Ash.Seed.update!(post, %{state: :draft})

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end

    test "a stream stops when its own API key EXPIRES mid-socket, with nothing evicting (#3521)" do
      # Expiry fires no action and so no `SessionEviction` — nothing broadcasts.
      # `Ash.Seed.update!` writes `expires_at` straight to the row, exactly as a
      # key that simply ran out its clock would. The owner is unchanged and could
      # still read the draft, so only re-verifying the KEY (not just the user)
      # catches this: it is the headline of #3521.
      admin = user(:admin)
      post = draft(admin)
      {record, plaintext} = api_key_for(admin)

      assert {:ok, state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => plaintext}
               })

      assert {:ok, state} = BridgeSocket.init(state)

      Ash.Seed.update!(record, %{expires_at: DateTime.add(DateTime.utc_now(), -1, :minute)})

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end

    test "a stream stops when its own API key is revoked by a path that broadcasts nothing (#3521)" do
      # A `revoked_at` written straight to the row bypasses the `:revoke` action,
      # so `Changes.EvictSessions` never fires and no "disconnect" reaches this
      # process — the subscription from `init/1` would hear it if one did. The
      # periodic re-check is the only thing that closes the stream.
      admin = user(:admin)
      post = draft(admin)
      {record, plaintext} = api_key_for(admin)

      assert {:ok, state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => plaintext}
               })

      assert {:ok, state} = BridgeSocket.init(state)

      Ash.Seed.update!(record, %{revoked_at: DateTime.utc_now()})

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)

      # Nothing evicted: no broadcast was the whole point of using a direct write.
      refute_received %Phoenix.Socket.Broadcast{event: "disconnect"}
    end

    test "a still-valid API key whose :valid needs the owner loaded is NOT closed (#3521)" do
      # The re-check re-reads the key and requires `:valid` — a calculation that
      # reads `user.anonymized_at`. If `Accounts.get_api_key(load: [:valid])` did
      # not auto-load that relationship a genuinely valid key would be wrongly
      # refused and the stream wrongly closed. This proves it does: an unchanged,
      # unexpired, unrevoked key on a non-erased owner survives the tick.
      admin = user(:admin)
      post = draft(admin)
      {_record, plaintext} = api_key_for(admin)

      assert {:ok, state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => plaintext}
               })

      assert {:ok, state} = BridgeSocket.init(state)

      assert_receive :reauthorize, 1_000
      assert {:ok, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end
  end

  describe "periodic re-authorization of a preview token (#775)" do
    setup do
      previous = Application.get_env(:kiln_cms, :socket_reauth_interval_ms)
      Application.put_env(:kiln_cms, :socket_reauth_interval_ms, 50)

      on_exit(fn ->
        case previous do
          nil -> Application.delete_env(:kiln_cms, :socket_reauth_interval_ms)
          value -> Application.put_env(:kiln_cms, :socket_reauth_interval_ms, value)
        end
      end)

      :ok
    end

    test "the stream survives the check while its token is live, and closes once it lapses" do
      # A live token passes the connect and the re-check; once the token the
      # stream holds has lapsed, the next re-check stops it. Without the
      # re-check a leaked token would stream until the tab closed.
      #
      # The lapse is driven, not waited for (#1892): the stream's held token is
      # replaced by one for the same document already past its age, which is
      # what the re-check sees when the clock runs out. An earlier version
      # minted a token with "two seconds left" and slept into the lapse, which
      # left as little as one second for the connect and first re-check and
      # failed under a loaded suite.
      post = draft(user(:admin))

      assert {:ok, state} = connect_with_token("post", post.id, PreviewToken.sign(post))
      assert {:ok, state} = BridgeSocket.init(state)

      assert_receive :reauthorize, 1_000
      assert {:ok, state} = BridgeSocket.handle_info(:reauthorize, state)

      lapsed = expired_token(post)
      state = %{state | preview_token: fn -> lapsed end}

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end

    test "the stream stops when the document it names is gone" do
      admin = user(:admin)
      post = draft(admin)

      assert {:ok, state} = connect_with_token("post", post.id, PreviewToken.sign(post))
      assert {:ok, state} = BridgeSocket.init(state)

      KilnCMS.CMS.destroy_post!(post, actor: admin)

      assert_receive :reauthorize, 1_000
      assert {:stop, :normal, _state} = BridgeSocket.handle_info(:reauthorize, state)
    end
  end

  describe "tenant scoping (#336)" do
    @tag :console_host_declared
    test "connect is scoped to the connecting host's org" do
      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Org BS",
          slug: "bs-org-#{System.unique_integer([:positive])}",
          status: :active
        })

      admin = user(:admin)

      post =
        KilnCMS.CMS.create_post!(
          %{title: "Other-site", slug: "bs-t-#{System.unique_integer([:positive])}"},
          actor: admin,
          tenant: org
        )

      k = key(admin)

      # No connect host (or the default host) resolves the default org — the
      # other org's document is invisible, so the socket is refused.
      assert :error =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => k}
               })

      # The owning org's subdomain host resolves it.
      uri = URI.parse("wss://#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}/ws/bridge")

      assert {:ok, _state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => k},
                 connect_info: %{uri: uri}
               })
    end
  end

  describe "the join budget (threat-model item 11's /ws/* gap)" do
    test "connect/1 charges the bridge_join budget first, refusing an over-budget address before authorization runs" do
      KilnCMS.RateLimitHelpers.restore_limits_on_exit()
      # A window that opened as the test started (#3651, as #3636 did for
      # `:gql_join`): at the shipped one-minute scale a minute boundary between
      # the two connects lets the second one through.
      KilnCMS.RateLimitHelpers.put_limit(
        :bridge_join,
        1,
        KilnCMS.Test.BudgetWindow.fresh_window_ms()
      )

      admin = user(:admin)
      post = draft(admin)
      k = key(admin)
      address = KilnCMS.RateLimitHelpers.client_address()
      connect_info = %{peer_data: %{address: address, port: 111, ssl_cert: nil}, x_headers: []}

      assert {:ok, _state} =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => k},
                 connect_info: connect_info
               })

      # Same address, second attempt: over budget, refused before the api_key
      # is even checked (a bogus key here would also refuse — the budget has
      # to be the reason, so the key stays valid).
      assert :error =
               BridgeSocket.connect(%{
                 params: %{"type" => "post", "id" => post.id, "api_key" => k},
                 connect_info: connect_info
               })
    end
  end

  # #2494, ADR 0115: on Fly.io the peer is Fly's proxy, and the endpoint copies
  # `fly-client-ip` into `x-kiln-client-ip`, the only kind of header a socket
  # handshake sees. The connect's per-address checks key on that client.
  describe "the client address on a platform proxy (#2494)" do
    setup do
      KilnCMS.RateLimitHelpers.restore_limits_on_exit()

      KilnCMS.RateLimitHelpers.put_limit(
        :bridge_join,
        1,
        KilnCMS.Test.BudgetWindow.fresh_window_ms()
      )

      previous = Application.get_env(:kiln_cms, :client_ip_header)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:kiln_cms, :client_ip_header),
          else: Application.put_env(:kiln_cms, :client_ip_header, previous)
      end)

      admin = user(:admin)
      %{params: %{"type" => "post", "id" => draft(admin).id, "api_key" => key(admin)}}
    end

    defp behind_proxy(proxy, client),
      do: %{
        peer_data: %{address: proxy, port: 111, ssl_cert: nil},
        x_headers: [{"x-kiln-client-ip", client}]
      }

    test "two clients behind one Fly proxy are budgeted apart", %{params: params} do
      Application.put_env(:kiln_cms, :client_ip_header, {:header, "fly-client-ip"})
      proxy = KilnCMS.RateLimitHelpers.client_address()

      [a, b] =
        for _ <- 1..2,
            do: KilnCMS.RateLimitHelpers.client_address() |> :inet.ntoa() |> to_string()

      assert {:ok, _} =
               BridgeSocket.connect(%{params: params, connect_info: behind_proxy(proxy, a)})

      assert {:ok, _} =
               BridgeSocket.connect(%{params: params, connect_info: behind_proxy(proxy, b)})

      assert :error =
               BridgeSocket.connect(%{params: params, connect_info: behind_proxy(proxy, a)})
    end

    test "where nothing is trusted, a spoofed copy does not pick the bucket", %{params: params} do
      Application.delete_env(:kiln_cms, :client_ip_header)
      peer = KilnCMS.RateLimitHelpers.client_address()

      [a, b] =
        for _ <- 1..2,
            do: KilnCMS.RateLimitHelpers.client_address() |> :inet.ntoa() |> to_string()

      assert {:ok, _} =
               BridgeSocket.connect(%{params: params, connect_info: behind_proxy(peer, a)})

      assert :error = BridgeSocket.connect(%{params: params, connect_info: behind_proxy(peer, b)})
    end
  end

  # An `api_key` that does not authenticate refuses the connect (#2870) — the
  # answer HTTP gives the same key — instead of falling back to an anonymous
  # read. Every case watches a PUBLISHED document, so an anonymous fallback
  # would connect and the refusal has to be the key's doing.
  describe "an api_key that does not authenticate (#2870)" do
    @event [:kiln_cms, :api, :invalid_bearer]

    setup do
      previous = Application.get_env(:kiln_cms, KilnCMSWeb.Plugs.ApiKeyAuth)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:kiln_cms, KilnCMSWeb.Plugs.ApiKeyAuth, previous),
          else: Application.delete_env(:kiln_cms, KilnCMSWeb.Plugs.ApiKeyAuth)
      end)

      # Only this process's events: connect/1 runs here, and telemetry calls a
      # handler in the emitting process, so another module's requests never
      # reach the mailbox.
      test = self()
      id = "bridge-invalid-bearer-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        @event,
        fn e, m, meta, _ -> if self() == test, do: send(test, {e, m, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      admin = user(:admin)
      post = draft(admin) |> then(&KilnCMS.CMS.publish_post!(&1, %{}, actor: admin))
      %{admin: admin, post: post}
    end

    defp flag(on?),
      do: Application.put_env(:kiln_cms, KilnCMSWeb.Plugs.ApiKeyAuth, reject_invalid_bearer: on?)

    defp connect_with_key(id, key),
      do: BridgeSocket.connect(%{params: %{"type" => "post", "id" => id, "api_key" => key}})

    defp minted(owner, expires_at) do
      Accounts.mint_api_key!(owner.id, "bs", expires_at, %{access: :read}, actor: user(:admin))
    end

    defp plaintext(k), do: Ash.Resource.get_metadata(k, :plaintext_api_key)

    defp revoked_key do
      k = minted(user(:admin), DateTime.add(DateTime.utc_now(), 30, :day))
      Accounts.revoke_api_key!(k, actor: user(:admin))
      plaintext(k)
    end

    defp expired_key,
      do: user(:admin) |> minted(DateTime.add(DateTime.utc_now(), -1, :minute)) |> plaintext()

    # Tombstoned as erasure does, with the key left live (an account erased
    # before erasure revoked keys) — `KilnCMSWeb.ErasedOwnerApiKeyTest`'s shape.
    defp erased_owner_key do
      owner = user(:admin)
      k = minted(owner, DateTime.add(DateTime.utc_now(), 30, :day))

      Ash.Seed.update!(owner, %{
        email: "anonymized-#{owner.id}@deleted.invalid",
        name: nil,
        anonymized_at: DateTime.utc_now()
      })

      plaintext(k)
    end

    # A scope a newer release minted (#2604).
    defp unknown_scope_key do
      k = minted(user(:admin), DateTime.add(DateTime.utc_now(), 30, :day))
      KilnCMS.NewerReleaseRows.api_key_scope!(k.id)
      plaintext(k)
    end

    defp kiln_failures do
      [
        revoked: revoked_key(),
        expired: expired_key(),
        bogus: "kiln_bogus",
        erased_owner: erased_owner_key(),
        unknown_scope: unknown_scope_key()
      ]
    end

    defp jwt(lifetime) do
      {:ok, token, _} =
        AshAuthentication.Jwt.token_for_user(user(:editor), %{}, token_lifetime: lifetime)

      token
    end

    # Present but not a `kiln_` key: the stale-bearer case.
    defp other_values do
      [
        garbage: "not-a-key",
        jwt: jwt({1, :hours}),
        expired_jwt: jwt({-1, :minutes}),
        empty: "",
        list: ["x"],
        map: %{"a" => "b"}
      ]
    end

    test "a kiln_ key that fails is refused with the flag on and off, and counts nothing",
         %{post: post} do
      failures = kiln_failures()

      for on? <- [true, false], {label, key} <- failures do
        flag(on?)

        assert connect_with_key(post.id, key) == :error,
               "#{label} key connected with reject_invalid_bearer: #{on?}"
      end

      refute_received {@event, _, _}
    end

    test "any other value is refused, counted as enforced, with the flag on", %{post: post} do
      flag(true)

      for {label, value} <- other_values() do
        assert connect_with_key(post.id, value) == :error, "#{label} connected"

        assert_received {@event, %{count: 1}, %{surface: :bridge, read?: true, enforced: true}}
      end
    end

    test "with the flag off any other value connects as anonymous, counted as not enforced",
         %{admin: admin, post: post} do
      flag(false)
      unpublished = draft(admin)

      for {label, value} <- other_values() do
        assert {:ok, %{actor: nil, drafts?: false}} = connect_with_key(post.id, value),
               "#{label} did not fall back to anonymous"

        assert_received {@event, _, %{surface: :bridge, read?: true, enforced: false}}

        # Anonymous, so a draft is still out of reach.
        assert connect_with_key(unpublished.id, value) == :error
        assert_received {@event, _, %{surface: :bridge, enforced: false}}
      end
    end

    test "a valid key and no key count nothing", %{admin: admin, post: post} do
      unpublished = draft(admin)

      for on? <- [true, false] do
        flag(on?)

        # An editor's :read key sees the draft, with its unsaved fields.
        assert {:ok, %{actor: %{id: actor_id}, drafts?: true}} =
                 connect_with_key(unpublished.id, key(admin))

        assert actor_id == admin.id

        # No key: anonymous, published only.
        assert {:ok, %{actor: nil, drafts?: false}} =
                 BridgeSocket.connect(%{params: %{"type" => "post", "id" => post.id}})

        assert :error =
                 BridgeSocket.connect(%{params: %{"type" => "post", "id" => unpublished.id}})
      end

      refute_received {@event, _, _}
    end

    test "a valid key that cannot read the draft is refused there and reads what is public",
         %{admin: admin, post: post} do
      unpublished = draft(admin)
      viewer_key = key(user(:viewer))

      for on? <- [true, false] do
        flag(on?)
        assert connect_with_key(unpublished.id, viewer_key) == :error
        assert {:ok, %{actor: %{}, drafts?: false}} = connect_with_key(post.id, viewer_key)
      end

      refute_received {@event, _, _}
    end

    test "a preview_token keeps its precedence: a bad api_key beside it is never consulted",
         %{admin: admin} do
      flag(true)
      unpublished = draft(admin)

      {:ok, %{token: token}} =
        PreviewToken.mint(:post, unpublished.id, actor: admin, tenant: unpublished.org_id)

      for bad <- ["kiln_bogus", revoked_key(), "not-a-key", ["x"]] do
        assert {:ok, %{actor: nil, preview_token: reveal}} =
                 BridgeSocket.connect(%{
                   params: %{
                     "type" => "post",
                     "id" => unpublished.id,
                     "preview_token" => token,
                     "api_key" => bad
                   }
                 })

        assert is_function(reveal, 0)
      end

      refute_received {@event, _, _}
    end

    test "a preview_token that is not a string is refused, not skipped",
         %{admin: admin, post: post} do
      good_key = key(admin)

      for on? <- [true, false], token <- [["x"], %{"a" => "b"}] do
        flag(on?)

        assert :error =
                 BridgeSocket.connect(%{
                   params: %{"type" => "post", "id" => post.id, "preview_token" => token}
                 })

        # Nor does it fall through to a key that would have connected.
        assert :error =
                 BridgeSocket.connect(%{
                   params: %{
                     "type" => "post",
                     "id" => post.id,
                     "preview_token" => token,
                     "api_key" => good_key
                   }
                 })
      end
    end
  end

  describe "a key bound to its own networks (#2494)" do
    defp bound_key(owner) do
      k =
        Accounts.mint_api_key!(
          owner.id,
          "bs-bound",
          DateTime.add(DateTime.utc_now(), 30, :day),
          %{access: :read, allowed_cidrs: ["198.51.100.0/24"]},
          actor: user(:admin)
        )

      {k, Ash.Resource.get_metadata(k, :plaintext_api_key)}
    end

    defp connect_from(post, plaintext, connect_info) do
      BridgeSocket.connect(%{
        params: %{"type" => "post", "id" => post.id, "api_key" => plaintext},
        connect_info: connect_info
      })
    end

    defp peer(ip), do: %{peer_data: %{address: ip, port: 1, ssl_cert: nil}, x_headers: []}

    test "connects from inside its networks", %{} do
      admin = user(:admin)
      post = draft(admin)
      {_key, plaintext} = bound_key(admin)

      assert {:ok, _state} = connect_from(post, plaintext, peer({198, 51, 100, 4}))
    end

    test "is refused from outside, and when the socket can't see the client", %{} do
      admin = user(:admin)
      post = draft(admin)
      {key, plaintext} = bound_key(admin)

      assert :error = connect_from(post, plaintext, peer({203, 0, 113, 4}))
      assert :error = connect_from(post, plaintext, %{})

      %{rows: rows} =
        KilnCMS.Repo.query!(
          "SELECT metadata FROM security_events " <>
            "WHERE type = 'api_key_network_refused' AND target_id = $1",
          [Ecto.UUID.dump!(key.id)]
        )

      # Once per key per window, however many refusals.
      assert [[%{"surface" => "bridge"}]] = rows
    end

    test "an IPv4-mapped client is judged as IPv4, an IPv6 one on the IPv6 entries (#3942)",
         %{} do
      admin = user(:admin)
      post = draft(admin)
      {_key, plaintext} = bound_key(admin)

      # ::ffff:198.51.100.4, ::ffff:203.0.113.4, 2001:db8::1
      assert {:ok, _state} =
               connect_from(post, plaintext, peer({0, 0, 0, 0, 0, 0xFFFF, 0xC633, 0x6404}))

      assert :error = connect_from(post, plaintext, peer({0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7104}))
      assert :error = connect_from(post, plaintext, peer({0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}))
    end

    # With no client-address setting the peer is all there is, as over HTTP: a
    # forwarding header is never believed, whatever it claims (#3942).
    test "an untrusted forwarding header does not admit a key from outside", %{} do
      admin = user(:admin)
      post = draft(admin)
      {_key, plaintext} = bound_key(admin)

      proxied = %{peer({10, 0, 0, 5}) | x_headers: [{"x-forwarded-for", "198.51.100.4"}]}
      assert :error = connect_from(post, plaintext, proxied)
    end

    # The peer is inside the key's networks, so only the forwarding header (which
    # reaches a socket as the endpoint's marker, `Forwarded:` included) tells it
    # from the client (ADR 0123).
    test "a proxy the settings do not account for is refused, though its address is inside",
         %{} do
      settings = [:trusted_proxies, :client_ip_header]
      before = for key <- settings, do: {key, Application.fetch_env(:kiln_cms, key)}

      on_exit(fn ->
        for {key, value} <- before do
          case value do
            {:ok, value} -> Application.put_env(:kiln_cms, key, value)
            :error -> Application.delete_env(:kiln_cms, key)
          end
        end
      end)

      admin = user(:admin)
      post = draft(admin)
      {_key, plaintext} = bound_key(admin)
      connect = &connect_from(post, plaintext, %{peer({198, 51, 100, 4}) | x_headers: &1})

      for {proxies, header} <- [
            {["10.9.9.0/24"], nil},
            {["10.9.9.0/24", "bad"], nil},
            {["none", "10.9.9.0/24"], nil},
            {[], {:refused, "fly-client-ip", "not Fly"}},
            {["none"], {:refused, "fly-client-ip", "not Fly"}}
          ] do
        Application.put_env(:kiln_cms, :trusted_proxies, proxies)
        Application.put_env(:kiln_cms, :client_ip_header, header)

        assert :error = connect.([{"x-kiln-forwarded", "1"}])
        # The endpoint never ran.
        assert :error = connect.([])
        assert {:ok, _state} = connect.([{"x-kiln-forwarded", "0"}])
      end

      # Neither setting, or `none`: the peer stands, whatever was sent.
      Application.put_env(:kiln_cms, :client_ip_header, nil)

      for proxies <- [[], ["none"]] do
        Application.put_env(:kiln_cms, :trusted_proxies, proxies)
        assert {:ok, _state} = connect.([{"x-kiln-forwarded", "1"}])
      end
    end

    test "a refused connect does not note the key as used", %{} do
      admin = user(:admin)
      post = draft(admin)
      {key, plaintext} = bound_key(admin)
      on_exit(fn -> KilnCMS.Accounts.ApiKeyUse.forget(key.id) end)

      assert :error = connect_from(post, plaintext, peer({203, 0, 113, 4}))
      assert Accounts.get_api_key!(key.id, authorize?: false).last_used_at == nil
    end
  end
end
