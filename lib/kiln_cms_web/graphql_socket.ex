defmodule KilnCMSWeb.GraphqlSocket do
  @moduledoc """
  The `/ws/gql` transport: GraphQL subscriptions, queries and mutations over
  a socket, under the same cost limits and the same bearer rules as `/gql`.

  A signed-in socket lives no longer than the bearer JWT it was opened with
  (#2490). Signing that token out closes it at once through
  `KilnCMS.Accounts.SessionEviction.session_socket_topic/1`;
  `KilnCMSWeb.GraphqlLimits.SocketSession` refuses every later document in
  case that broadcast never arrives; and, because a socket that only holds
  subscriptions sends no documents, the socket re-reads its token row every
  `KilnCMSWeb.SocketReauth.interval_ms/0` and closes once the sign-in has
  ended — revoked, deleted or expired — broadcast or not (#3463).

  The re-check is a timer in the socket's own process rather than a check on
  each push: AshGraphql resolves a subscription once for every socket sharing
  its `context_id` (arguments, actor and tenant, no jti), on the node that
  published the change, so a per-push check could neither tell two sockets
  of one user apart nor run without the cross-node message whose loss it
  covers. The read blocks the socket's process, so under database pressure
  its pushes queue behind it, as a collab room's do behind its re-check. A
  row that cannot be read keeps the socket open. Anonymous and refused
  connects arm no timer.
  """

  use Phoenix.Socket

  # The pipeline carries the cost limits `/gql` has: complexity, depth, token
  # count and the production introspection block (`KilnCMSWeb.GraphqlLimits`).
  # Options set with `put_options/2` in `do_connect/3` would not hold them:
  # `Absinthe.Phoenix.Channel` replaces a socket's options with `[context: …]`
  # after its first document. It also charges each document the client sends to
  # the `:gql` bucket, keyed on the address the context carries
  # (`KilnCMSWeb.GraphqlLimits.SocketDocumentBudget`).
  use Absinthe.Phoenix.Socket,
    schema: KilnCMSWeb.GraphqlSchema,
    pipeline: {KilnCMSWeb.GraphqlLimits, :socket_pipeline}

  # `Phoenix.Socket` injects the transport's `handle_info/2` without marking it
  # overridable, and its catch-all drops what it does not know. The session
  # re-check below is handled here; every other message — the "disconnect"
  # broadcast, drain, channel pushes and exits — must reach `super/2`, or the
  # socket stops closing, draining and pushing.
  defoverridable handle_info: 2

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.TwoFactorRequirement
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.BearerAuth
  alias KilnCMSWeb.GraphqlLimits.SocketDocumentBudget
  alias KilnCMSWeb.GraphqlLimits.SocketSession
  alias KilnCMSWeb.Plugs.ApiKeyAuth

  @impl true
  def connect(params, socket, connect_info) do
    # Charged first, ahead of tenant resolution (threat-model item 11's
    # `/ws/*` gap — see `KilnCMSWeb.SocketJoinBudget`): a connect this
    # deployment is about to refuse anyway still cost a handshake, so it still
    # has to count.
    with :ok <- KilnCMSWeb.IpBlock.check_connect(:gql, connect_info),
         :ok <- KilnCMSWeb.SocketJoinBudget.charge(:gql_join, connect_info) do
      do_connect(params, socket, connect_info)
    end
  end

  defp do_connect(params, socket, connect_info) do
    # Resolve the tenant from the connecting host (epic #336) — a raw transport
    # bypasses the SetTenant plug, so without this the GraphQL context's
    # `tenant` stays nil and every subscription/query over the socket spans all
    # orgs. The `org_id` (not the struct) is what AshGraphql's subscription
    # topic-matching compares against a record's `org_id`. Mirrors
    # `KilnCMSWeb.BridgeSocket`.
    #
    # A missing host (e.g. `connect_info` absent in tests) counts as
    # unresolvable: normally the default org, and under `TENANT_STRICT_HOST` a
    # refused connection rather than a socket silently scoped to the wrong site
    # (#563).
    case KilnCMSWeb.Tenant.fetch_org_from_connect_info(connect_info) do
      {:ok, org} ->
        with {:ok, context} <- actor_context(params, org.id, connect_info) do
          {:ok, put_context(socket, context, org.id, connect_info)}
        end

      :error ->
        # The decision point, not `Tenant.fetch_org_from_connect_info/1` itself
        # (#678) — this is where the connection is actually refused.
        KilnCMSWeb.TenantRefusalAlert.notify(
          :gql,
          KilnCMSWeb.Tenant.connect_info_host(connect_info)
        )

        :error

      # The lookup failed rather than found nothing. A socket has no 503 to
      # send, so the connect is refused either way and the client retries — but
      # it is not alerted, because the refusal alert counts hosts this
      # deployment does not serve and this may be one it does.
      :unavailable ->
        :error
    end
  end

  defp put_context(socket, context, org_id, connect_info) do
    context =
      context
      |> Map.put(:tenant, org_id)
      # The context is the only socket state the document pipeline sees, and
      # it outlives every document, so the key each document is charged under
      # lives here.
      |> Map.put(
        SocketDocumentBudget.context_key(),
        KilnCMSWeb.SocketJoinBudget.client_key(connect_info)
      )

    socket
    # Kept as an assign as well as in the Absinthe context, because `id/1`
    # is given the Phoenix socket and cannot see the Absinthe options
    # (#675).
    |> Phoenix.Socket.assign(:kiln_actor_id, actor_id(context))
    |> Absinthe.Phoenix.Socket.put_options(context: context)
  end

  defp actor_id(%{actor: %{id: id}}), do: id
  defp actor_id(_context), do: nil

  # No bearer connects anonymously: the public read surface is reachable
  # without one, and the resource policies gate everything past it.
  #
  # A bearer that does not verify — expired, revoked, garbage, or not a JWT
  # at all (this socket takes no API keys) — is REFUSED, not downgraded to
  # anonymous (#2634): the same answer `/api/*` and `/gql` give it over HTTP
  # (`KilnCMSWeb.Plugs.ApiKeyAuth`, #2161, #2318), so a client with a broken
  # credential learns it instead of reading public content as if signed in.
  # It honors the same escape hatch (`KILN_API_REJECT_INVALID_BEARER`) and
  # counts on the same telemetry event.
  #
  # A verified account its site holds for a second factor (#2247) is refused
  # too; in its grace period the socket is closed at the deadline.
  defp actor_context(params, org_id, connect_info) do
    case BearerAuth.token_from_params(params) do
      nil ->
        {:ok, BearerAuth.graphql_context(nil)}

      token ->
        case BearerAuth.verify_token(token) do
          {:ok, user, jti} -> signed_in_context(user, jti, org_id, connect_info)
          :error -> unverified_bearer(token)
        end
    end
  end

  defp unverified_bearer(token) do
    if ApiKeyAuth.note_invalid_bearer(token, :graphql, true),
      do: :error,
      else: {:ok, BearerAuth.graphql_context(nil)}
  end

  defp signed_in_context(user, jti, org_id, connect_info) do
    case bearer_status(user, org_id) do
      :refused ->
        :error

      {:grace, deadline} ->
        close_at(deadline)
        {:ok, session_context(user, jti, org_id, connect_info)}

      _not_held ->
        {:ok, session_context(user, jti, org_id, connect_info)}
    end
  end

  # Bound to the bearer's own token row (#2490): signing that one token out —
  # `KilnCMS.Accounts.Sessions.revoke/2`, or a lifted browser session's
  # per-site sign-out — closes this socket at once, through the subscription,
  # and `KilnCMSWeb.GraphqlLimits.SocketSession` refuses every later document
  # in case the broadcast never arrives. No site rule (idle timeout, site
  # binding, "sign out everyone" watermark) is applied: `/gql` applies none
  # to a bearer either, and a headless sign-in is bound to no site.
  #
  # A socket that only holds subscriptions sends no documents, so the
  # re-check armed here covers it (#3463): see `handle_info/2`.
  #
  # Reached only once every refusal is behind us — see `close_at/1` on why
  # subscribing here makes the subscription the socket's own, and
  # `KilnCMSWeb.CollabSocket` on why a refused connect must leave none. The
  # re-check timer is armed in the same process for the same reason, so a
  # refused or anonymous connect arms none and costs no reads.
  defp session_context(user, jti, org_id, connect_info) do
    KilnCMSWeb.Endpoint.subscribe(SessionEviction.session_socket_topic(jti))

    # Captured at connect so the re-check can record the close as a security
    # event (#3519). The user is carried by id, not as a struct: the fresh row
    # is resolved at emit, so an account anonymized mid-socket is not logged
    # with a stale email. No jti travels here — it would leak the session id
    # into the event, which names the session only as `target_type: "session"`.
    emit = %{tenant: org_id, user_id: user.id, request: Recorder.request_context(connect_info)}
    schedule_recheck(jti, first_recheck_ms(), false, emit)

    user
    |> BearerAuth.graphql_context()
    |> Map.put(SocketSession.context_key(), jti)
  end

  # Held, or a passkey-only account past its deadline, whose JWT never passed
  # the passkey (`KilnCMSWeb.SecondFactorGate.bearer_refused?/3`).
  defp bearer_status(user, org_id) do
    if KilnCMSWeb.SecondFactorGate.bearer_refused?(user, org_id),
      do: :refused,
      else: TwoFactorRequirement.status(user, org_id)
  end

  # `connect/3` runs in the transport's own process, which becomes the
  # socket's (`Phoenix.Transports.WebSocket` upgrades in place), and
  # `Phoenix.Socket` closes on a `"disconnect"` broadcast it receives
  # (`KilnCMS.Accounts.SessionEviction` relies on the same). The reconnect is
  # then refused above. `KilnCMSWeb.GraphqlLimits.SocketSecondFactor` refuses
  # every document past the deadline as well, in case this never arrives.
  # Erlang caps a timer at about 49 days; a longer grace closes early and the
  # reconnect re-arms it.
  @max_timer_ms 4_294_967_295

  defp close_at(deadline) do
    wait = deadline |> DateTime.diff(DateTime.utc_now(), :millisecond) |> max(0)

    Process.send_after(
      self(),
      %Phoenix.Socket.Broadcast{event: "disconnect", topic: nil, payload: %{}},
      min(wait, @max_timer_ms)
    )
  end

  # --- the periodic session re-check (#3463) ---------------------------------
  #
  # Every `KilnCMSWeb.SocketReauth.interval_ms/0` the socket reads its
  # bearer's token row by primary key and closes, as the "disconnect"
  # broadcast closes it, once `SocketSession`'s rule says the sign-in has
  # ended: revoked, deleted or past its `expires_at`. So a revocation no
  # broadcast reached — lost between nodes, sent by a node on an older
  # release, or made by a path that broadcasts nothing — and a JWT simply
  # expiring both end a subscription-only socket within one interval.
  #
  # Not per push: AshGraphql resolves a subscription document once for every
  # socket sharing its `context_id` (a hash of arguments, actor and tenant,
  # with no jti), so two sockets of one user share a resolution, and it runs
  # on the node that published the change, which would need the very
  # cross-node message whose loss this covers. A timer runs where the socket
  # is, against the Postgres every node shares, and costs one read per
  # signed-in socket per interval however busy the site is.
  #
  # The read blocks this process, so under database pressure the socket's
  # pushes queue behind it, as a collab room's do behind its re-check. A row
  # that cannot be read keeps the socket (every session check fails open on a
  # database blip) and is logged once per outage, not every tick.
  #
  # The jti rides in the message because the socket's own state is
  # `Phoenix.Socket`'s private tuple; a jti authenticates nothing on its own.
  # Alongside it rides `emit` — the tenant, the connect-time user id and the
  # request context — captured at connect so the close can be recorded as a
  # security event (#3519); it carries no jti.
  @recheck :kiln_session_recheck

  @impl true
  def handle_info({@recheck, jti, warned?, emit}, state)
      when is_binary(jti) and is_boolean(warned?) and is_map(emit) do
    case SocketSession.verdict(jti, warn?: not warned?) do
      :signed_out ->
        Logger.info("Closing a /ws/gql socket: its bearer's sign-in has ended")
        record_session_ended(emit)
        {:stop, {:shutdown, :disconnected}, state}

      :live ->
        schedule_recheck(jti, KilnCMSWeb.SocketReauth.interval_ms(), false, emit)
        {:ok, state}

      :unreadable ->
        schedule_recheck(jti, KilnCMSWeb.SocketReauth.interval_ms(), true, emit)
        {:ok, state}
    end
  end

  def handle_info(message, state), do: super(message, state)

  defp schedule_recheck(jti, wait, warned?, emit),
    do: Process.send_after(self(), {@recheck, jti, warned?, emit}, wait)

  # Sampled (attacker-triggerable: reconnect with a dead token), jti-less, and
  # with the user resolved fresh at emit so an account anonymized mid-socket is
  # not logged with its old email. Runs in the socket process, outside any
  # transaction — `record_sampled/2` needs that for its per-IP cap.
  defp record_session_ended(%{tenant: org_id, user_id: user_id, request: request}) do
    Recorder.record_sampled(:socket_session_ended,
      tenant: org_id,
      user: fn -> resolve_user(user_id) end,
      target_type: "session",
      metadata: %{"surface" => "gql"},
      request: request
    )
  end

  defp resolve_user(user_id) do
    # authorize?: false — a system read of the connecting account's own row by
    # the user id captured at the verified connect (not from the client), done
    # only to label the security event's actor and resolve its erasure state;
    # the id came from a live sign-in.
    case Accounts.get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, user} -> user
      _not_found_or_error -> nil
    end
  end

  # The first tick lands somewhere in the second half of the interval, so
  # sockets opened together (a deploy's reconnect wave) do not all read at
  # once, and the bound stays one interval.
  defp first_recheck_ms do
    interval = KilnCMSWeb.SocketReauth.interval_ms()
    half = div(interval, 2)
    half + :rand.uniform(interval - half)
  end

  # `nil` is Phoenix's way of saying a socket can never be disconnected, which
  # is what left a demoted or deleted user's subscriptions running until they
  # closed the tab (#675). An authenticated socket is now keyed on its user so
  # `KilnCMS.Accounts.SessionEviction` can drop it; an anonymous one keeps `nil`,
  # since it holds no grant that can be revoked.
  @impl true
  def id(socket) do
    case socket.assigns[:kiln_actor_id] do
      user_id when is_binary(user_id) -> KilnCMS.Accounts.SessionEviction.topic(user_id)
      _anonymous -> nil
    end
  end
end
