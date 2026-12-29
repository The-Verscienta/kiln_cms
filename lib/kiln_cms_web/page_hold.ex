defmodule KilnCMSWeb.PageHold do
  @moduledoc """
  Holds a console page as it is while nobody can say whether the person may
  still be there.

  Three rules can put a page on hold, each for a reason of its own:
  `KilnCMSWeb.IdleSession` (`:idle`: the session can't be judged),
  `KilnCMSWeb.RoleExpiry` (`:role`: a role behind the page has ended, and what is
  left can't be read) and `KilnCMSWeb.AccessHold` (`:access`: something the page did
  needed the person's memberships, and they can't be read). Each drops the events
  and patches that meet it. What the
  page's browser holds is then ahead of what its process knows, and anything
  that draws the page puts the older text back over it. So while any rule holds
  the page:

    * **messages and async results are kept**, whatever sent them: a presence
      change, a field lock, another editor's save, an autosave that came due.
      Once no rule holds the page they arrive in the order they came, ahead
      of what came after. Not kept is what decides about the person: the hooks
      `KilnCMSWeb.LiveUserAuth` attaches before this one (the admin allowlist,
      the session, its policy, the second factor, a sign-out from elsewhere) and the
      messages of `KilnCMSWeb.RoleExpiry` and `KilnCMSWeb.AccessHold` themselves;
    * **the last patch dropped is kept** among them, since the browser shows its
      URL already. The page then patches there itself;
    * the browser shows a notice (`assets/js/connection_notice.js`) from
      `kiln:undecided` until `kiln:decided`, which goes out when no rule holds the
      page any more.

  What was typed meanwhile is sent again: the content editor's form and the text
  edited in place when the server asks (`c:KilnCMSWeb.RoleExpiry.resend_event/1`),
  every other form once the page is given back or mounted afresh
  (`assets/js/held_typing.js`), which says so if some of it has no place there.

  ## When the page is not given back

  **The session turns out to be over.** The page goes to sign-in, or to set up a
  second factor, and what was kept goes with it.

  **More than 500 messages came.** They are let go, and the page mounts afresh
  when the hold ends. It reads everything again, and its browser sends its forms
  as after any reconnect. One exception: a new document whose row was made just
  before `KilnCMSWeb.AccessHold` held it goes on from that row, and reads it.

  ## Text taken in before the hold

  A page that saves by itself names how with `c:save_taken_in/1`. An autosave of
  what it had taken in before the hold then still runs in two cases:

    * the session ended by going **idle** (`store_taken_in/1`);
    * the session proved active and the page is about to mount afresh, with a
      browser that does not send everything again.

  Nothing is written for any other reason a page is left: signed out from
  elsewhere, "sign out everyone", a changed password, a session that is gone, a
  second factor that is owed. Nor once a role behind the page has ended. A
  second tab is signed out from elsewhere when another tab finds the session
  idle first, so it saves nothing either.

  In both cases the save runs with **the access of now**, not that of the mount.
  The account is read again and its membership too, past what the process
  remembers, and the write goes through the content policies as that account. It
  is not attempted when the account can't be read, is gone or anonymized, has
  another password, or owes the site a second factor.

  ## What is not kept

  A LiveComponent's async result and an upload's progress callback have no hook
  a LiveView could use, and are not kept.

  Frames from the browser that arrive at the very moment the page is given back
  can overtake one another.
  """
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.AccessHold
  alias KilnCMSWeb.RoleExpiry
  alias KilnCMSWeb.SecondFactorGate
  alias Phoenix.LiveView

  @key :kiln_page_hold
  @most_kept 500

  # `by`: the rules that hold the page. `missed?`: whether an event or a patch
  # was dropped. `kept`: the last one first, `:too_many` past the most.
  # `patching?`: whether the next patch is one made up for. `role_ended?`:
  # whether a role behind the page ended during the hold, judged since or not.
  # `needed`: what a page with too many still can't go on without.
  @none %{
    by: [],
    missed?: false,
    kept: [],
    count: 0,
    patching?: false,
    role_ended?: false,
    needed: []
  }

  @type rule :: :idle | :role | :access

  @doc """
  Stores the text the page has taken in and not saved yet, as its autosave
  would. Called when an idle page is about to be left, or an active one mounted
  afresh, out of a hold. `:current_user` is the account as read just now, not as
  mounted: write as that one, through the policies. Only for a page that saves
  by itself.
  """
  @callback save_taken_in(LiveView.Socket.t()) :: LiveView.Socket.t()

  @doc """
  Attach to a connected mount, after every hook whose messages must not wait.
  Attaching twice does nothing.
  """
  @spec attach(LiveView.Socket.t()) :: LiveView.Socket.t()
  def attach(%{private: %{@key => _state}} = socket), do: socket

  def attach(socket) do
    if LiveView.connected?(socket) do
      socket
      |> LiveView.put_private(@key, @none)
      |> LiveView.attach_hook(:page_hold_info, :handle_info, &handle_info/2)
      |> LiveView.attach_hook(:page_hold_async, :handle_async, &handle_async/3)
    else
      socket
    end
  end

  @doc "Whether any rule holds the page."
  @spec held?(LiveView.Socket.t()) :: boolean()
  def held?(socket), do: state(socket).by != []

  @doc "Whether `rule` holds the page."
  @spec held?(LiveView.Socket.t(), rule()) :: boolean()
  def held?(socket, rule), do: rule in state(socket).by

  @doc "Whether the page, now held, has dropped an event or a patch."
  @spec missed?(LiveView.Socket.t()) :: boolean()
  def missed?(socket), do: state(socket).missed?

  @doc "Whether the patch being handled is made up for, not one of the person's now."
  @spec patching?(LiveView.Socket.t()) :: boolean()
  def patching?(socket), do: state(socket).patching?

  @doc "Hold the page for `rule`."
  @spec hold(LiveView.Socket.t(), rule()) :: LiveView.Socket.t()
  def hold(socket, rule) do
    state = state(socket)
    by = Enum.uniq([rule | state.by])
    put(socket, %{state | by: by, role_ended?: state.role_ended? or rule == :role})
  end

  @doc "Note that a held page dropped an event or a patch."
  @spec miss(LiveView.Socket.t()) :: LiveView.Socket.t()
  def miss(socket),
    do: if(held?(socket), do: put(socket, %{state(socket) | missed?: true}), else: socket)

  @doc """
  Tells the browser, from a LiveComponent's own `socket`, that the event was not
  taken: in the answer to it, ahead of anything that draws the older value again
  (`assets/js/untaken.js`). By itself it brings nothing back: the component tells the
  page too, whose rule then has the browser send again what it holds, with
  `kiln:undecided` and its `send_again`, or with `kiln:decided` for a page without a
  `c:KilnCMSWeb.RoleExpiry.resend_event/1`.
  """
  @spec dropped(LiveView.Socket.t()) :: LiveView.Socket.t()
  def dropped(component_socket),
    do: LiveView.push_event(component_socket, "kiln:dropped", %{})

  @doc "Keep `message` for when the page is given back. Nothing for one not held."
  @spec keep(LiveView.Socket.t(), term()) :: LiveView.Socket.t()
  def keep(socket, message) do
    state = state(socket)

    cond do
      state.by == [] or state.kept == :too_many ->
        socket

      state.count >= @most_kept ->
        Logger.warning("#{inspect(socket.view)} was held too long to keep its messages")
        put(socket, %{state | kept: :too_many, needed: AccessHold.needed(socket, state.kept)})

      true ->
        put(socket, %{state | kept: [message | state.kept], count: state.count + 1})
    end
  end

  @doc "Keep the `result` of the async task `name`, to be handled then."
  @spec keep_async(LiveView.Socket.t(), term(), term()) :: LiveView.Socket.t()
  def keep_async(socket, name, result), do: keep(socket, {@key, :async, name, result})

  @doc """
  Keep the patch to `uri`, in place of any before it. The path and query only:
  the host is the browser's to claim, and a path that starts with two slashes
  would name another one.
  """
  @spec keep_patch(LiveView.Socket.t(), String.t() | term()) :: LiveView.Socket.t()
  def keep_patch(socket, uri) when is_binary(uri) do
    %URI{path: path, query: query} = URI.parse(uri)
    to = URI.to_string(%URI{path: "/" <> String.trim_leading(path || "", "/"), query: query})

    socket
    |> put(%{state(socket) | patching?: false})
    |> forget(&match?({@key, :patch, _to}, &1))
    |> keep({@key, :patch, to})
  end

  def keep_patch(socket, _not_routed), do: socket

  @doc "Drop the async results kept so far, for a role that has ended."
  @spec forget_async(LiveView.Socket.t()) :: LiveView.Socket.t()
  def forget_async(socket), do: forget(socket, &match?({@key, :async, _name, _result}, &1))

  @doc """
  `rule` holds the page no more. When none does, what was kept arrives and the
  browser is told.
  """
  @spec release(LiveView.Socket.t(), rule()) :: LiveView.Socket.t()
  def release(socket, rule) do
    state = state(socket)

    cond do
      rule not in state.by -> socket
      state.by == [rule] -> give_back(socket, state)
      true -> put(socket, %{state | by: List.delete(state.by, rule)})
    end
  end

  @doc """
  Store what a held page had taken in before the hold, if the account may still
  write it (see the moduledoc). Only for a session that ended by going idle, or
  that proved active: a write must not follow access being taken away.
  """
  @spec store_taken_in(LiveView.Socket.t()) :: LiveView.Socket.t()
  def store_taken_in(%{view: view} = socket) do
    with true <- function_exported?(view, :save_taken_in, 1),
         true <- held?(socket),
         false <- state(socket).role_ended? or RoleExpiry.ended?(),
         {:ok, account} <- account_now(socket) do
      socket |> Phoenix.Component.assign(:current_user, account) |> view.save_taken_in()
    else
      _nothing_to_store -> socket
    end
  rescue
    # A membership that can't be read, above all. The page is leaving, and a save
    # that fails must not keep it open, nor have it mounted again.
    error ->
      Logger.error(Exception.format(:error, error, __STACKTRACE__))
      socket
  end

  # --- internals ---------------------------------------------------------------

  defp give_back(socket, %{kept: :too_many, needed: [_ | _] = needed}),
    do: give_back(socket, needed)

  defp give_back(socket, %{kept: :too_many}) do
    # A browser that sends everything again brings this text too, and would find
    # a newer version than the one it was typed over.
    # Only `:idle` gives a page back that no role has ended behind, and only once
    # the session proved active (`store_taken_in/1` asks about the role).
    unless RoleExpiry.resend_event(socket), do: store_taken_in(socket)
    exit({:shutdown, :held_too_long})
  end

  defp give_back(socket, %{kept: kept}), do: give_back(socket, kept)

  defp give_back(socket, kept) do
    # Ahead of what came after them.
    for message <- Enum.reverse(kept) ++ queued(), do: send(self(), message)

    socket |> put(@none) |> LiveView.push_event("kiln:decided", %{})
  end

  defp queued do
    receive do
      message -> [message | queued()]
    after
      0 -> []
    end
  end

  # The account and its access as they are now. The one in the assigns was loaded
  # at mount, and the membership may be remembered from a few seconds ago.
  defp account_now(%{assigns: %{current_user: %{} = mounted, current_org: %{id: org_id}}}) do
    Scoping.forget(mounted, org_id)

    with {:ok, %{anonymized_at: nil} = account} <-
           Accounts.get_user(mounted.id, actor: mounted, not_found_error?: false),
         true <- account.hashed_password == mounted.hashed_password,
         false <- SecondFactorGate.held?(account, org_id, fresh?: true) do
      {:ok, account}
    else
      _withdrawn_or_unknown -> :error
    end
  end

  defp account_now(_no_account), do: :error

  # These act when the rule itself is ready to, held page or not.
  defp handle_info(message, socket)
       when message in [
              :kiln_role_expiry,
              :kiln_role_expiry_again,
              :kiln_role_expiry_component_dropped
            ],
       do: {:cont, socket}

  defp handle_info(message, socket) do
    if held?(socket), do: {:halt, keep(socket, message)}, else: arrive(message, socket)
  end

  # Through the router's and every hook's hands, as any patch.
  defp arrive({@key, :patch, to}, socket) do
    # `handle_params` runs before the next message is looked at.
    patched = LiveView.push_patch(socket, to: to, replace: true)
    send(self(), {@key, :patched})
    {:halt, put(patched, %{state(patched) | patching?: true})}
  rescue
    # The browser named the path, and LiveView refuses some. Its URL is not made
    # up for then, which is no reason to lose the rest of what was kept.
    ArgumentError -> {:halt, socket}
  end

  defp arrive({@key, :patched}, socket),
    do: {:halt, put(socket, %{state(socket) | patching?: false})}

  # No hook sees it now, so a role that ended this moment is asked about here.
  defp arrive({@key, :async, name, result}, %{view: view} = socket) do
    if RoleExpiry.ended?() do
      {:halt, socket}
    else
      {:noreply, socket} = view.handle_async(name, result, socket)
      {:halt, socket}
    end
  end

  defp arrive(_message, socket), do: {:cont, socket}

  defp handle_async(name, result, socket) do
    if held?(socket),
      do: {:halt, keep_async(socket, name, result)},
      else: {:cont, socket}
  end

  defp forget(socket, which) do
    case state(socket) do
      %{kept: kept} = state when is_list(kept) ->
        kept = Enum.reject(kept, which)
        put(socket, %{state | kept: kept, count: length(kept)})

      _too_many ->
        socket
    end
  end

  defp state(%{private: private}), do: Map.get(private, @key, @none)
  defp put(socket, state), do: LiveView.put_private(socket, @key, state)
end
