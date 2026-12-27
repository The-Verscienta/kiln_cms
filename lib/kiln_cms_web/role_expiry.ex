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
  saved (`assets/js/connection_notice.js`), loads nothing and takes nothing in.
  It is asked again every few seconds, and at every event. Messages are kept
  and arrive, in order, once it is decided that the person may stay: an
  autosave that came due, or another editor's save.

  Events are dropped. For a page that would lose typing by that, `c:resend_event/1`
  names the event its browser sends everything on screen with. Once such a page
  has dropped one, only that event can decide: anything else would draw the
  page over the typing first.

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
  temporary role is behind gets no hook and no timer.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  require Logger

  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.AccessDenied
  alias KilnCMSWeb.InlineEditing
  alias KilnCMSWeb.LiveUserAuth
  alias Phoenix.LiveView

  @key :kiln_role_expiry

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
      do: {:cont, note(socket, ends)},
      else: {:halt, leave(socket, needs)}
  end

  @doc """
  Whether an event a LiveComponent is about to handle may run: `false` once a
  role behind the page has ended, when the LiveView is told to act on it.
  """
  @spec component_event?() :: boolean()
  def component_event? do
    if ended?() do
      send(self(), :kiln_role_expiry)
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

  defp note(socket, []), do: socket

  defp note(%{private: %{@key => state}} = socket, ends) do
    Process.cancel_timer(state.timer)
    # What the route needs is listed first, so it is what a page that lost both
    # at once names, as a new visit would.
    arm(socket, state.ends ++ ends)
  end

  defp note(socket, ends) do
    if LiveView.connected?(socket) do
      socket
      |> arm(ends)
      |> LiveView.attach_hook(:role_expiry_params, :handle_params, &handle_params/3)
      |> LiveView.attach_hook(:role_expiry_event, :handle_event, &handle_event/3)
      |> LiveView.attach_hook(:role_expiry_info, :handle_info, &handle_info/2)
      |> LiveView.attach_hook(:role_expiry_async, :handle_async, &handle_async/3)
    else
      socket
    end
  end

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

  defp handle_params(_params, _uri, socket),
    do: if(waits_for_page?(socket), do: {:halt, socket}, else: check(socket))

  defp handle_async(_name, _result, socket),
    do: if(waiting(socket), do: {:halt, socket}, else: check(socket))

  defp handle_event(event, _params, socket) do
    resend = resend_event(socket)

    if waits_for_page?(socket) and event != resend do
      {:halt, %{taken: false}, socket}
    else
      case check(socket) do
        {:halt, socket} when resend == nil -> {:halt, miss(socket)}
        {:halt, socket} -> {:halt, %{taken: false}, miss(socket)}
        decided -> decided
      end
    end
  end

  # The time to ask again has come. A page that dropped an event is not judged
  # here but by what its browser sends now.
  defp handle_info(:kiln_role_expiry_again, socket) do
    cond do
      waiting(socket) == nil -> {:halt, socket}
      waits_for_page?(socket) -> {:halt, ask_again(socket, true)}
      true -> judge(socket)
    end
  end

  # The timer, or an event a component was sent (`component_event?/0`).
  defp handle_info(:kiln_role_expiry, socket),
    do: if(waiting(socket), do: {:halt, miss(socket)}, else: judge(socket))

  defp handle_info(message, socket) do
    if waiting(socket) do
      {:halt, keep(socket, message)}
    else
      with {:halt, socket} <- check(socket), do: {:halt, keep(socket, message)}
    end
  end

  defp judge(socket) do
    case check(socket) do
      {:cont, socket} -> {:halt, rearm(socket)}
      halt -> halt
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

      {ended, ahead} ->
        case Enum.find_value(ended, &needed/1) do
          nil -> judge_again(socket, ahead)
          needs -> {:halt, leave(socket, needs)}
        end
    end
  end

  defp needed({_at, {:leave, needs}}), do: needs
  defp needed({_at, :judge_again}), do: nil

  # --- then --------------------------------------------------------------------

  defp judge_again(%{view: view} = socket, ahead) do
    if function_exported?(view, :role_ended, 1) do
      case decision(view, Phoenix.Component.assign(socket, :current_user, standing(socket))) do
        # What had ended is still noted, so every hook asks again too.
        :undecided ->
          Logger.warning("#{inspect(view)} could not be judged again after a role ended")
          {:halt, ask_again(socket, false)}

        {:ok, socket} ->
          {:cont, settle(socket, ahead)}

        {:leave, needs} ->
          {:halt, leave(socket, needs)}

        :rejoin ->
          rejoin()
      end
    else
      rejoin()
    end
  end

  # A page that crashed here would lose the text it stayed open for, so a
  # database that did not answer is not let through as a crash.
  defp decision(view, socket) do
    view.role_ended(socket)
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error, Ash.Error.Unknown] ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      :undecided
  end

  # --- waiting -----------------------------------------------------------------

  # `since` in milliseconds of monotonic time, whether an event was dropped
  # (`missed?`), and the messages `kept`, the last one first.
  defp waiting(%{private: %{@key => %{waiting: waiting}}}), do: waiting

  # Whether only what its browser sends again can decide the page.
  defp waits_for_page?(socket),
    do: match?(%{missed?: true}, waiting(socket)) and resend_event(socket) != nil

  defp miss(socket), do: update_waiting(socket, &%{&1 | missed?: true})
  defp keep(socket, message), do: update_waiting(socket, &%{&1 | kept: [message | &1.kept]})

  # Nothing for a page that is leaving instead.
  defp update_waiting(%{private: %{@key => %{waiting: %{} = waiting} = state}} = socket, change),
    do: LiveView.put_private(socket, @key, %{state | waiting: change.(waiting)})

  defp update_waiting(socket, _change), do: socket

  defp resend_event(%{view: view} = socket) do
    if function_exported?(view, :resend_event, 1), do: view.resend_event(socket)
  end

  defp ask_again(%{private: %{@key => state}} = socket, send_again?) do
    now = System.monotonic_time(:millisecond)
    waiting = state.waiting || %{since: now, missed?: false, kept: []}
    if now - waiting.since >= give_up_ms(socket), do: rejoin()

    if state.timer, do: Process.cancel_timer(state.timer)
    timer = Process.send_after(self(), :kiln_role_expiry_again, @undecided_ms)

    # An event, not an assign: a patch would draw the page over the typing.
    socket
    |> LiveView.put_private(@key, %{state | timer: timer, waiting: waiting})
    |> LiveView.push_event("kiln:undecided", %{send_again: send_again?})
  end

  defp give_up_ms(socket),
    do: if(resend_event(socket), do: @give_up_ms, else: @give_up_unsent_ms)

  defp settle(socket, ahead) do
    waiting = waiting(socket)
    socket = rearm(LiveView.put_private(socket, @key, %{socket.private[@key] | ends: ahead}))

    if waiting do
      # Ahead of what came after them.
      for message <- Enum.reverse(waiting.kept) ++ queued(), do: send(self(), message)
      LiveView.push_event(socket, "kiln:decided", %{})
    else
      socket
    end
  end

  defp queued do
    receive do
      message -> [message | queued()]
    after
      0 -> []
    end
  end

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
