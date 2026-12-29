defmodule KilnCMSWeb.AccessHold do
  @moduledoc """
  Keeps a console page open when the person's memberships can't be read.

  What a member may see and write is asked of the database again every few
  seconds, and with no answer `KilnCMS.Accounts.Scoping` raises its `LookupError`
  rather than guess. A callback that ends that way would end the page with it,
  and the text only the page holds.

  `use KilnCMSWeb, :live_view` wraps the page's `handle_event/3`, `handle_info/2`,
  `handle_async/3` and `handle_params/3`, and `use KilnCMSWeb, :live_component` a
  component's `update/2` and `handle_event/3`. A callback that raises a
  `LookupError`, bare or inside an Ash error, is as if it had not run, and
  `KilnCMSWeb.PageHold` holds the page (`:access`). Any other error is not touched.
  A callback given to `attach_hook/4` is not one of the page's own: attach it with
  `attach_hook/4` from here.

  ## When the memberships can be read again

  They are asked for every few seconds. Nothing read earlier is gone by:

    * the tier no longer opens the route: the page goes to access-denied;
    * the membership is not the one the page was mounted with: a page with
      `c:KilnCMSWeb.RoleExpiry.role_ended/1` is judged by it, any other mounts
      afresh;
    * otherwise the page is given back as it was.

  The deadlines of the session, of a second factor and of a temporary role go on
  meanwhile, each by its own rule.

  ## What is made up for

  **What was typed** the browser sends again (`KilnCMSWeb.PageHold`), and a page that
  saves by itself does so then.

  **A message or an async result** that could not be handled arrives again, unless
  the page names another in its place (`c:instead_of/2`).

  **A click is never repeated**, Save included: it may have published something, or
  sent a mail. The person is told to look and press again.

  **A write can be stored before the read after it fails.** `note_stored/2` on its
  changeset notes that. The browser is told (`kiln:stored`), so that text typed since
  is not taken for text typed over an older version, and the page takes the stored
  version in with `c:access_restored/2`, ahead of everything else that waited.
  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.AccessDenied
  alias KilnCMSWeb.AshLookupErrors
  alias KilnCMSWeb.PageHold
  alias KilnCMSWeb.RoleExpiry
  alias Phoenix.LiveView

  require Logger

  @key :kiln_access_hold

  # In the process dictionary: a component has its own socket, and a changeset none.
  @attached {__MODULE__, :attached}
  @holding {__MODULE__, :holding}
  @running {__MODULE__, :running}
  @stored {__MODULE__, :stored}

  # On a component that has nothing to draw yet.
  @undrawn :kiln_undrawn

  @again_ms :timer.seconds(3)

  # The browser's own way to send typed text, which it sends again by itself.
  @typing ~w(update_block update_scalar rich_text_body rich_text_mirror)

  @typedoc "A write that was stored: the versions before and after, and what was written."
  @type stored :: %{
          id: String.t(),
          from: integer(),
          to: integer(),
          changes: map(),
          created?: boolean()
        }

  @doc """
  Brings the page up to date after a hold. `stored` are its own writes that were
  stored and that it never heard of, the first one first; `clicked` is the event the
  person has been told may not have gone through (a flash, `:error`), if any. May
  raise a `LookupError`, and is then called again.
  """
  @callback access_restored(LiveView.Socket.t(), %{
              stored: [stored()],
              clicked: String.t() | nil
            }) :: LiveView.Socket.t()

  @doc """
  The message to keep instead of one that could not be handled, `nil` for none: a
  message whose handling writes for a click must not do so by itself. Also asked with
  `{:event, event, params}`, for an event whose typing nothing else brings back.
  """
  @callback instead_of(message :: term(), LiveView.Socket.t()) :: term() | nil

  @optional_callbacks access_restored: 2, instead_of: 2

  # --- wrapping ----------------------------------------------------------------

  @doc false
  defmacro __before_compile__(env) do
    for {name, arity} = callback <- [
          handle_event: 3,
          handle_info: 2,
          handle_async: 3,
          handle_params: 3
        ],
        Module.defines?(env.module, callback) do
      args = Macro.generate_arguments(arity, __MODULE__)
      {given, [socket]} = Enum.split(args, -1)

      quote do
        defoverridable [{unquote(name), unquote(arity)}]

        @impl Phoenix.LiveView
        def unquote(name)(unquote_splicing(args)) do
          KilnCMSWeb.AccessHold.run(unquote(socket), {unquote(name), unquote(given)}, fn ->
            super(unquote_splicing(args))
          end)
        end
      end
    end
  end

  @doc """
  `Phoenix.LiveView.attach_hook/4` for a `:handle_event` or `:handle_info` hook that
  asks what the person may do.
  """
  @spec attach_hook(LiveView.Socket.t(), atom(), :handle_event | :handle_info, function()) ::
          LiveView.Socket.t()
  def attach_hook(socket, id, :handle_event, hook) when is_function(hook, 3) do
    LiveView.attach_hook(socket, id, :handle_event, fn event, params, socket ->
      socket
      |> run({:handle_event, [event, params]}, fn -> hook.(event, params, socket) end)
      |> halted()
    end)
  end

  def attach_hook(socket, id, :handle_info, hook) when is_function(hook, 2) do
    LiveView.attach_hook(socket, id, :handle_info, fn message, socket ->
      socket |> run({:handle_info, [message]}, fn -> hook.(message, socket) end) |> halted()
    end)
  end

  defp halted({:noreply, socket}), do: {:halt, socket}
  defp halted({:reply, reply, socket}), do: {:halt, reply, socket}
  defp halted(answer), do: answer

  @doc false
  # Only the outermost: a callback that calls another goes on from its answer.
  def run(socket, {_callback, _given} = what, fun) do
    if Process.get(@running) || not may_hold?(socket, what) do
      fun.()
    else
      Process.put(@running, true)
      Process.delete(@stored)

      try do
        fun.()
      rescue
        error -> put_off(socket, what, error, __STACKTRACE__)
      after
        Process.delete(@running)
      end
    end
  end

  # Without its first `handle_params/3` a page has nothing to show.
  defp may_hold?(%{private: %{@key => state}}, {callback, _given}),
    do: callback != :handle_params or state.params == :later

  defp may_hold?(_never_attached, _what), do: false

  defp put_off(socket, {callback, given}, error, stacktrace) do
    unless AshLookupErrors.lookup_error?(error), do: reraise(error, stacktrace)

    Logger.warning(
      "#{inspect(socket.view)} is on hold, access can't be read: #{Exception.message(error)}"
    )

    held = hold(socket, Enum.reverse(Process.get(@stored, [])))

    case {callback, given} do
      {:handle_event, [event, params]} ->
        held =
          held
          |> PageHold.miss()
          |> note_click(event, params)
          |> keep_message({:event, event, params})

        if RoleExpiry.resend_event(held),
          do: {:reply, %{taken: false}, held},
          else: {:noreply, held}

      {:handle_info, [message]} ->
        {:noreply, keep_message(held, message)}

      {:handle_async, [name, result]} ->
        {:noreply, PageHold.keep_async(held, name, result)}

      {:handle_params, [_params, uri]} ->
        {:noreply, held |> PageHold.keep_patch(uri) |> PageHold.miss()}
    end
  end

  # `hold/2` keeps this one itself.
  defp keep_message(socket, {@key, :restored}), do: socket

  defp keep_message(%{view: view} = socket, message) do
    event? = match?({:event, _event, _params}, message)

    instead =
      cond do
        function_exported?(view, :instead_of, 2) -> view.instead_of(message, socket)
        event? -> nil
        true -> message
      end

    cond do
      instead == nil -> socket
      event? -> PageHold.keep(socket, {@key, {:typed, instead}})
      true -> PageHold.keep(socket, instead)
    end
  end

  defp note_click(socket, event, params) do
    typing? = event in @typing or event == RoleExpiry.resend_event(socket)
    changed? = is_map(params) and is_map_key(params, "_target")

    if typing? or changed? or not KilnCMSWeb.IdleSession.activity_event?(event),
      do: socket,
      else: put_clicked(socket, event)
  end

  # --- components --------------------------------------------------------------

  @doc false
  # Whether a component may handle an event now. The page is told of one it may not.
  @spec component_event?() :: boolean()
  def component_event? do
    if Process.get(@holding), do: send(self(), {@key, :component, :dropped})
    not Process.get(@holding, false)
  end

  @doc false
  def component_event(socket, fun),
    do: for_component(fun, fn -> {:noreply, socket |> PageHold.dropped() |> tell(:event)} end)

  @doc false
  # The first `update/2` gives a component what it draws, so one that could not run
  # leaves a placeholder. What it was given is kept on it and given again after the
  # hold, under anything newer. A `send_update/2` that asks one thing of a component
  # is not mixed with that: it is sent again as it was, unless it writes.
  def component_update(module, %{@key => :again}, socket, update) do
    if socket.private[@key], do: draw(module, %{}, socket, update), else: {:ok, socket}
  end

  def component_update(module, assigns, socket, update) do
    cond do
      not asks?(assigns, socket) ->
        draw(module, assigns, socket, update)

      undrawn?(socket.assigns) ->
        {:ok, socket}

      true ->
        for_component(
          fn -> update.(assigns, socket) end,
          fn -> {:ok, ask_later(module, assigns, socket)} end
        )
    end
  end

  # One thing, of a component that is there, and not what it is drawn from.
  defp asks?(assigns, %{private: private, assigns: %{@undrawn => _drawn?}}) do
    case Map.keys(assigns) -- [:id, :flash, :myself] do
      [key] -> not is_map_key(private[@key] || %{}, key)
      _several -> false
    end
  end

  defp asks?(_assigns, _new), do: false

  # The editor's Save, asking a card to save first, gives up by its own timer.
  defp ask_later(_module, %{cascade: _asked}, socket), do: tell(socket, :update)

  # What the person clicked in another component.
  defp ask_later(_module, assigns, socket)
       when is_map_key(assigns, :picked) or is_map_key(assigns, :discard),
       do: tell(socket, :event)

  defp ask_later(module, assigns, socket), do: tell(socket, {:update, module, assigns})

  defp draw(module, assigns, socket, update) do
    given = Map.merge(socket.private[@key] || %{}, assigns)

    for_component(
      fn ->
        {:ok, socket} = update.(given, socket)
        {:ok, socket |> LiveView.put_private(@key, nil) |> assign(@undrawn, false)}
      end,
      fn -> {:ok, draw_later(module, given, socket)} end
    )
  end

  defp draw_later(module, given, socket) do
    socket = LiveView.put_private(socket, @key, given)
    tell(socket, {:update, module, %{:id => given.id, @key => :again}})

    if socket.assigns[@undrawn] == false,
      do: socket,
      else: assign(socket, %{@undrawn => true, id: given.id})
  end

  defp for_component(fun, put_off) do
    if Process.get(@attached) do
      try do
        fun.()
      rescue
        error ->
          unless AshLookupErrors.lookup_error?(error), do: reraise(error, __STACKTRACE__)
          put_off.()
      end
    else
      fun.()
    end
  end

  defp tell(socket, what) do
    send(self(), {@key, :component, what})
    socket
  end

  @doc false
  def undrawn?(assigns), do: assigns[@undrawn] == true

  @doc false
  def undrawn(assigns), do: ~H"<div id={@id} hidden></div>"

  # --- what was stored ---------------------------------------------------------

  @doc """
  Has `changeset` note that its write was stored, for `c:access_restored/2` in case
  what comes after it can't be read. `changes` is what the page needs to know its own
  write by.
  """
  @spec note_stored(Ash.Changeset.t(), map()) :: Ash.Changeset.t()
  def note_stored(changeset, changes \\ %{}) do
    from = Map.get(changeset.data, :lock_version) || 0

    note = fn _changeset, result ->
      with {:ok, record} <- result, true <- Process.get(@running) do
        stored = %{
          id: record.id,
          from: from,
          to: record.lock_version,
          changes: changes,
          created?: changeset.action_type == :create
        }

        Process.put(@stored, [stored | Process.get(@stored, [])])
      end

      result
    end

    # Ahead of the hook that reads the grants (`Changes.MaskHiddenFields`).
    Ash.Changeset.after_transaction(changeset, note, prepend?: true)
  end

  @doc false
  # Whether the page made the row it is for, and doesn't know yet.
  @spec made_row?(LiveView.Socket.t()) :: boolean()
  def made_row?(%{private: %{@key => state}}), do: Enum.any?(state.stored, & &1.created?)
  def made_row?(_never_attached), do: false

  @doc false
  # Of what was kept, what a page that made its row goes on with.
  @spec needed(LiveView.Socket.t(), [term()]) :: [term()]
  def needed(socket, kept),
    do: if(made_row?(socket), do: Enum.filter(kept, &match?({@key, _what}, &1)), else: [])

  @doc """
  Raises when `error`, returned by a write or a read, holds a `LookupError`; gives
  `error` back otherwise. For a callback that would tell the person it failed.
  """
  @spec raise_unreadable(error) :: error when error: term()
  defdelegate raise_unreadable(error), to: Scoping

  @doc """
  `check`, a question of what the person may do, asked while a page is drawn: `false`
  when it can't be answered, since nothing holds the page then.
  """
  @spec allowed?((-> boolean())) :: boolean()
  def allowed?(check) do
    check.()
  rescue
    error ->
      if AshLookupErrors.lookup_error?(error), do: false, else: reraise(error, __STACKTRACE__)
  end

  @doc """
  Runs `take`, which takes in a finished upload, or sends it on as `message` for
  after the hold: no hook sees an upload's progress. Read the file with
  `consume_upload/3`, which leaves it where it is then.
  """
  @spec upload(LiveView.Socket.t(), term(), (-> {:noreply, LiveView.Socket.t()})) ::
          {:noreply, LiveView.Socket.t()}
  def upload(socket, message, take) do
    if PageHold.held?(socket),
      do: {:noreply, PageHold.keep(socket, message)},
      else: run(socket, {:handle_info, [message]}, take)
  end

  @doc "`consume_uploaded_entry/3`, with a `take` that gives `{:ok, _}` or `{:error, _}`."
  @spec consume_upload(LiveView.Socket.t(), LiveView.UploadEntry.t(), (String.t() -> result)) ::
          result
        when result: {:ok, term()} | {:error, term()}
  def consume_upload(socket, entry, take) do
    taken = fn %{path: path} -> postpone_unreadable(fn -> take.(path) end) end

    with {:unreadable, error} <- LiveView.consume_uploaded_entry(socket, entry, taken),
         do: raise(error)
  end

  defp postpone_unreadable(take) do
    case take.() do
      {:error, error} = result ->
        if AshLookupErrors.lookup_error?(error),
          do: {:postpone, {:unreadable, error}},
          else: {:ok, result}

      result ->
        {:ok, result}
    end
  rescue
    error ->
      if AshLookupErrors.lookup_error?(error),
        do: {:postpone, {:unreadable, error}},
        else: reraise(error, __STACKTRACE__)
  end

  # --- hooks -------------------------------------------------------------------

  @doc """
  Attach to a connected mount whose route needs `needs`, `nil` for any tier. Ahead of
  `KilnCMSWeb.PageHold`, which keeps every message that comes after.
  """
  @spec attach(LiveView.Socket.t(), :editor | :admin | nil) :: LiveView.Socket.t()
  def attach(socket, needs) do
    if LiveView.connected?(socket) do
      Process.put(@attached, true)

      state = %{
        needs: needs,
        granted: granted(socket),
        params: :none,
        stored: [],
        clicked: nil,
        timer: nil
      }

      socket
      |> LiveView.put_private(@key, state)
      |> LiveView.attach_hook(:access_hold_info, :handle_info, &handle_info/2)
      |> LiveView.attach_hook(:access_hold_event, :handle_event, &handle_event/3)
      |> attach_params()
    else
      socket
    end
  end

  # Only a page the router opened has any.
  defp attach_params(%{router: nil} = socket), do: socket

  defp attach_params(socket),
    do: LiveView.attach_hook(socket, :access_hold_params, :handle_params, &handle_params/3)

  defp handle_info(:kiln_access_check, socket) do
    if PageHold.held?(socket, :access),
      do: {:halt, look_again(socket)},
      else: {:halt, socket}
  end

  defp handle_info({@key, :component, what}, socket) do
    socket = hold(socket, [])

    {:halt,
     case what do
       :event -> socket |> PageHold.miss() |> put_clicked("a component's")
       :dropped -> PageHold.miss(socket)
       {:update, _module, _assigns} -> PageHold.keep(socket, {@key, what})
       :update -> socket
     end}
  end

  # These are kept while the page is held.
  defp handle_info({@key, _what} = message, socket) do
    if PageHold.held?(socket), do: {:cont, socket}, else: {:halt, arrive(message, socket)}
  end

  defp handle_info(_message, socket), do: {:cont, socket}

  defp arrive({@key, :restored} = message, %{view: view} = socket) do
    {:noreply, socket} =
      run(socket, {:handle_info, [message]}, fn ->
        missed = Map.take(state(socket), [:stored, :clicked])
        socket = if missed.clicked, do: tell_clicked(socket), else: socket

        socket =
          if function_exported?(view, :access_restored, 2),
            do: view.access_restored(socket, missed),
            else: socket

        {:noreply, put(socket, %{state(socket) | stored: [], clicked: nil})}
      end)

    socket
  end

  defp arrive({@key, {:update, module, assigns}}, socket) do
    LiveView.send_update(module, assigns)
    socket
  end

  defp arrive({@key, {:typed, message}}, socket) do
    send(self(), message)
    socket
  end

  defp handle_event(event, _params, socket) do
    resend = RoleExpiry.resend_event(socket)

    cond do
      not PageHold.held?(socket, :access) ->
        {:cont, socket}

      # Everything typed, asked for once the memberships could be read.
      event == resend and PageHold.missed?(socket) ->
        case judge(socket) do
          {:ok, socket} -> socket |> give_back() |> restore_first()
          :undecided -> {:halt, %{taken: false}, socket}
          {:leave, needs} -> {:halt, leave(socket, needs)}
        end

      resend ->
        {:halt, %{taken: false}, PageHold.miss(socket)}

      true ->
        {:halt, PageHold.miss(socket)}
    end
  end

  # What was typed comes after the page's own stored writes. Another rule that still
  # holds the page keeps both.
  defp restore_first(socket) do
    receive do
      {@key, :restored} = message ->
        socket = arrive(message, socket)

        if PageHold.held?(socket),
          do: {:halt, %{taken: false}, PageHold.miss(socket)},
          else: {:cont, socket}
    after
      0 -> {:cont, socket}
    end
  end

  # The first is the mount's own.
  defp handle_params(_params, uri, socket) do
    if PageHold.held?(socket, :access),
      do: {:halt, PageHold.keep_patch(socket, uri)},
      else: {:cont, put(socket, %{state(socket) | params: later(state(socket).params)})}
  end

  defp later(:none), do: :first
  defp later(_first_or_later), do: :later

  # --- waiting -----------------------------------------------------------------

  # An event, not an assign: a patch would draw the page over the typing.
  defp hold(socket, stored) do
    first? = not PageHold.held?(socket, :access)
    Process.put(@holding, true)

    socket = put(socket, %{state(socket) | stored: state(socket).stored ++ stored})
    socket = if first?, do: arm(socket), else: socket
    socket = PageHold.hold(socket, :access)
    socket = if first?, do: PageHold.keep(socket, {@key, :restored}), else: socket

    stored
    |> Enum.reduce(socket, fn %{from: from, to: to}, socket ->
      LiveView.push_event(socket, "kiln:stored", %{from: from, to: to})
    end)
    |> LiveView.push_event("kiln:undecided", %{send_again: false})
  end

  defp arm(socket) do
    if timer = state(socket).timer, do: Process.cancel_timer(timer)
    # Not every page of a node at once.
    wait = @again_ms + :rand.uniform(1_000)
    put(socket, %{state(socket) | timer: Process.send_after(self(), :kiln_access_check, wait)})
  end

  defp look_again(socket) do
    case judge(socket) do
      :undecided ->
        arm(socket)

      {:leave, needs} ->
        leave(socket, needs)

      # The page is given back by what its browser sends now. `IdleSession` asks for
      # the same itself; `RoleExpiry` waits for this.
      {:ok, judged} ->
        cond do
          not (PageHold.missed?(socket) and RoleExpiry.resend_event(socket) != nil) ->
            give_back(judged)

          PageHold.held?(socket, :idle) ->
            arm(socket)

          true ->
            socket |> arm() |> LiveView.push_event("kiln:undecided", %{send_again: true})
        end
    end
  end

  defp judge(%{assigns: %{current_user: user}} = socket) do
    Scoping.forget(user, KilnCMSWeb.Tenant.current_org_id(socket))
    %{needs: needs, granted: before} = state(socket)

    case granted(socket) do
      nil ->
        :undecided

      ^before ->
        {:ok, socket}

      {tier, _row} = now ->
        if admits?(needs, tier), do: judge_changed(socket, now), else: {:leave, needs}
    end
  end

  # The page's own judgement, or a new mount.
  defp judge_changed(socket, now) do
    # What is ahead under this membership, not the one of the mount. Before the page
    # is asked: the answer may be worked out while a role is still live.
    with {:ok, ahead} <- RoleExpiry.look_ahead(socket),
         {:ok, judged} <- RoleExpiry.decision_or_row(socket) do
      {:ok,
       judged
       |> put(%{state(judged) | granted: now})
       |> PageHold.forget_async()
       |> RoleExpiry.renew(ahead)}
    else
      :rejoin -> exit({:shutdown, :access_changed})
      other -> other
    end
  end

  defp admits?(nil, _tier), do: true
  defp admits?(:editor, tier), do: tier in [:editor, :admin]
  defp admits?(:admin, tier), do: tier == :admin

  # What decides about the person, to tell whether it is still the same; `nil` when
  # it can't be read.
  defp granted(%{assigns: %{current_user: user}} = socket) do
    {tier, _source, row} = Scoping.tier_source(user, KilnCMSWeb.Tenant.current_org_id(socket))
    {tier, row && row |> Map.from_struct() |> Map.drop([:__meta__, :__metadata__, :updated_at])}
  rescue
    Scoping.LookupError -> nil
  end

  defp give_back(socket) do
    if timer = state(socket).timer, do: Process.cancel_timer(timer)
    Process.delete(@holding)
    socket |> put(%{state(socket) | timer: nil}) |> PageHold.release(:access)
  end

  @doc "Tells the person that what they clicked last may not have gone through."
  @spec tell_clicked(LiveView.Socket.t()) :: LiveView.Socket.t()
  def tell_clicked(socket) do
    LiveView.put_flash(
      socket,
      :error,
      gettext(
        "We couldn't check your access for a moment, so your last action may not have gone through. Check whether it did before you try again."
      )
    )
  end

  # `push_navigate`, as `RoleExpiry` leaves: the unsaved-changes prompt can't hold it.
  defp leave(socket, needs),
    do: LiveView.push_navigate(socket, to: AccessDenied.path(needs))

  defp put_clicked(socket, event), do: put(socket, %{state(socket) | clicked: event})

  defp state(%{private: %{@key => state}}), do: state
  defp put(socket, state), do: LiveView.put_private(socket, @key, state)
end
