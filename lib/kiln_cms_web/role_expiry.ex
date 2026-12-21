defmodule KilnCMSWeb.RoleExpiry do
  @moduledoc """
  Closes a console page when the temporary role it was opened with ends.

  The route judges the tier once, at mount. Every write that changes a role
  drops the account's live sockets, so the next mount judges it again, but a
  temporary role (`KilnCMS.Accounts.RoleGrant`) ends by the clock and writes
  nothing. So a page whose tier ends that way notes when, at mount, and from
  then on shows and loads nothing more: it goes to the access-denied page a new
  visit would get.

  `KilnCMSWeb.LiveUserAuth` attaches it to every page of the editor and admin
  `live_session`s, plugin pages included. The moment comes from
  `KilnCMS.Accounts.Scoping.tier_changes/2`, the decision the mount itself
  makes: it covers a role granted on the account or on the site's membership,
  and a page keeps working when another role still admits its reader (a
  temporary admin on an editor page).

  A page that needs a **platform** admin asks for more than its route does, so
  it declares that beside its own mount check:

      on_mount {KilnCMSWeb.RoleExpiry, :platform}

  Two things act on that moment, and neither reads the database:

    * a timer, so a page nobody touches closes too, and an event a
      LiveComponent handles itself, which no LiveView hook sees, has no page
      left to run in;
    * a comparison with the clock before every patch, event, message and async
      result, for one that is already waiting ahead of the timer's message.

  A page no temporary role is behind gets no hook and no timer.
  """

  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.AccessDenied
  alias KilnCMSWeb.LiveUserAuth
  alias Phoenix.LiveView

  @key :kiln_role_expiry

  # A timer takes at most about 49 days; look again daily rather than arm one
  # for the whole of a long grant.
  @max_wait_ms :timer.hours(24)

  @doc false
  def on_mount(:platform, _params, _session, socket),
    do: {:cont, close_at(socket, platform_expiry(socket.assigns[:current_user]), :platform)}

  @doc """
  Attach to a page whose route needs the tier `needs` on the socket's org.
  Halts when the tier ended between the route's check and this one.
  """
  @spec attach(LiveView.Socket.t(), :editor | :admin) ::
          {:cont | :halt, LiveView.Socket.t()}
  def attach(socket, needs) when needs in [:editor, :admin] do
    # The changes ahead are read first: a role ending between the two lines is
    # then either listed or refused, never missed by both.
    expiry = tier_expiry(socket, needs)

    if admits?(needs, LiveUserAuth.effective_tier(socket)),
      do: {:cont, close_at(socket, expiry, needs)},
      else: {:halt, leave(socket, needs)}
  end

  # --- when --------------------------------------------------------------------

  defp tier_expiry(socket, needs) do
    socket.assigns[:current_user]
    |> Scoping.tier_changes(KilnCMSWeb.Tenant.current_org_id(socket))
    |> Enum.find_value(fn {at, tier} -> if not admits?(needs, tier), do: at end)
  end

  # When a platform admin stops being one. `nil` for a standing admin, and for
  # anyone else, whom the page's own mount sends away.
  defp platform_expiry(%{role: role} = user) when role != :admin do
    if RoleGrant.effective_role(user) == :admin, do: user.granted_role_expires_at
  end

  defp platform_expiry(_standing_admin_or_nobody), do: nil

  defp admits?(:editor, tier), do: tier in [:editor, :admin]
  defp admits?(:admin, tier), do: tier == :admin

  # --- hooks -------------------------------------------------------------------

  defp close_at(socket, nil, _needs), do: socket

  defp close_at(%{private: %{@key => state}} = socket, expires_at, needs) do
    # Both of a page's needs may end: the first to do so closes it.
    if DateTime.before?(expires_at, state.expires_at) do
      Process.cancel_timer(state.timer)
      arm(socket, expires_at, needs)
    else
      socket
    end
  end

  defp close_at(socket, expires_at, needs) do
    if LiveView.connected?(socket) do
      socket
      |> arm(expires_at, needs)
      |> LiveView.attach_hook(:role_expiry_params, :handle_params, fn _params, _uri, socket ->
        check(socket)
      end)
      |> LiveView.attach_hook(:role_expiry_event, :handle_event, fn _event, _params, socket ->
        check(socket)
      end)
      |> LiveView.attach_hook(:role_expiry_info, :handle_info, &handle_info/2)
      |> LiveView.attach_hook(:role_expiry_async, :handle_async, fn _name, _result, socket ->
        check(socket)
      end)
    else
      socket
    end
  end

  defp arm(socket, expires_at, needs) do
    # One more than the whole milliseconds left, so it never fires early.
    wait = max(DateTime.diff(expires_at, DateTime.utc_now(), :millisecond), 0) + 1
    timer = Process.send_after(self(), :kiln_role_expiry, min(wait, @max_wait_ms))

    LiveView.put_private(socket, @key, %{expires_at: expires_at, needs: needs, timer: timer})
  end

  defp handle_info(:kiln_role_expiry, %{private: %{@key => state}} = socket) do
    case check(socket) do
      {:cont, socket} -> {:halt, arm(socket, state.expires_at, state.needs)}
      halt -> halt
    end
  end

  defp handle_info(_message, socket), do: check(socket)

  defp check(%{private: %{@key => state}} = socket) do
    if DateTime.after?(state.expires_at, DateTime.utc_now()),
      do: {:cont, socket},
      else: {:halt, leave(socket, state.needs)}
  end

  defp leave(socket, needs), do: LiveView.redirect(socket, to: AccessDenied.path(needs))
end
