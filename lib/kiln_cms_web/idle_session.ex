defmodule KilnCMSWeb.IdleSession do
  @moduledoc """
  The idle timeout and "sign out everyone" (#2246) for a signed-in LiveView.

  Attached by `KilnCMSWeb.LiveUserAuth` to every signed-in mount, ahead of
  `KilnCMSWeb.SessionTracking`. On a connected mount it:

    * checks the session against the site's policy
      (`KilnCMS.Accounts.IdleTimeout.check/3`) and sends the page to sign-in
      when it is idle, predates the site's last "sign out everyone", is bound
      to another site, or is already revoked;
    * notes the use — on the first mount only, not on a rejoin (a socket
      reconnecting after a deploy or a network blip is not the person doing
      anything) — and on every event the page handles, at most once per
      `IdleTimeout.touch_interval/1`;
    * arms one timer for when the session would go idle. When it fires, the
      page re-reads the row without touching it: another tab may have kept the
      session awake (re-arm), signed it out (leave), or nobody did (expire and
      leave);
    * listens for the site's policy changing, so a timeout turned on after the
      page opened applies to it, and a "sign out everyone" reaches it.

  ## While the session cannot be judged

  A check can fail: the token row could not be read, or the account's tier
  could not and the verdict depends on it. The page then stays open and a check
  is **owed**. Until one answers "still active":

    * nothing is noted as a use, so no click gives an idle session more time;
    * an event or a patch runs the owed check first, at most once every
      five seconds per page, however fast somebody types. The timer looks
      again too;
    * once the session is past the shortest timeout the site has, as far as
      this page knows, events and patches are **dropped**. The page says that
      nothing is being saved, and `KilnCMSWeb.PageHold` keeps the messages,
      the async results and the last patch until it is known, so that nothing
      draws the page over what was typed.

  When the session turns out to be active the page is given back: what was kept
  arrives, in order, and the notice goes. A page with a
  `c:KilnCMSWeb.RoleExpiry.resend_event/1` that dropped something is first asked
  to send everything on screen, and takes in nothing else until it has. A role
  that ended meanwhile is judged after that (`KilnCMSWeb.RoleExpiry`), and the
  notice stays until it is.

  When the session turns out to be over, the page goes to sign-in like any
  other. Only when it ended by going idle does an autosave of text the page had
  taken in before the hold run first, with the access the account has now
  (`KilnCMSWeb.PageHold.store_taken_in/1`). After any other end nothing is
  written. What the browser never got through is not saved. An upload's progress callback has no hook and still runs.

  ## What counts as activity

  Timers, PubSub messages, the rejoin and the replies a hook sends on its own
  (`activity_event?/1`) are not activity: an open tab nobody touches goes idle
  like any other. A patch (`handle_params` after the first) is.

  Events a LiveComponent handles (`phx-target={@myself}`) never reach the
  LiveView's `handle_event` hook; `KilnCMSWeb.IdleSession.ComponentActivity`
  wraps every Kiln component's `handle_event/3` to report them
  (`component_event/2`), so they count the same way.
  """
  use KilnCMSWeb, :verified_routes
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Accounts.IdleTimeout
  alias KilnCMS.Accounts.Scoping.LookupError
  alias KilnCMS.Accounts.Sessions
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.PageHold
  alias KilnCMSWeb.RoleExpiry
  alias Phoenix.LiveView

  require Logger

  @key :kiln_idle

  # Set in the LiveView process once this module's hooks are attached. A
  # component's `handle_event/3` only sees its own socket, not the LiveView's
  # private state, so the process dictionary is the one place it can learn
  # whether anyone will handle the message it would send: a LiveView without
  # these hooks (an anonymous page, a mount the timeout does not apply to) may
  # have a `handle_info/2` with no catch-all, which the message would crash.
  @tracked {__MODULE__, :tracked}

  # Client events a hook sends without the person doing anything.
  @automatic_events ~w(body_flushed date_cleared push_state push_unsupported recover_failed
                       recover_form resend_blocks rich_text_mirror rich_text_superseded
                       typing_lost unsent_field)

  # How long to wait before looking again when a check could not be made.
  @retry_ms :timer.seconds(60)

  # The same once the page has dropped something, and the least time between two
  # checks that events ask for.
  @hold_ms :timer.seconds(5)

  # From when (monotonic milliseconds) an event a component handles is dropped,
  # while a check is owed: a component's `handle_event/3` can't see `@key`.
  @held_from {__MODULE__, :held_from}

  # A policy change reaches every open page of a site at once; spread their
  # re-reads over this window rather than in one burst.
  @jitter_ms 2_000

  @doc """
  Attach to a signed-in mount; `session` is the LiveView session. Returns
  `{:cont, socket}` or `{:halt, socket}` (redirected to sign-in).
  """
  @spec attach(LiveView.Socket.t(), map()) :: {:cont | :halt, LiveView.Socket.t()}
  def attach(socket, session) do
    jti = Token.peeked_jti(session["user_token"])
    org_id = org_id(socket)

    if is_binary(jti) and is_binary(org_id) and LiveView.connected?(socket) do
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, IdleTimeout.topic(org_id))
      policy = IdleTimeout.policy(org_id)

      state = %{
        jti: jti,
        org_id: org_id,
        policy: policy,
        jtis: [jti],
        timer: nil,
        # How long until the session would go idle, `nil` for never.
        wait: nil,
        interval: IdleTimeout.touch_interval(nil),
        # `nil`: the next event writes (the database's own throttle still
        # applies). A mount that did not write — a rejoin, or a use inside the
        # interval — must not swallow the first events after it.
        touched_at: nil,
        params_seen?: false,
        # Whether the last check could not be made, and when that was.
        unread?: false,
        checked_at: nil,
        # The latest the session can have been used, as far as this page knows,
        # and whether a check found it past the shortest timeout.
        last_use_at: now(),
        past?: false
      }

      opts =
        check_opts(socket, policy,
          touch?: not rejoin?(socket),
          labels: KilnCMSWeb.UserAgent.parse(user_agent(socket)),
          request: Recorder.request_context(socket)
        )

      case IdleTimeout.check(jti, org_id, opts) do
        {:signed_out, why} ->
          {:halt, leave(socket, why)}

        result ->
          Process.put(@tracked, true)

          {:cont,
           socket
           |> LiveView.put_private(@key, state)
           |> note(result)
           |> LiveView.attach_hook(:idle_session_event, :handle_event, &handle_event/3)
           |> LiveView.attach_hook(:idle_session_params, :handle_params, &handle_params/3)
           |> LiveView.attach_hook(:idle_session_info, :handle_info, &handle_info/2)
           |> LiveView.attach_hook(:idle_session_async, :handle_async, &handle_async/3)}
      end
    else
      {:cont, socket}
    end
  end

  @doc """
  Judge the signed-in user a mount was handed, connected or not, without
  noting a use (#2246): a session that is idle, predates the site's last "sign
  out everyone", is bound to another site or is revoked is treated as signed
  out — `:current_user` becomes `nil`, so a signed-in-only page redirects to
  sign-in and an anonymous-tolerant one renders anonymously.

  `KilnCMSWeb.LiveUserAuth` runs it once the mount's site is known. A row that
  cannot be read leaves the user as it was (fails open).
  """
  @spec screen(LiveView.Socket.t(), map()) :: LiveView.Socket.t()
  def screen(socket, session) do
    with %{} = user <- socket.assigns[:current_user],
         jti when is_binary(jti) <- Token.peeked_jti(session["user_token"]),
         org_id when is_binary(org_id) <- org_id(socket) do
      opts =
        check_opts(socket, IdleTimeout.policy(org_id),
          touch?: false,
          request: Recorder.request_context(socket)
        )

      case IdleTimeout.check(jti, org_id, Keyword.put(opts, :user, user)) do
        {:signed_out, _why} -> Phoenix.Component.assign(socket, :current_user, nil)
        _active_or_unreadable -> socket
      end
    else
      _anonymous_or_no_site -> socket
    end
  end

  @doc """
  Whether this connected mount is a rejoin — the socket reconnecting — rather
  than the page being opened. Only meaningful during mount.
  """
  @spec rejoin?(LiveView.Socket.t()) :: boolean()
  def rejoin?(socket) do
    case LiveView.get_connect_params(socket) do
      %{"_mounts" => mounts} when is_integer(mounts) -> mounts > 0
      _not_connected -> false
    end
  end

  # --- hooks -------------------------------------------------------------------

  # Every event a person sends is activity: note it, at most once per interval.
  # A few are the browser answering the server on its own, not the person.
  defp handle_event(event, params, socket) do
    case admit(socket, event) do
      {:cont, socket} ->
        if activity_event?(event) and not resent?(params),
          do: {:cont, touch(socket)},
          else: {:cont, socket}

      {:drop, socket} ->
        if RoleExpiry.resend_event(socket),
          do: {:halt, %{taken: false}, socket},
          else: {:halt, socket}

      {:left, socket} ->
        {:halt, socket}
    end
  end

  @doc """
  Whether the page marked an event as its own doing: the content editor sending
  again, after a reconnect, what the person typed before it (#3972), or any form
  what was typed while the page was on hold (`assets/js/held_typing.js`). The mark is
  client-sent, and only ever makes an event count for less: it notes no use and
  holds no field lock, and the event is otherwise handled as any other.
  """
  @spec resent?(map()) :: boolean()
  def resent?(params), do: match?(%{"_resent" => "true"}, params)

  @doc """
  Called by every Kiln LiveComponent's `handle_event/3`, in the LiveView
  process (see `KilnCMSWeb.IdleSession.ComponentActivity`): when the event is
  the person's activity and this process carries the idle hooks, tell the
  LiveView, whose `handle_info` hook notes the use. Anywhere else, nothing.

  Answers whether the component may handle it: `false` while the page drops
  events because the session can't be judged (see the moduledoc). The page is
  told, and looks again.
  """
  @spec component_event(String.t(), map()) :: boolean()
  def component_event(event, params \\ %{}) do
    held_from = Process.get(@held_from)

    cond do
      is_integer(held_from) and now() >= held_from ->
        send(self(), {:kiln_idle_component_dropped})
        false

      Process.get(@tracked, false) and activity_event?(event) and not resent?(params) ->
        send(self(), {:kiln_idle_component_activity})
        true

      true ->
        true
    end
  end

  @doc """
  Whether a client event counts as the person's activity. Not the replies a
  hook sends by itself: `body_flushed` (the rich-text editor answering a
  lock takeover's `flush_body`), `rich_text_mirror` (the elected collab
  persister's editor relaying text other peers typed, #3462), `unsent_field`
  (the content editor noting which field holds unsent typing, also after a
  patch or a reconnect, #3877), `date_cleared` (it saying that a patch took a
  half-typed date away), `recover_form`, `recover_failed` and
  `rich_text_superseded` (LiveView replaying the editor's form after a
  reconnect, and the page saying what did not come back, #3972), `resend_blocks`
  (the page edited in place doing the same), `typing_lost` (the page saying what
  a hold took, `KilnCMSWeb.TypingFeedback`), and
  `push_state` / `push_unsupported` (the push hook reporting the browser's
  state when it mounts).
  """
  @spec activity_event?(String.t()) :: boolean()
  def activity_event?(event), do: event not in @automatic_events

  # A patch (`live_patch`, `push_patch`) is navigation, and navigation is
  # activity. The first call is the mount's own, already counted. One made up
  # for after a hold was the person's then, not now.
  defp handle_params(
         _params,
         _uri,
         %{private: %{@key => %{params_seen?: false} = state}} = socket
       ),
       do: {:cont, LiveView.put_private(socket, @key, %{state | params_seen?: true})}

  defp handle_params(_params, uri, socket) do
    case admit(socket, nil) do
      {:cont, socket} -> {:cont, if(PageHold.patching?(socket), do: socket, else: touch(socket))}
      {:drop, socket} -> {:halt, PageHold.keep_patch(socket, uri)}
      {:left, socket} -> {:halt, socket}
    end
  end

  defp handle_info({:kiln_idle_check, jti}, %{private: %{@key => %{jti: jti}}} = socket),
    do: recheck(socket)

  defp handle_info(:kiln_idle_policy_check, socket), do: recheck(socket)

  # An event a component handled (`component_event/2`).
  defp handle_info({:kiln_idle_component_activity}, socket) do
    case look(socket) do
      {:left, socket} -> {:halt, socket}
      {:ok, socket} -> {:halt, touch(socket)}
    end
  end

  # One it was not given (`component_event/2`). The page may have been given back
  # since: it is held again then, for its browser to send again what it was not told
  # was dropped, and the session is asked about at once.
  defp handle_info({:kiln_idle_component_dropped}, socket) do
    ask = if owed?(socket), do: &look/1, else: &check_now/1
    {_answer, socket} = socket |> miss() |> ask.()
    {:halt, socket}
  end

  defp handle_info({:session_policy_changed, policy}, %{private: %{@key => state}} = socket) do
    Process.send_after(self(), :kiln_idle_policy_check, :rand.uniform(@jitter_ms))

    # A changed timeout counts from the change, so what was known about the old
    # one is no longer.
    state =
      if policy.changed_at == state.policy.changed_at,
        do: state,
        else: %{state | past?: false, last_use_at: now()}

    {:halt, put_state(socket, %{state | policy: policy})}
  end

  # Anything else is `KilnCMSWeb.PageHold`'s to keep or let through.
  defp handle_info(_message, socket), do: {:cont, hold_if_past(socket)}

  defp handle_async(_name, _result, socket), do: {:cont, hold_if_past(socket)}

  # The clock alone can take a page past the timeout.
  defp hold_if_past(%{private: %{@key => state}} = socket) do
    if state.unread? and past?(socket),
      do: hold(socket),
      else: socket
  end

  # --- internals ---------------------------------------------------------------

  defp recheck(socket) do
    {_answer, socket} = check_now(socket)
    {:halt, socket}
  end

  # What an event (or a patch, `nil`) meets: `:cont`, `:drop`, or `:left` when
  # the session is over.
  defp admit(socket, event) do
    with {:ok, socket} <- look(socket) do
      state = socket.private[@key]

      cond do
        not owed?(socket) -> {:cont, socket}
        state.unread? and not past?(socket) -> {:cont, socket}
        state.unread? -> {:drop, miss(socket)}
        # Active, and the page is to send again what was dropped.
        event != nil and event == RoleExpiry.resend_event(socket) -> {:cont, give_back(socket)}
        true -> {:drop, socket}
      end
    end
  end

  # Whether an answer is still wanted: a check that could not be made, or what
  # the browser is to send again.
  defp owed?(%{private: %{@key => state}} = socket),
    do: state.unread? or PageHold.held?(socket, :idle)

  # The owed check, unless one was tried a moment ago.
  defp look(%{private: %{@key => state}} = socket) do
    if state.unread? and now() - state.checked_at >= @hold_ms,
      do: check_now(socket),
      else: {:ok, socket}
  end

  defp check_now(%{private: %{@key => state}} = socket) do
    opts =
      check_opts(socket, state.policy,
        touch?: false,
        request: request(socket),
        tier: &tier(&1, state.policy, socket)
      )

    case IdleTimeout.check(state.jti, state.org_id, opts) do
      {:signed_out, why} -> {:left, leave(socket, why)}
      result -> {:ok, note(socket, result)}
    end
  rescue
    # Only when the verdict depends on the tier (`tier/3`), so the session is
    # past the shortest timeout. Logged once, not on every retry.
    error in LookupError ->
      unless state.unread?,
        do: Logger.warning("Idle re-check put off: #{Exception.message(error)}")

      {:ok, socket |> put_state(%{state | past?: true}) |> note(:error)}
  end

  # The account's tier, or one that gives the verdict every tier would get.
  defp tier(row, policy, socket) do
    KilnCMSWeb.LiveUserAuth.effective_tier(socket)
  rescue
    error in LookupError ->
      IdleTimeout.tier_for_any(policy, row.idle_seconds) || reraise(error, __STACKTRACE__)
  end

  # Whether the session is past the shortest timeout of the site, by what the
  # last checks and this page's own writes said.
  defp past?(socket) do
    from = held_from(socket)
    is_integer(from) and now() >= from
  end

  defp held_from(%{private: %{@key => state}} = socket) do
    cond do
      PageHold.held?(socket, :idle) -> now()
      not state.unread? -> nil
      state.past? -> now()
      seconds = IdleTimeout.shortest_seconds(state.policy) -> state.last_use_at + seconds * 1000
      true -> nil
    end
  end

  defp hold(socket), do: socket |> PageHold.hold(:idle) |> note_held_from()

  # An event, not an assign: a patch would draw the page over the typing.
  defp miss(socket) do
    looking? = PageHold.held?(socket, :idle) and PageHold.missed?(socket)

    socket =
      socket
      |> hold()
      |> PageHold.miss()
      |> LiveView.push_event("kiln:undecided", %{send_again: false})

    if looking?, do: socket, else: arm(socket, @hold_ms)
  end

  defp give_back(%{private: %{@key => state}} = socket) do
    socket
    |> PageHold.release(:idle)
    |> note_held_from()
    |> arm(state.wait)
  end

  defp put_state(socket, state),
    do: socket |> LiveView.put_private(@key, state) |> note_held_from()

  defp note_held_from(socket) do
    case held_from(socket) do
      nil -> Process.delete(@held_from)
      from -> Process.put(@held_from, from)
    end

    socket
  end

  defp now, do: System.monotonic_time(:millisecond)

  # The first of a repeated option counts, so `opts` can name its own `:tier`.
  defp check_opts(socket, policy, opts) do
    opts ++
      [
        policy: policy,
        subject: AshAuthentication.user_to_subject(socket.assigns.current_user),
        tier: fn -> KilnCMSWeb.LiveUserAuth.effective_tier(socket) end,
        user: socket.assigns[:current_user],
        surface: "live"
      ]
  end

  # Take in what a check answered, and look again when it says to.
  defp note(%{private: %{@key => state}} = socket, {:active, active}) do
    %{remaining: remaining, timeout: timeout} = active
    now = now()

    state = %{
      state
      | unread?: false,
        past?: false,
        checked_at: now,
        last_use_at: now - (active[:idle] || 0) * 1000,
        interval: IdleTimeout.touch_interval(timeout),
        jtis: Map.get(active, :jtis, state.jtis),
        wait: if(is_integer(remaining), do: IdleTimeout.timer_ms(remaining))
    }

    socket = put_state(socket, state)

    cond do
      not PageHold.held?(socket, :idle) ->
        arm(socket, state.wait)

      # Asked again every few seconds until the browser has answered.
      PageHold.missed?(socket) and RoleExpiry.resend_event(socket) != nil ->
        socket
        |> arm(@hold_ms)
        |> LiveView.push_event("kiln:undecided", %{send_again: true})

      true ->
        give_back(socket)
    end
  end

  # Not known. The page stays, and the check is owed.
  defp note(%{private: %{@key => state}} = socket, :error) do
    looking? = PageHold.held?(socket, :idle) and PageHold.missed?(socket)

    socket
    |> put_state(%{state | unread?: true, checked_at: now()})
    |> arm(if(looking?, do: @hold_ms, else: @retry_ms))
  end

  defp arm(%{private: %{@key => state}} = socket, wait) do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = if wait, do: Process.send_after(self(), {:kiln_idle_check, state.jti}, wait)
    LiveView.put_private(socket, @key, %{state | timer: timer})
  end

  # Never while a check is owed: the session may be past its timeout already.
  defp touch(%{private: %{@key => _state}} = socket),
    do: if(owed?(socket), do: socket, else: note_use(socket))

  defp touch(socket), do: socket

  defp note_use(%{private: %{@key => state}} = socket) do
    now = now()

    if is_nil(state.touched_at) or now - state.touched_at >= state.interval * 1000 do
      noted =
        Sessions.record_use(state.jtis, %{},
          org_id: state.org_id,
          interval_seconds: state.interval
        )

      # A use that could not be written is none.
      last_use_at = if noted == :ok, do: now, else: state.last_use_at
      put_state(socket, %{state | touched_at: now, last_use_at: last_use_at})
    else
      socket
    end
  end

  # Only a session that ended by going idle was not taken from anybody: for any
  # other reason, one not known here included, nothing more is written.
  defp leave(socket, :idle), do: socket |> PageHold.store_taken_in() |> go_to_sign_in(:idle)
  defp leave(socket, why), do: go_to_sign_in(socket, why)

  defp go_to_sign_in(socket, why) do
    socket
    |> put_reason_flash(why)
    |> LiveView.redirect(to: ~p"/sign-in")
  end

  @doc "The flash a page shows on its way to sign-in, by why the session ended."
  @spec reason_message(atom()) :: String.t() | nil
  def reason_message(:idle), do: gettext("You were signed out after a period of inactivity.")

  def reason_message(:admin_sign_out_all),
    do: gettext("An administrator signed everyone out of this site. Sign in again to continue.")

  def reason_message(:instance_sign_out_all),
    do: gettext("An administrator signed everyone out. Sign in again to continue.")

  def reason_message(_other), do: nil

  defp put_reason_flash(socket, why) do
    case reason_message(why) do
      nil -> socket
      message -> LiveView.put_flash(socket, :info, message)
    end
  end

  defp request(socket) do
    case socket.assigns[:security_context] do
      %{} = context -> Map.get(context, Recorder.context_key())
      _none -> nil
    end
  end

  defp org_id(socket) do
    case socket.assigns[:current_org] do
      %{id: id} when is_binary(id) -> id
      _none -> nil
    end
  end

  defp user_agent(socket) do
    LiveView.get_connect_info(socket, :user_agent)
  rescue
    # Only readable during mount, and only when the endpoint declares it.
    _not_available -> nil
  end
end
