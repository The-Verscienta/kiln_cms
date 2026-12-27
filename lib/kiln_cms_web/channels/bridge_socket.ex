defmodule KilnCMSWeb.BridgeSocket do
  @moduledoc """
  Live-preview push for the visual-editing bridge (#355).

  A raw `Phoenix.Socket.Transport` WebSocket (not a `Phoenix.Channel`) so the
  dependency-free `priv/static/bridge.js` can consume it with a plain
  `new WebSocket(...)` and JSON frames — no Phoenix JS client required. One
  connection watches one document:

      wss://<host>/ws/bridge?type=post&id=<uuid>&preview_token=<token>
      wss://<host>/ws/bridge?type=post&id=<uuid>&api_key=kiln_…

  On connect it authorizes the watcher to **read** that document (so a draft is
  never pushed to someone who couldn't fetch it), by one of three credentials —
  a preview token, an API key, or none — and subscribes to the same
  `content_preview:<type>:<id>` PubSub topic the structured editor broadcasts on
  (`ContentEditorLive.broadcast_preview/1`). Each `{:preview_update, payload}` is
  forwarded as a `{"event":"update", …}` JSON frame; the bridge fires its
  `onUpdate` callback so the external front end re-fetches the annotated preview
  and re-renders. Origin is gated by the shared `CORS_ORIGINS` allowlist
  (`check_origin` in the endpoint); the whole surface is off when
  `VISUAL_EDITING_ENABLED=false`.

  Works for every content type — compiled (page/post) and the dynamic entry
  tier alike — since the topic is keyed by the public type name (`ct.type`), the
  same value the editor broadcasts with.

  ## Credentials

    * **`preview_token`** (recommended for a browser) — a `KilnCMS.CMS.PreviewToken`
      minted for *this* document. It admits the connection only when it
      verifies and its claims name the requested `type` and `id` and the
      connecting host's org; there is no actor behind it, so the read that
      confirms the document exists is a system read (`authorize?: false`),
      the grant being the signature. When `preview_token` is present it is the
      only credential consulted: a bad one refuses the connect rather than
      falling back to `api_key` or to an anonymous read, and so does one that
      is not a string (`preview_token[]=…`).
    * **`api_key`** — authenticated to its owning user, whose read policy
      decides. A key that does not authenticate refuses the connect rather
      than falling back to an anonymous read (#2870), the answer HTTP gives
      the same key: a `kiln_…` key that is unknown, revoked, expired, owned by
      an erased account or scoped beyond this release is refused always, as
      `KilnCMSWeb.Plugs.ApiKeyAuth` refuses it on `/api/*`. Any other value
      (a JWT, garbage, an empty string, a list) is the stale-bearer case: it
      emits `[:kiln_cms, :api, :invalid_bearer]` with `surface: :bridge` and is
      refused unless `KILN_API_REJECT_INVALID_BEARER=false`, under which it
      connects as anonymous. The key is never logged or kept.
      A key bound to its own networks (#2494) is refused, as an invalid key
      is, from an address outside them, judged at connect on
      `KilnCMSWeb.Plugs.ClientIp.socket_client/2`
      (`KilnCMS.Security.ApiKeyNetwork`); a socket that cannot see the client
      refuses it too.
    * **none** — anonymous: published documents only.

  ## The connect check runs again, periodically (#775)

  Same shape as `KilnCMSWeb.CollabChannel`, lower stakes: this streams reads
  rather than accepting writes, so there is no damage-done bound to enforce and
  no update count — just the timer. It re-runs `authorize_read/4` against a
  reloaded actor on the same interval the collab room uses, and stops the
  connection when it no longer passes.

  What it catches that `KilnCMS.Accounts.SessionEviction` cannot: an
  authorization change nobody wired an eviction into, and — the one that matters
  most here — a change to the *document*. A draft that is archived, locked or
  moved out of the watcher's audience under an open stream otherwise keeps being
  pushed to them, because the connect check is long past. That applies to
  **anonymous** connections too, which hold no grant to revoke and so were
  entirely outside eviction's reach: a document that stops being public keeps
  streaming to whoever was already watching.

  The plaintext API key is deliberately **not** kept in the socket state: a
  crash report prints a transport's state, which would put a live credential in
  the logs. The credential *metadata* is carried across the reload instead, so
  the key's own scope (`using_api_key?` and the connect-time `ApiKey` record
  that `Checks.ApiKeyWithoutWriteAccess` reads) means the same thing on the
  re-check as it did at connect, rather than the reloaded struct quietly
  presenting as a session actor — and the record's `id` is what the re-check
  re-reads the key by, never plaintext.

  That re-read is why the key, not just its owner, is re-verified on every tick.
  Revoking a key *is* wired to eviction — `KilnCMS.Accounts.ApiKey`'s `:revoke`
  broadcasts `"disconnect"` after commit, and `:rotate` runs its own eviction
  after its commit — so a key dropped through either action normally has its
  sockets closed the moment it happens. What those paths miss, and the re-check
  now closes within one interval, is a key that goes invalid with **no**
  broadcast behind it: plain **expiry**, which runs no action and so fires no
  eviction at all; a `revoked_at` written straight to the row by a seed, a
  migration or a bare `Ash.update` that runs no action; and an eviction
  broadcast lost crossing nodes. On each tick the key is re-read fresh by id and
  run through the same `:valid` calculation `User.valid_api_keys` filters
  sign-in on (revoked, expired, owner erased, or scoped beyond this release),
  and the connection closes the moment it stops being valid — the bridge
  counterpart of the `/ws/gql` row re-read (#3463). `reload_actor/1` carrying
  the stale connect-time struct forward is exactly why re-reading the row is
  necessary rather than reading `expires_at`/`revoked_at` off what we hold.

  A **preview-token** connection has no actor to reload and no grant eviction
  could revoke, so its re-check is the token itself: it is verified again on
  every tick, against the same document and org, and the connection closes
  once it no longer verifies. A token lives 15 minutes
  (`KilnCMS.CMS.PreviewToken.max_age_seconds/0`), so a leaked one streams for
  at most that plus one interval — never for as long as a tab stays open.
  `bridge.js` reconnects with whatever token it holds by then, which is how a
  front end that re-minted (`KilnBridge.setPreviewToken/1`) keeps streaming.

  Unlike the API key, the token *is* kept in the state — it has to be, to be
  re-verified — but only behind a zero-arity closure, which an inspected or
  crash-reported state prints as `#Function<…>` rather than the credential.
  """
  @behaviour Phoenix.Socket.Transport

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.PreviewGrant
  alias KilnCMSWeb.Plugs.ApiKeyAuth
  alias KilnCMSWeb.PreviewLive
  alias KilnCMSWeb.SocketReauth

  @impl true
  def child_spec(_opts), do: :ignore

  @impl true
  def connect(%{params: params} = info) do
    # Charged first, ahead of every other check (threat-model item 11's
    # `/ws/*` gap — see `KilnCMSWeb.SocketJoinBudget`): a connect this
    # deployment is about to refuse anyway still cost a handshake, so it
    # still has to count.
    with :ok <- KilnCMSWeb.IpBlock.check_connect(:bridge, info[:connect_info] || %{}),
         :ok <- KilnCMSWeb.SocketJoinBudget.charge(:bridge_join, info[:connect_info] || %{}),
         true <- KilnCMS.VisualEditing.enabled?(),
         # The org first: a dynamic type resolves per site, so the target can
         # only be looked up once the site is known.
         {:ok, org} <- fetch_org(info),
         {:ok, ct, id} <- fetch_target(params, org),
         {:ok, credential} <-
           authorize_connect(ct, id, org, params, info[:connect_info] || %{}) do
      # The actor rides along so `init/1` can subscribe to that user's eviction
      # topic. A raw transport has no `id/1` callback, so this socket cannot be
      # dropped the way a `Phoenix.Socket` is — it has to listen for itself
      # (#675). Anonymous connections carry `nil` and subscribe to nothing: they
      # hold no grant that can be revoked.
      #
      # The org rides along too, so the periodic re-check (#775) re-reads the
      # document under the tenant this connection was authorized against rather
      # than re-deriving one from a host it can no longer see.
      #
      # A preview-token connection carries the token (behind a closure — see
      # the moduledoc) instead of an actor, for the re-check to verify again.
      {:ok,
       %{type: to_string(ct.type), id: id, org: org}
       |> Map.merge(credential)
       |> Map.put(:drafts?, drafts?(credential, org))}
    else
      _ -> :error
    end
  end

  @impl true
  def init(state) do
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, PreviewLive.topic(state.type, state.id))
    subscribe_to_eviction(actor_id(state.actor))
    {:ok, schedule_reauth(state)}
  end

  defp subscribe_to_eviction(actor_id) when is_binary(actor_id),
    do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, SessionEviction.topic(actor_id))

  defp subscribe_to_eviction(_anonymous), do: :ok

  # The client never sends anything meaningful; ignore inbound frames.
  @impl true
  def handle_in(_frame, state), do: {:ok, state}

  @impl true
  def handle_info({:preview_update, payload}, state) do
    frame = %{"event" => "update", "type" => state.type, "id" => state.id}

    {:push, {:text, Jason.encode!(with_draft_fields(frame, payload, state))}, state}
  end

  # The eviction broadcast. `Endpoint.broadcast/3` delivers a
  # `%Phoenix.Socket.Broadcast{}`, which is what a `Phoenix.Socket` acts on for
  # its own sockets — here it has to be acted on by hand, because this is a raw
  # transport (#675). Stopping the process closes the connection; the client
  # reconnects and runs the full authorization again, which is the point.
  def handle_info(%Phoenix.Socket.Broadcast{event: "disconnect"}, state),
    do: {:stop, :normal, state}

  # The periodic re-check (#775). Stopping is the same answer eviction gives —
  # the connection closes, and `priv/static/bridge.js` reconnects and runs the
  # full authorization again, which is the point. A watcher who has genuinely
  # lost the grant is refused at that connect and simply stops receiving.
  def handle_info(:reauthorize, state) do
    case reauthorize(state) do
      {:ok, state} ->
        {:ok, schedule_reauth(state)}

      :error ->
        Logger.info(
          "Bridge re-authorization refused for #{state.type}:#{state.id}, closing (#775)"
        )

        {:stop, :normal, state}
    end
  end

  def handle_info(_msg, state), do: {:ok, state}

  @impl true
  def terminate(_reason, _state), do: :ok

  # --- helpers --------------------------------------------------------------

  # The broadcast carries the editor's UNSAVED title and excerpt. A watcher who
  # could not fetch the working copy gets the bare signal instead and re-fetches
  # with its own credential: an anonymous connection to a published document
  # passes the connect check (the row is world-readable), and was being pushed
  # the next headline as it was typed.
  defp with_draft_fields(frame, payload, %{drafts?: true}) do
    Map.merge(frame, %{
      "title" => Map.get(payload, :title),
      "excerpt" => excerpt(Map.get(payload, :excerpt))
    })
  end

  defp with_draft_fields(frame, _payload, _state), do: frame

  # Draft visibility: a preview token (minted for this document by someone who
  # has it), or an actor at the editor tier on this site. Decided at connect and
  # again on every re-check, so a demotion stops the fields with it.
  defp drafts?(%{preview_token: reveal}, _org) when is_function(reveal, 0), do: true

  defp drafts?(%{actor: %{} = actor}, org),
    do: KilnCMS.Accounts.Scoping.effective_tier(actor, org) in [:editor, :admin]

  defp drafts?(_anonymous, _org), do: false

  # A presented `preview_token` is the only credential looked at — a bad one is
  # a refusal, never a quiet downgrade to the key or to an anonymous read.
  defp authorize_connect(ct, id, org, %{"preview_token" => token}, _connect_info)
       when is_binary(token) do
    with :ok <- authorize_token(ct, id, token, org) do
      {:ok, %{actor: nil, preview_token: fn -> token end}}
    end
  end

  # Nor is a `preview_token` that is not a string (`preview_token[]=x` decodes
  # to a list): it was presented, so it is refused rather than skipped in
  # favor of the key or an anonymous read.
  defp authorize_connect(_ct, _id, _org, %{"preview_token" => _not_a_token}, _connect_info),
    do: :error

  defp authorize_connect(ct, id, org, params, connect_info) do
    case authenticate(params, connect_info) do
      {:ok, actor} -> read_as(ct, id, actor, org)
      :anonymous -> read_as(ct, id, nil, org)
      :refused -> :error
    end
  end

  defp read_as(ct, id, actor, org) do
    with :ok <- authorize_read(ct, id, actor, org) do
      {:ok, %{actor: actor, preview_token: nil}}
    end
  end

  defp fetch_target(%{"type" => type, "id" => id}, org) when is_binary(type) and is_binary(id) do
    case ContentTypes.get(type, org) do
      nil -> :error
      ct -> {:ok, ct, id}
    end
  end

  defp fetch_target(_params, _org), do: :error

  # `:anonymous` reads with no actor (published-only visibility); a `kiln_…` key
  # resolves to its owning user. A presented key that does not authenticate is
  # refused (#2870), not downgraded to anonymous, so a front end holding a dead
  # key learns it instead of quietly watching only what is public:
  #
  #   * a `kiln_…` key that fails is refused always, with no telemetry — the
  #     HTTP key path (`ApiKeyAuth`'s `authenticate_key/3`) is never flag-gated
  #     either, and `KILN_API_REJECT_INVALID_BEARER` is the escape hatch for
  #     stale user JWTs (ADR 0017), not for keys;
  #   * any other value is that stale-bearer case: counted on the shared event
  #     and refused unless the flag is off, as `/ws/gql` does (#2634).
  #
  # The key itself is never logged, and never leaves this function.
  defp authenticate(%{"api_key" => "kiln_" <> _ = key}, connect_info) do
    with {:ok, actor} <- Accounts.actor_from_api_key(key),
         :ok <- check_network(actor, connect_info) do
      # Noted only once the key's networks admitted it (#2494).
      KilnCMS.Accounts.ApiKeyUse.note(actor)
      {:ok, actor}
    else
      _invalid_or_refused -> :refused
    end
  end

  defp authenticate(%{"api_key" => value}, _connect_info) do
    if ApiKeyAuth.note_invalid_bearer(bearer_value(value), :bridge, true),
      do: :refused,
      else: :anonymous
  end

  defp authenticate(_no_key, _connect_info), do: :anonymous

  # A key bound to its own networks (#2494, `KilnCMS.Security.ApiKeyNetwork`),
  # judged at connect on the address the socket can vouch for
  # (`ClientIp.socket_client/2`, ADR 0115). `nil` when it knows it cannot see
  # the client, which refuses a bound key. With neither `CLIENT_IP_HEADER` nor
  # `TRUSTED_PROXIES` in effect it is the peer, as over HTTP: behind a proxy,
  # the proxy's own address.
  defp check_network(actor, connect_info) do
    peer =
      case Map.get(connect_info, :peer_data) do
        %{address: address} -> address
        _none -> nil
      end

    ip = KilnCMSWeb.Plugs.ClientIp.socket_client(Map.get(connect_info, :x_headers) || [], peer)

    with :refused <- KilnCMS.Security.ApiKeyNetwork.check(actor, ip) do
      KilnCMS.Security.ApiKeyNetwork.refuse(
        actor,
        :bridge,
        KilnCMS.Security.Recorder.request_context(connect_info)
      )

      :refused
    end
  end

  # `api_key[]=x` decodes to a list: classified as a malformed bearer.
  defp bearer_value(value) when is_binary(value), do: value
  defp bearer_value(_not_a_string), do: ""

  defp actor_id(%{id: id}), do: id
  defp actor_id(_anonymous), do: nil

  # The actor must be able to read the document, or we refuse the socket (so a
  # draft is never streamed to someone who couldn't fetch it over HTTP). Scoped
  # to the connecting host's org (epic #336) so a socket on one site's host
  # can't watch another site's document.
  defp authorize_read(ct, id, actor, org) do
    ContentTypes.get_record!(ct.type, id, actor: actor, tenant: org)
    :ok
  rescue
    _ -> :error
  end

  # The token must verify (signature and 15-minute age) and name this document
  # — its public type name and id — on this host's org; a token for another
  # document, or one minted on another site, admits nothing here.
  defp authorize_token(ct, id, token, %{id: org_id} = org) do
    with {:ok, grant} <- PreviewGrant.verify(token, org_id),
         true <- names?(grant, to_string(ct.type), id) do
      token_read(ct, id, org)
    else
      _ -> :error
    end
  end

  defp authorize_token(_ct, _id, _token, _org), do: :error

  defp names?(%PreviewGrant{type: type, id: id}, type, id), do: true
  defp names?(_grant, _type, _id), do: false

  # The document must still exist (a trashed or deleted one stops the stream,
  # exactly as it does for an actor).
  defp token_read(ct, id, org) do
    # authorize?: false — a token connection has no actor to authorize: the
    # grant is the signature `authorize_token/4` just verified, which binds
    # this read to the ONE id an editor with draft visibility minted it for
    # (`PreviewToken.mint/3`), and the tenant is the connecting host's org,
    # which the token's `org_id` was just pinned to.
    ContentTypes.get_record!(ct.type, id, authorize?: false, tenant: org)
    :ok
  rescue
    _ -> :error
  end

  # Raw transports bypass the plug pipeline, so resolve the tenant from the
  # connect URI's host (the same source `SetTenant` uses). A missing host —
  # `connect_info` absent in tests — resolves to the default org, or refuses the
  # connection under `TENANT_STRICT_HOST` (#563). The refusal alerts (#678) —
  # from here, the decision point, not from `Tenant.fetch_org_from_connect_info/1`
  # itself.
  defp fetch_org(info) do
    # A raw transport nests connect_info one level deeper than a Phoenix.Socket.
    connect_info = info[:connect_info] || %{}

    case KilnCMSWeb.Tenant.fetch_org_from_connect_info(connect_info) do
      {:ok, org} ->
        {:ok, org}

      :error ->
        KilnCMSWeb.TenantRefusalAlert.notify(
          :bridge,
          KilnCMSWeb.Tenant.connect_info_host(connect_info)
        )

        :error

      # A failed lookup, not an unserved host: refused the same way (a socket
      # has no 503 to send) but never alerted — the alert counts hosts this
      # deployment does not serve, and this may be one it does.
      :unavailable ->
        :error
    end
  end

  defp excerpt(value) when is_binary(value), do: value
  defp excerpt(_), do: nil

  # --- periodic re-authorization (#775) --------------------------------------

  defp schedule_reauth(state) do
    Process.send_after(self(), :reauthorize, SocketReauth.interval_ms())
    state
  end

  # Re-run `connect/1`'s authorization against a reloaded actor. The content type
  # is re-resolved too, so a type deleted or renamed under an open stream stops
  # it as surely as a document that moved out of reach.
  #
  # No timer ref is kept and none is cancelled: nothing else here triggers a
  # check, so unlike the collab room this timer never needs resetting.
  #
  # A preview-token connection re-verifies its token instead — the moduledoc's
  # "a leaked token can't stream forever": once it is past its 15 minutes this
  # refuses, and the connection closes.
  defp reauthorize(%{preview_token: reveal} = state) when is_function(reveal, 0) do
    with ct when not is_nil(ct) <- ContentTypes.get(state.type, state.org),
         :ok <- authorize_token(ct, state.id, reveal.(), state.org) do
      {:ok, state}
    else
      _refused -> :error
    end
  end

  defp reauthorize(state) do
    with {:ok, actor} <- SocketReauth.reload_actor(state.actor),
         :ok <- verify_api_key(actor),
         ct when not is_nil(ct) <- ContentTypes.get(state.type, state.org),
         :ok <- authorize_read(ct, state.id, actor, state.org) do
      # A key still streaming is still in use (#2523): a long-lived socket is
      # noted on each re-check, not only at connect. Once an hour at most.
      KilnCMS.Accounts.ApiKeyUse.note(actor)

      {:ok,
       %{state | actor: actor, drafts?: drafts?(%{actor: actor, preview_token: nil}, state.org)}}
    else
      _refused -> :error
    end
  end

  # Re-verify the API key that opened the socket, if it was opened with one.
  # `reload_actor/1` reloads the owning USER but carries the connect-time
  # `%ApiKey{}` struct forward unchanged, so its `expires_at`/`revoked_at` are
  # as stale as the moment of connect: a key that lapses or is revoked mid-stream
  # would otherwise keep streaming drafts until the client reconnects. The bridge
  # counterpart of the `/ws/gql` row re-read (#3463).
  #
  # Only the key's *id* is read from the carried metadata (never plaintext); the
  # row is re-read fresh and run through the same `:valid` calculation
  # `User.valid_api_keys` filters sign-in on — revoked, expired, owner erased, or
  # scoped beyond this release. A gone, invalid or unknown key is `:error`, which
  # closes the connection within one `SocketReauth.interval_ms/0`.
  #
  # A non-key actor (anonymous `nil`, or a session actor that never presented a
  # key) has nothing to re-verify here — the document read in `reauthorize/1`
  # still governs it — so the catch-all returns `:ok`.
  defp verify_api_key(%{__metadata__: %{using_api_key?: true, api_key: %ApiKey{id: id}}}) do
    # authorize?: false — a system re-read of the key's own row by the id carried
    # from the verified connect (not from the client), the same bypass
    # `reload_actor/1` uses for the user row; the row is then gated by its own
    # `:valid` calc. `load: [:valid]` pulls that calc, whose `user.anonymized_at`
    # dependency Ash auto-loads.
    case Accounts.get_api_key(id, authorize?: false, not_found_error?: false, load: [:valid]) do
      {:ok, %ApiKey{valid: true}} -> :ok
      _gone_or_invalid -> :error
    end
  end

  defp verify_api_key(_non_key_actor), do: :ok
end
