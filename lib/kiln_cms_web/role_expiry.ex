defmodule KilnCMSWeb.RoleExpiry do
  @moduledoc """
  Judges a console page again when the temporary role behind it ends.

  The route judges the tier once, at mount. Every write that changes a role
  drops the account's live sockets, so the next mount judges it again, but a
  temporary role (`KilnCMS.Accounts.RoleGrant`) ends by the clock and writes
  nothing. So a page notes at mount when its reader's roles end, and from the
  first of those moments on nothing the ended role allowed is loaded or taken
  in any more.

  `KilnCMSWeb.LiveUserAuth` attaches it to every page of the editor and admin
  `live_session`s, plugin pages included. The moments come from
  `KilnCMS.Accounts.Scoping.tier_changes/2`, the decision the mount itself
  makes, so a role granted on the account and one on the site's membership both
  count; and from the end of a platform role, which some pages show more for
  even where the tier on the site stays the same.

  ## What happens then

    * **The role that is left can't open the page**: it goes to the
      access-denied page a new visit would get.
    * **It still can** (a temporary admin on an editor page): the page **joins
      again**. Its process ends, and the client mounts it afresh at the same
      URL, as it does when a changed role drops the socket. The client waits
      about a second first, and until the new page arrives the old one stays on
      screen as it was, with nothing behind it. Every read, assign and
      subscription is then the remaining role's. LiveView sends each form
      with an `id` and a `phx-change` back to the new process as the browser
      shows it; anything typed that only the old process held is gone.
    * **It still can, but the page may hold unsaved text**: the page implements
      `c:role_ended/1` and decides. One whose process alone holds the text stays
      open, and then has to drop by itself whatever the ended role allowed,
      what its components keep included. One whose reader may no longer edit
      what is open leaves.
    * **Nobody can say**, because the database did not answer: the page waits.

  Joining again is the default, so a new page is safe without doing anything.

  ## While nobody can say

  A waiting page stays as it is, text included, says that nothing is being
  saved (`KilnCMSWeb.PageHold`), loads nothing and takes nothing in. It is asked
  again every few seconds, and at every event. Messages are kept and arrive, in
  order, once it is decided that the person may stay: an autosave that came
  due, or another editor's save. An async result is not: the ended role may be
  what it was read with.

  A page whose session can't be judged (`KilnCMSWeb.IdleSession`), or whose
  person's access can't be read (`KilnCMSWeb.AccessHold`), waits too, and is asked
  nothing until it can: whatever this decided would draw the page over typing that
  was dropped, or mount it afresh. One the remaining role can't open leaves all the
  same.

  Events are dropped. For a page that would lose typing by that, `c:resend_event/1`
  names the event its browser sends everything on screen with. Once such a page
  has dropped one, only that event can decide: anything else would draw the
  page over the typing first.

  An event a LiveComponent was refused is dropped too, and the page hears of it only
  after that. By then it may have been judged and go on. A page with a
  `c:resend_event/1` is held once more for it, just until its browser has sent
  everything.

  Without an answer the page joins again in the end, which keeps what any
  reconnect keeps. A page with a `c:resend_event/1` does so after a minute, as
  its browser can bring everything to the new process. Any other waits ten:
  what only its process holds, the SEO table's rows on another page say, goes
  with it.

  ## What acts on the moment

  Neither of these reads the database:

    * a timer, so a page nobody touches is judged again too;
    * a comparison with the clock before every patch, event, message and async
      result, for one already waiting ahead of the timer's message. An event a
      LiveComponent handles itself reaches no LiveView hook, so
      `KilnCMSWeb.IdleSession.ComponentActivity` asks `component_event?/0`.

  An upload's progress callback and a component's `update/2` have no such
  hook: one that is already waiting when the role ends, or comes while the page
  waits, still runs. A callback that writes asks `ended?/0` first. A page no
  temporary role is behind has no timer.

  ## A role that changed while the page was open

  The ends noted at mount are those of the membership read then. Whenever a page is
  judged and goes on, they are worked out again from the membership as it is
  (`look_ahead/1`, `renew/2`), so a role granted, shortened or extended since is
  timed too. They are read **before** the page is asked: a role that ends while it
  answers is then still ahead, and it is judged again.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  import Phoenix.Component, only: [assign: 3]

  require Logger

  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.AccessDenied
  alias KilnCMSWeb.AccessHold
  alias KilnCMSWeb.InlineEditing
  alias KilnCMSWeb.LiveUserAuth
  alias KilnCMSWeb.PageHold
  alias Phoenix.LiveView

  @key :kiln_role_expiry
  # The tier the page's route needs.
  @needs :kiln_role_needs

  # The first moment to come, for `component_event?/0`: a component sees its
  # own socket, not the LiveView's private state.
  @ends_at {__MODULE__, :ends_at}

  # How soon to ask again when a page could not be judged, and for how long.
  @undecided_ms :timer.seconds(3)
  @give_up_ms :timer.minutes(1)
  # For a page whose process holds what its browser can't send again.
  @give_up_unsent_ms :timer.minutes(10)

  # A timer takes at most about 49 days; look again daily rather than arm one
  # for the whole of a long grant.
  @max_wait_ms :timer.hours(24)

  @doc """
  Decides for a page that may hold unsaved text, when a temporary role ends and
  the role that is left still opens its route.

  `:current_user` is already the account without the ended role. Ask again, as
  that account, whether they may still read and edit what is open, and return:

    * `{:ok, socket}` to stay open, for a page whose process alone holds the
      text, with every assign the ended role decided brought up to date. Give
      its components the new `:current_user`: one that keeps what it read
      compares its actor and reads again;
    * `:undecided` when a read this needs failed twice (`reread/1`): the page
      stays as it is and is asked again. An exception for a database that did
      not answer counts as the same;
    * `:rejoin` to mount the page afresh, which is also what happens to a page
      without this callback;
    * `{:leave, needs}` when they may not, with what `KilnCMSWeb.AccessDenied.path/1`
      should name. Leaving is not held up by the browser's unsaved-changes
      prompt, which a refused join, being a page load, would be.
  """
  @callback role_ended(LiveView.Socket.t()) ::
              {:ok, LiveView.Socket.t()}
              | :rejoin
              | :undecided
              | {:leave, :editor | :admin | :platform | {:type, String.t()}}

  @doc """
  The event with which the page's browser answers `kiln:undecided` when
  `send_again` is set: everything on screen, as after a reconnect. `nil` for a
  page that loses nothing by a dropped event, or can't send it all again; it is
  also given longer to be judged.

  While the page waits, any other event is answered with `%{taken: false}`.
  """
  @callback resend_event(LiveView.Socket.t()) :: String.t() | nil

  @optional_callbacks role_ended: 1, resend_event: 1

  @doc """
  Runs `read` for `c:role_ended/1`, a second time if it failed.

  A refusal and an absent record are answers and come back as `read` gave them.
  Any other `{:error, _}` says nothing about what the person may see, a
  database timeout above all, so after the second one the answer is
  `:undecided`.
  """
  @spec reread((-> result)) :: result | :undecided when result: term()
  def reread(read) when is_function(read, 0) do
    with {:error, _failure} <- answer(read.()),
         {:error, _failure} <- answer(read.()) do
      :undecided
    else
      {:answer, result} -> result
    end
  end

  defp answer({:error, %Ash.Error.Forbidden{}} = refused), do: {:answer, refused}

  defp answer({:error, error} = result),
    do: if(InlineEditing.not_found?(error), do: {:answer, result}, else: result)

  defp answer(result), do: {:answer, result}

  @doc """
  `on_mount {KilnCMSWeb.RoleExpiry, :platform}`, for a page that needs a
  **platform** admin.

  The admin routes admit any admin of the current site. A page that needs more,
  because it shows or changes something of the whole installation, checks that
  in its own `mount/3` with `KilnCMSWeb.LiveUserAuth.platform_admin?/1`. This
  hook adds the other half: when the person is a platform admin only for a
  time, the page leaves for the access-denied page the moment that ends, also
  when they are still an admin of the site.

      defmodule MyPlugin.InstanceLive do
        use KilnCMSWeb, :live_view

        on_mount {KilnCMSWeb.RoleExpiry, :platform}

        def mount(_params, _session, socket) do
          if KilnCMSWeb.LiveUserAuth.platform_admin?(socket),
            do: {:ok, load(socket)},
            else: {:ok, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
        end
      end

  It refuses nobody by itself: without the check in `mount/3` a site admin
  opens the page. A page that needs only the role its route asks for needs no
  hook of its own.
  """
  def on_mount(:platform, _params, _session, socket) do
    case platform_end(socket.assigns[:current_user]) do
      nil -> {:cont, socket}
      at -> {:cont, note(socket, [{at, {:leave, :platform}}])}
    end
  end

  @doc """
  Attach to a page whose route needs the tier `needs` on the socket's org.
  Halts when the tier ended between the route's check and this one.
  """
  @spec attach(LiveView.Socket.t(), :editor | :admin) ::
          {:cont | :halt, LiveView.Socket.t()}
  def attach(socket, needs) when needs in [:editor, :admin] do
    # The changes ahead are read first: a role ending between the two lines is
    # then either listed or refused, never missed by both.
    ends = ends(socket, needs)

    if admits?(needs, LiveUserAuth.effective_tier(socket)),
      do: {:cont, socket |> LiveView.put_private(@needs, needs) |> note(ends)},
      else: {:halt, leave(socket, needs)}
  end

  @doc """
  Whether an event a LiveComponent is about to handle may run: `false` once a
  role behind the page has ended, when the LiveView is told that it was dropped.
  """
  @spec component_event?() :: boolean()
  def component_event? do
    if ended?() do
      send(self(), :kiln_role_expiry_component_dropped)
      false
    else
      true
    end
  end

  @doc """
  Whether a role behind the page has ended without the page having been judged
  since. For a callback no hook sees, an upload's progress above all: it can
  send its work to itself as a message, which arrives if the person may stay.
  """
  @spec ended?() :: boolean()
  def ended?, do: past?(Process.get(@ends_at))

  # --- when --------------------------------------------------------------------

  # Each moment, and what it means for this page. One moment may be listed
  # twice, for the site and for the platform.
  defp ends(socket, needs) do
    user = socket.assigns[:current_user]

    on_site =
      for {at, tier} <- Scoping.tier_changes(user, KilnCMSWeb.Tenant.current_org_id(socket)),
          do: {at, if(admits?(needs, tier), do: :judge_again, else: {:leave, needs})}

    case platform_end(user) do
      nil -> on_site
      at -> [{at, :judge_again} | on_site]
    end
  end

  # When a platform admin stops being one. `nil` for a standing admin, and for
  # anyone else.
  defp platform_end(%{role: role} = user) when role != :admin do
    if RoleGrant.effective_role(user) == :admin, do: user.granted_role_expires_at
  end

  defp platform_end(_standing_admin_or_nobody), do: nil

  defp admits?(:editor, tier), do: tier in [:editor, :admin]
  defp admits?(:admin, tier), do: tier == :admin

  defp past?(nil), do: false
  defp past?(%DateTime{} = at), do: not DateTime.after?(at, DateTime.utc_now())

  # --- hooks -------------------------------------------------------------------

  # Also without an end to note: one may come (`renew/2`), and these hooks go ahead of
  # the page's own.
  defp note(%{private: %{@key => state}} = socket, ends) do
    if state.timer, do: Process.cancel_timer(state.timer)
    # What the route needs is listed first, so it is what a page that lost both
    # at once names, as a new visit would.
    arm(socket, state.ends ++ ends)
  end

  defp note(socket, ends) do
    if LiveView.connected?(socket) do
      socket
      |> arm(ends)
      |> PageHold.attach()
      |> attach_params()
      |> LiveView.attach_hook(:role_expiry_event, :handle_event, &handle_event/3)
      |> LiveView.attach_hook(:role_expiry_info, :handle_info, &handle_info/2)
      |> LiveView.attach_hook(:role_expiry_async, :handle_async, &handle_async/3)
    else
      socket
    end
  end

  # Only a page the router opened has any.
  defp attach_params(%{router: nil} = socket), do: socket

  defp attach_params(socket),
    do: LiveView.attach_hook(socket, :role_expiry_params, :handle_params, &handle_params/3)

  defp arm(socket, []) do
    Process.delete(@ends_at)
    LiveView.put_private(socket, @key, %{ends: [], timer: nil, waiting: nil})
  end

  defp arm(socket, ends) do
    next = ends |> Enum.map(&elem(&1, 0)) |> Enum.min(DateTime)
    # One more than the whole milliseconds left, so it never fires early.
    wait = max(DateTime.diff(next, DateTime.utc_now(), :millisecond), 0) + 1
    timer = Process.send_after(self(), :kiln_role_expiry, min(wait, @max_wait_ms))

    Process.put(@ends_at, next)
    LiveView.put_private(socket, @key, %{ends: ends, timer: timer, waiting: nil})
  end

  defp handle_params(_params, uri, socket) do
    judged = if waits_for_page?(socket), do: {:halt, socket}, else: check(socket)
    with {:halt, socket} <- judged, do: {:halt, PageHold.keep_patch(socket, uri)}
  end

  # A waiting page's never come here (`KilnCMSWeb.PageHold`).
  defp handle_async(_name, _result, socket), do: check(socket)

  defp handle_event(event, _params, socket) do
    resend = resend_event(socket)

    if waits_for_page?(socket) and event != resend do
      {:halt, %{taken: false}, socket}
    else
      case check(socket) do
        {:halt, socket} when resend == nil -> {:halt, PageHold.miss(socket)}
        {:halt, socket} -> {:halt, %{taken: false}, PageHold.miss(socket)}
        {:cont, socket} -> {:cont, sent_again(socket)}
      end
    end
  end

  # The browser's answer to `component_dropped/1`: the page itself was judged before.
  defp sent_again(socket) do
    if PageHold.held?(socket, :role),
      do: socket |> rearm() |> PageHold.release(:role),
      else: socket
  end

  # The time to ask again has come. A page that dropped an event is not judged
  # here but by what its browser sends now.
  defp handle_info(:kiln_role_expiry_again, socket) do
    cond do
      not PageHold.held?(socket, :role) -> {:halt, socket}
      waits_for_other?(socket) -> {:halt, wait(socket)}
      waits_for_page?(socket) -> {:halt, ask_again(socket, true)}
      true -> judge(socket)
    end
  end

  # The timer.
  defp handle_info(:kiln_role_expiry, socket),
    do: if(PageHold.held?(socket, :role), do: {:halt, socket}, else: judge(socket))

  # Not the timer's message: an event was lost, whatever is decided, and whether or
  # not another message had the page judged already.
  defp handle_info(:kiln_role_expiry_component_dropped, socket) do
    judged = if PageHold.held?(socket, :role), do: {:halt, socket}, else: check(socket)

    case judged do
      {:cont, socket} -> {:halt, component_dropped(socket)}
      {:halt, socket} -> {:halt, PageHold.miss(socket)}
    end
  end

  # A waiting page's never come here (`KilnCMSWeb.PageHold`).
  defp handle_info(message, socket),
    do: with({:halt, socket} <- check(socket), do: {:halt, PageHold.keep(socket, message)})

  defp judge(socket) do
    case check(socket) do
      {:cont, socket} -> {:halt, rearm(socket)}
      halt -> halt
    end
  end

  # The page goes on, and its browser has something this process never got.
  defp component_dropped(socket) do
    cond do
      # That rule asks for it.
      PageHold.held?(socket) -> PageHold.miss(socket)
      resend_event(socket) -> socket |> ask_again(true) |> PageHold.miss()
      # Every form sends again by itself (`assets/js/held_typing.js`).
      true -> LiveView.push_event(socket, "kiln:decided", %{})
    end
  end

  # The timer fired and nothing had ended yet (a long grant, looked at daily),
  # or a hook already acted on it.
  defp rearm(%{private: %{@key => %{ends: ends, timer: timer}}} = socket) do
    if timer, do: Process.cancel_timer(timer)
    arm(socket, ends)
  end

  defp check(%{private: %{@key => %{ends: ends}}} = socket) do
    case Enum.split_with(ends, fn {at, _step} -> past?(at) end) do
      {[], _ahead} ->
        {:cont, socket}

      {ended, _ahead} ->
        needs = Enum.find_value(ended, &needed/1)

        cond do
          needs != nil and not extended?(socket, needs) -> {:halt, leave(socket, needs)}
          waits_for_other?(socket) -> {:halt, wait(socket)}
          true -> judge_again(socket)
        end
    end
  end

  # Whether the role was given for longer since. Not when that can't be read.
  defp extended?(_socket, :platform), do: false
  defp extended?(socket, _needs), do: match?({:ok, _ahead}, look_ahead_afresh(socket))

  # Another rule goes first: to judge draws the page, over typing it has dropped.
  # `AccessHold` settles the role with `renew/2`.
  defp waits_for_other?(socket),
    do: PageHold.held?(socket, :idle) or PageHold.held?(socket, :access)

  @doc false
  # The ends ahead of the page by the membership as it is, `{:leave, needs}` when it
  # doesn't open the route. To be asked before `page_decision/1`, for `renew/2`.
  @spec look_ahead(LiveView.Socket.t()) ::
          {:ok, [{DateTime.t(), term()}]} | {:leave, :editor | :admin} | :undecided
  def look_ahead(%{private: %{@needs => needs}} = socket) do
    # In this order, as in `attach/2`.
    ends = ends(socket, needs)

    if admits?(needs, LiveUserAuth.effective_tier(socket)),
      do: {:ok, ends},
      else: {:leave, needs}
  rescue
    Scoping.LookupError -> :undecided
  end

  def look_ahead(_no_route), do: {:ok, []}

  defp look_ahead_afresh(socket) do
    Scoping.forget(socket.assigns.current_user, KilnCMSWeb.Tenant.current_org_id(socket))
    look_ahead(socket)
  end

  @doc false
  # The page was judged and goes on, with these ends ahead (`look_ahead/1`) in place of
  # those it had: what had ended is behind that judgement. Judged a second time, and
  # undecided then, the page would be drawn and its typing still dropped.
  @spec renew(LiveView.Socket.t(), [{DateTime.t(), term()}]) :: LiveView.Socket.t()
  def renew(%{private: %{@key => %{ends: ends}}} = socket, ahead) do
    # `on_mount/4`'s, which is the account's own and no membership says.
    platform = Enum.filter(ends, &match?({_at, {:leave, :platform}}, &1))
    settle(socket, ahead ++ platform)
  end

  def renew(socket, _no_route), do: socket

  defp needed({_at, {:leave, needs}}), do: needs
  defp needed({_at, :judge_again}), do: nil

  # --- then --------------------------------------------------------------------

  defp judge_again(%{view: view} = socket) do
    with {:ok, ahead} <- look_ahead_afresh(socket),
         {:ok, judged} <- decision_or_row(socket) do
      {:cont, renew(judged, ahead)}
    else
      # What had ended is still noted, so every hook asks again too.
      :undecided ->
        Logger.warning("#{inspect(view)} could not be judged again after a role ended")
        {:halt, ask_again(socket, false)}

      {:leave, needs} ->
        {:halt, leave(socket, needs)}

      :rejoin ->
        rejoin()
    end
  end

  @doc false
  # `page_decision/1`, except that a new document whose row is in the database goes on
  # from it: another process would make a second one.
  @spec decision_or_row(LiveView.Socket.t()) ::
          {:ok, LiveView.Socket.t()}
          | :rejoin
          | :undecided
          | {:leave, atom() | {:type, String.t()}}
  def decision_or_row(socket) do
    with :rejoin <- page_decision(socket),
         true <- AccessHold.made_row?(socket) do
      {:ok, as_standing(socket)}
    else
      false -> :rejoin
      decided -> decided
    end
  end

  @doc """
  What `c:role_ended/1` says of the page now, `:rejoin` without one. For
  `KilnCMSWeb.AccessHold`, which found the person's access changed.
  """
  @spec page_decision(LiveView.Socket.t()) ::
          {:ok, LiveView.Socket.t()}
          | :rejoin
          | :undecided
          | {:leave, :editor | :admin | :platform | {:type, String.t()}}
  def page_decision(%{view: view} = socket) do
    if function_exported?(view, :role_ended, 1),
      do: decision(view, as_standing(socket)),
      else: :rejoin
  end

  # A page that crashed here would lose the text it stayed open for, so a
  # database that did not answer is not let through as a crash.
  defp decision(view, socket) do
    view.role_ended(socket)
  rescue
    error in [
      DBConnection.ConnectionError,
      Postgrex.Error,
      Ash.Error.Unknown,
      Scoping.LookupError
    ] ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      :undecided
  end

  # --- waiting -----------------------------------------------------------------

  # Whether only what its browser sends again can decide the page.
  defp waits_for_page?(socket) do
    PageHold.held?(socket, :role) and PageHold.missed?(socket) and resend_event(socket) != nil
  end

  @doc "What `c:resend_event/1` names for the page now, `nil` without one."
  @spec resend_event(LiveView.Socket.t()) :: String.t() | nil
  def resend_event(%{view: view} = socket) do
    if function_exported?(view, :resend_event, 1), do: view.resend_event(socket)
  end

  # Look again in a moment.
  defp wait(%{private: %{@key => state}} = socket) do
    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :kiln_role_expiry_again, @undecided_ms)

    socket
    |> LiveView.put_private(@key, %{state | timer: timer})
    |> PageHold.hold(:role)
  end

  # `since`, in milliseconds of monotonic time, is when nobody could say first.
  # The time spent waiting for the session doesn't count.
  defp ask_again(%{private: %{@key => state}} = socket, send_again?) do
    now = System.monotonic_time(:millisecond)
    waiting = state.waiting || %{since: now}
    if now - waiting.since >= give_up_ms(socket), do: rejoin()

    # An event, not an assign: a patch would draw the page over the typing.
    socket
    |> LiveView.put_private(@key, %{state | waiting: waiting})
    |> wait()
    |> LiveView.push_event("kiln:undecided", %{send_again: send_again?})
  end

  defp give_up_ms(socket),
    do: if(resend_event(socket), do: @give_up_ms, else: @give_up_unsent_ms)

  defp settle(socket, ahead) do
    socket = rearm(LiveView.put_private(socket, @key, %{socket.private[@key] | ends: ahead}))

    if PageHold.held?(socket, :role),
      do: socket |> PageHold.forget_async() |> PageHold.release(:role),
      else: socket
  end

  # With the account as it is now.
  defp as_standing(socket), do: assign(socket, :current_user, standing(socket))

  # The account as loaded, without the grant that ended. Any other change to it
  # drops the socket, so there is nothing else to read again. The mark tells it
  # apart from the account before: a role granted on the site's membership is
  # not on this struct, and a component that keeps what it read knows by its
  # actor changing that it has to read again.
  defp standing(%{assigns: %{current_user: user}}) do
    user =
      if RoleGrant.live?(user),
        do: user,
        else: %{user | granted_role: nil, granted_role_expires_at: nil}

    Ash.Resource.put_metadata(user, :role_ended, System.unique_integer([:monotonic]))
  end

  # A channel that ends this way is joined again by the client after about a
  # second, with the session it has: the route's hooks and `mount/3` run from
  # the start.
  # `:shutdown`, so it is no crash to report.
  @spec rejoin() :: no_return()
  defp rejoin, do: exit({:shutdown, :role_ended})

  # `push_navigate`, not `redirect`: it takes the page's hooks down first, so
  # the browser's unsaved-changes prompt can't hold it on screen.
  defp leave(socket, needs) do
    socket
    |> LiveView.put_flash(:info, gettext("Your temporary access has ended."))
    |> LiveView.push_navigate(to: AccessDenied.path(needs))
  end
end
