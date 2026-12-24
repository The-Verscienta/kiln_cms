defmodule KilnCMSWeb.BackupSetupLive do
  @moduledoc """
  The backup setup page (`/editor/backups/setup`, part of #2231): a stepper
  through a schedule, an off-site destination, a test of it, encryption
  (#3824, recommended, never required) and the first backup, from wherever
  this server stands.

  ## Where it stands is worked out, never stored

  Each step's state comes from `KilnCMS.Backups.Setup.steps/1`, over what
  this page reads: `Backups.status/0` (the source the alarm strips use),
  whether host cron backed each component up lately
  (`Backups.cron_backup_seen/1`), the stored destinations (read as the
  admin), whether `BACKUP_RCLONE_REMOTE` is set and this node's backup
  encryption (`Setup.encryption/0`). A reload, a restart or
  another admin sees the same steps. The only choices kept are in the URL,
  each an allowlisted value: `?offsite=later` ("Not now" for an off-site
  copy) and `?step=<key>` (which step's panel is shown). "Skip setup" is a
  link to the Backups tab, which keeps showing its "Set up backups" banner
  (`Setup.banner?/2`) until there is a schedule or a recent backup.

  The reads run in one `start_async/3` task, only while connected and one at
  a time (a reload asked for while one runs marks it dirty, and the read
  that lands starts one more), with a timeout (`load_timeout_ms`, 5 s by
  default): `Backups.status/0` reads `manifest.json` from the backup
  directory, which may be a network mount that hangs, as on
  `KilnCMSWeb.BackupLive` (#2417).

  ## Platform admins only

  A backup covers the whole instance, so, as on `KilnCMSWeb.BackupLive`,
  `mount/3`, `handle_params/3`, every `handle_event/3`, every
  `handle_async/3` and every `handle_info/2` ask
  `KilnCMSWeb.LiveUserAuth.platform_admin?/1` again: a user demoted, or whose
  grant expired, since the mount is sent to the access-denied page, and
  nothing is read, written or shown first. Every write goes through the
  `KilnCMS.Backups` code interfaces as the admin, so the policies decide as
  well.

  ## What each step does here

    * **Schedule**: two presets create schedules through
      `Backups.create_backup_schedule/2` as the admin, so the resource's
      validations decide; a preset is refused when an enabled schedule
      already exists (a second click, or another tab), and "Customize" is
      the Schedule tab. "I use host cron" writes nothing: it explains, and
      the step is done once a cron backup of every component was imported
      in the last eight days.
    * **Destination**: hands off to the Destinations tab's own form
      (`?new=<kind>&return=setup`, see `KilnCMSWeb.BackupDestinationsLive`),
      which brings the admin back once an enabled destination is saved.
      "Not now" keeps backups on this server, with a warning.
    * **Test**: each enabled stored destination's Test
      (`Backups.test_destination/2`) in a `start_async/3` task, one at a
      time per destination, as on the Destinations tab.
    * **Encryption**: explains, and offers two ways to a new key, the
      offline one first. **Check a recipient** parses an `age1pq1…` line the
      admin generated elsewhere (`Crypt.parse_recipient/1`; public, stored
      nowhere). **Generate a key here** makes one in this process
      (`Crypt.generate_identity/0`), hidden on a node without ML-KEM-768.
      Either way, the panel then says what to set on every node, by the
      current mode, and to restart: the page can't set an environment
      variable, and the step turns done once this node reads one. It is
      never the current step and never decides "protected" (`Setup`).
    * **First backup**: Back up now asks `Backups.request/2` as the admin,
      the one request path the Backups tab uses. Progress messages
      (`KilnCMS.Backups.Progress`) and a poll while a backup runs re-read
      the steps.

  ## A generated key is shown once

  The secret lives only in a `KeyReveal` assign, whose `inspect/2` is
  redacted, until the admin ticks "I saved the key" and continues; then the
  assign and the element showing it are dropped, and only the public
  recipient stays for the next step. It is never a form field (the reveal
  has no `name` and sits outside every form, so no event carries it back),
  never in the URL, a flash, a log or a message. Download builds the file in
  the browser from the element's own text (a colocated hook, a `Blob` and
  an object URL revoked a minute later): no route can serve the key again.
  A reload, leaving the page or a lost connection loses an unconfirmed key,
  and the page says so.

  ## While the console shares an origin (threat model, residual 16)

  The shared notice is shown up front, and the presets, adding and testing
  destinations, generating a key (a same-origin script could read it off
  the page) and Back up now are refused with a flash, asking
  `Backups.console_origin_refusal/1` again at each click. A preset the
  policy refuses (`Ash.Error.Forbidden`) while the refusal is on says the
  same. What is already set up keeps running.
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  import KilnCMSWeb.BackupComponents,
    only: [
      component_label: 1,
      console_origin_flash: 0,
      offsite_headline: 1,
      queue_busy_message: 2,
      queued_message: 2,
      unavailable_message: 1,
      until: 1
    ]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Crypt, Progress, Setup}
  alias KilnCMSWeb.BackupDestinationsLive
  alias KilnCMSWeb.ConsoleOriginComponents
  alias Phoenix.LiveView.ColocatedHook

  defmodule KeyReveal do
    @moduledoc """
    A generated backup key, held only until the admin confirms they saved
    it: the identity file's text (the secret), its recipient and key id.
    `inspect/2` never shows any of it, so a crash report or an
    `inspect(socket)` can't carry the key.
    """
    @enforce_keys [:identity_file, :recipient, :key_id]
    defstruct @enforce_keys

    @type t :: %__MODULE__{identity_file: String.t(), recipient: String.t(), key_id: String.t()}

    defimpl Inspect do
      def inspect(_reveal, _opts), do: "#KilnCMSWeb.BackupSetupLive.KeyReveal<redacted>"
    end
  end

  @load_timeout_ms 5_000
  @poll_ms 3_000
  @progress_throttle_ms 500

  @step_params Map.new(Setup.keys(), &{Atom.to_string(&1), &1})
  @presets ~w(daily split)

  @impl true
  def mount(_params, _session, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      if connected?(socket), do: Progress.subscribe()

      {:ok,
       socket
       |> assign(:page_title, gettext("Set up backups"))
       |> assign(:data, nil)
       |> assign(:load_state, :loading)
       |> assign(:load_ref, nil)
       |> assign(:loading?, false)
       |> assign(:dirty?, false)
       |> assign(:poll_timer, nil)
       |> assign(:progress_ref, nil)
       |> assign(:steps, [])
       |> assign(:current, nil)
       |> assign(:protected, :no)
       |> assign(:offsite_later?, false)
       |> assign(:step_param, nil)
       |> assign(:cron_chosen?, false)
       |> assign(:testing, MapSet.new())
       |> assign(:key_reveal, nil)
       |> assign(:new_recipient, nil)
       |> assign(:recipient_error, nil)
       |> assign(:origin_refusal, nil)}
    else
      {:ok, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  # Re-checked here because `handle_params/3` runs on every patch. Only the
  # allowlisted values are kept; anything else is as if absent.
  @impl true
  def handle_params(params, _uri, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:noreply,
       socket
       |> assign(:offsite_later?, params["offsite"] == "later")
       |> assign(:step_param, Map.get(@step_params, params["step"]))
       |> assign(:origin_refusal, Backups.console_origin_refusal(socket.assigns.current_user))
       |> compute()
       |> load()}
    else
      deny(socket)
    end
  end

  @events ~w(preset cron refresh test backup_now generate_key key_saved check_recipient copied)
  @origin_gated ~w(preset test backup_now generate_key)

  # Every event asks again, whatever it is. An event this page doesn't have
  # falls to the catch-all every Kiln LiveView gets
  # (`KilnCMSWeb.MalformedEvent`).
  @impl true
  def handle_event(event, params, socket) when event in @events do
    cond do
      not KilnCMSWeb.LiveUserAuth.platform_admin?(socket) -> deny(socket)
      event in @origin_gated -> if_origin_allowed(event, params, socket)
      true -> event(event, params, socket)
    end
  end

  # Asked again at every click, not read from the mount: a second
  # organization may have been added since. The actions and functions these
  # events call refuse as well.
  defp if_origin_allowed(event, params, socket) do
    case Backups.console_origin_refusal(socket.assigns.current_user) do
      nil ->
        event(event, params, assign(socket, :origin_refusal, nil))

      reason ->
        {:noreply,
         socket
         |> assign(:origin_refusal, reason)
         |> put_flash(:error, console_origin_flash())}
    end
  end

  # A user who stopped being a platform admin mid-session is sent where the
  # mount would have sent them (#2875). Nothing is read or written first.
  defp deny(socket),
    do: {:noreply, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}

  defp event("preset", %{"preset" => preset}, socket) when preset in @presets do
    user = socket.assigns.current_user

    case Backups.list_backup_schedules(actor: user) do
      {:ok, schedules} ->
        if Enum.any?(schedules, & &1.enabled) do
          {:noreply,
           socket
           |> put_flash(
             :error,
             gettext(
               "A backup schedule is already on, so the preset wasn't added. Change it on the Schedule tab."
             )
           )
           |> reload()}
        else
          create_preset(socket, preset)
        end

      {:error, error} ->
        {:noreply, put_flash(socket, :error, schedule_error(error, user))}
    end
  end

  defp event("preset", _params, socket), do: {:noreply, socket}

  defp event("cron", _params, socket), do: {:noreply, assign(socket, :cron_chosen?, true)}

  defp event("refresh", _params, socket), do: {:noreply, reload(socket)}

  # Single-flight per destination: a click while its test runs does nothing.
  defp event("test", %{"id" => id}, socket) when is_binary(id) do
    user = socket.assigns.current_user

    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        if MapSet.member?(socket.assigns.testing, id) do
          {:noreply, socket}
        else
          {:noreply,
           socket
           |> update(:testing, &MapSet.put(&1, id))
           |> start_async({:test, id}, fn -> Backups.test_destination(id, actor: user) end)}
        end

      :error ->
        {:noreply, put_flash(socket, :error, gettext("That destination no longer exists."))}
    end
  end

  defp event("test", _params, socket), do: {:noreply, socket}

  # Only where this node can encrypt: setting a key on one without ML-KEM
  # stops its boot. Never logged; the reveal replaces any earlier one.
  defp event("generate_key", _params, socket) do
    if ml_kem?(socket.assigns.data) do
      case Crypt.generate_identity() do
        {:ok, identity} ->
          recipient = Crypt.to_recipient(identity)

          reveal = %KeyReveal{
            identity_file: Crypt.identity_file(identity),
            recipient: to_string(recipient),
            key_id: Crypt.key_id(recipient)
          }

          {:noreply,
           socket
           |> assign(:key_reveal, reveal)
           |> assign(:new_recipient, nil)}

        {:error, :invalid_key} ->
          {:noreply,
           put_flash(socket, :error, gettext("Couldn't generate a key here. Try again."))}
      end
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("This server can't encrypt backups, so it doesn't generate keys.")
       )}
    end
  end

  # Carries the checkbox and the public key id it was ticked for: a tick for
  # an earlier key must not confirm the one that replaced it, which nobody
  # saved. The secret leaves the assigns here; only its public recipient
  # stays, for the next step.
  defp event(
         "key_saved",
         %{"saved" => "true", "key_id" => key_id},
         %{assigns: %{key_reveal: %KeyReveal{key_id: key_id}}} = socket
       ) do
    %KeyReveal{recipient: recipient} = socket.assigns.key_reveal

    {:noreply,
     socket
     |> assign(:key_reveal, nil)
     |> assign(:new_recipient, %{recipient: recipient, key_id: key_id})}
  end

  defp event("key_saved", _params, %{assigns: %{key_reveal: %KeyReveal{}}} = socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext("Tick the box once the key is saved somewhere other than this server.")
     )}
  end

  defp event("key_saved", _params, socket), do: {:noreply, socket}

  # A public recipient, parsed and shown back; nothing is stored. A secret
  # key pasted here by mistake is called out, never echoed.
  # The param's name holds "secret" so the log filter masks it
  # (`:filter_parameters`): LiveView logs event params at debug level.
  defp event("check_recipient", %{"recipient_or_secret" => text}, socket) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" ->
        {:noreply, assign(socket, :recipient_error, nil)}

      secret_key?(text) ->
        {:noreply, socket |> assign(:recipient_error, :secret) |> assign(:new_recipient, nil)}

      true ->
        case Crypt.parse_recipient(text) do
          {:ok, recipient} ->
            {:noreply,
             socket
             |> assign(:recipient_error, nil)
             |> assign(:new_recipient, %{
               recipient: to_string(recipient),
               key_id: Crypt.key_id(recipient)
             })}

          {:error, reason} ->
            {:noreply, socket |> assign(:recipient_error, reason) |> assign(:new_recipient, nil)}
        end
    end
  end

  defp event("check_recipient", _params, socket), do: {:noreply, socket}

  defp event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, gettext("Copied."))}

  # Through the lock, as the admin: the request path the Backups tab uses.
  defp event("backup_now", _params, socket) do
    socket =
      case Backups.request([trigger: "manual"], socket.assigns.current_user) do
        {:ok, %{status: :started}} ->
          put_flash(
            socket,
            :info,
            gettext("Backup started — this page updates when it finishes.")
          )

        {:ok, %{status: status}} ->
          put_flash(socket, :info, queued_message(status, :backup))

        {:error, {:queue_busy, queued}} ->
          put_flash(socket, :error, queue_busy_message(:backup, queued))

        {:error, reason} ->
          put_flash(socket, :error, unavailable_message(reason))
      end

    {:noreply, reload(socket)}
  end

  defp ml_kem?(%{encryption: %{ml_kem?: true}}), do: true
  defp ml_kem?(_data), do: false

  defp secret_key?(text), do: text |> String.upcase() |> String.contains?("AGE-SECRET-KEY")

  # Created one after another, as the admin, with no transaction: the first
  # refusal stops the rest and is said, along with what was already added.
  defp create_preset(socket, preset) do
    user = socket.assigns.current_user
    opts = [actor: user, context: socket.assigns[:security_context] || %{}]

    result =
      Enum.reduce_while(preset_schedules(preset), {:ok, 0}, fn attrs, {:ok, added} ->
        case Backups.create_backup_schedule(attrs, opts) do
          {:ok, _schedule} -> {:cont, {:ok, added + 1}}
          {:error, error} -> {:halt, {:error, added, error}}
        end
      end)

    case result do
      {:ok, _added} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Schedule added."))
         |> reload()}

      {:error, added, error} ->
        {:noreply, socket |> put_flash(:error, preset_error(added, error, user)) |> reload()}
    end
  end

  @doc false
  # The flash for a preset that stopped part-way. Public for the tests, as
  # `schedule_error/2`: only the split preset has a second schedule, and a
  # refusal of it after the first was added can't be provoked with fixed,
  # valid values. Nothing is rolled back: the database schedule stays, and
  # the flash says so.
  @spec preset_error(non_neg_integer(), term(), term()) :: String.t()
  def preset_error(0, error, user), do: schedule_error(error, user)

  def preset_error(_added, error, user) do
    gettext(
      "The database schedule was added and kept, but the files schedule wasn't (%{reason}). Add the files schedule on the Schedule tab.",
      reason: schedule_error(error, user)
    )
  end

  # "Daily": every component each day at 03:00, kept 14 days. "Split": the
  # database daily (14 days) and the media weekly at 04:00 (28 days), only
  # where there is media. In the deployment's default time zone, from today.
  defp preset_schedules(preset) do
    zone = KilnCMS.Events.default_time_zone()

    base = %{
      time_of_day: ~T[03:00:00],
      time_zone: zone,
      starts_on: today_in(zone),
      enabled: true,
      keep_days: 14
    }

    case {preset, Backups.expected_components()} do
      {"split", [_, _ | _] = expected} ->
        [
          Map.merge(base, %{components: [:db], interval: :daily}),
          Map.merge(base, %{
            components: expected -- [:db],
            interval: :weekly,
            time_of_day: ~T[04:00:00],
            keep_days: 28
          })
        ]

      {_daily_or_no_media, expected} ->
        [Map.merge(base, %{components: expected, interval: :daily})]
    end
  end

  defp today_in(zone) do
    case DateTime.now(zone) do
      {:ok, now} -> DateTime.to_date(now)
      {:error, _} -> Date.utc_today()
    end
  end

  @doc false
  # The flash for a preset the resource refused. Public for the tests: the
  # presets are fixed, valid values, and the refusal that lands between the
  # click's origin check and the write is a race a LiveView test can't time.
  # A policy refusal while the console shares an origin says so (the policy
  # itself only says "forbidden").
  @spec schedule_error(term(), term()) :: String.t()
  def schedule_error(%Ash.Error.Forbidden{}, user) do
    if Backups.console_origin_refusal(user),
      do: console_origin_flash(),
      else: gettext("Only a platform admin can change backup schedules.")
  end

  def schedule_error(%Ash.Error.Invalid{errors: errors}, _user) do
    gettext("Couldn't add the schedule: %{reason}",
      reason: Enum.map_join(errors, "; ", &Exception.message/1)
    )
  end

  def schedule_error(_error, _user), do: gettext("Couldn't change the backup schedule.")

  ## Results

  @impl true
  def handle_async(:load, result, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      socket = socket |> assign(:loading?, false) |> put_loaded(result)

      if socket.assigns.dirty?,
        do: {:noreply, socket |> assign(:dirty?, false) |> load()},
        else: {:noreply, socket}
    else
      deny(socket)
    end
  end

  def handle_async({:test, id}, result, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:noreply,
       socket
       |> update(:testing, &MapSet.delete(&1, id))
       |> put_test_flash(result)
       |> reload()}
    else
      deny(socket)
    end
  end

  # A read that crashed keeps what the page showed; it says so only when it
  # had nothing.
  defp put_loaded(socket, {:ok, data}) do
    socket
    |> assign(:data, data)
    |> assign(:load_state, :ok)
    |> compute()
    |> reveal_moved_step(socket.assigns.current)
    |> poll(data)
  end

  defp put_loaded(socket, {:exit, _reason}),
    do: assign(socket, :load_state, if(socket.assigns.data, do: :ok, else: :failed))

  defp put_test_flash(socket, {:ok, {:ok, %{last_test_ok: true} = row}}),
    do:
      put_flash(
        socket,
        :info,
        gettext("%{name}: the test passed (on %{node}).",
          name: row.name,
          node: row.last_test_node || "—"
        )
      )

  defp put_test_flash(socket, {:ok, {:ok, row}}),
    do:
      put_flash(
        socket,
        :error,
        gettext("%{name}: the test failed (on %{node}): %{error}",
          name: row.name,
          node: row.last_test_node || "—",
          error: row.last_test_error || "—"
        )
      )

  defp put_test_flash(socket, {:ok, {:error, :not_found}}),
    do: put_flash(socket, :error, gettext("That destination no longer exists."))

  defp put_test_flash(socket, {:ok, {:error, :console_shares_origin}}),
    do: put_flash(socket, :error, console_origin_flash())

  defp put_test_flash(socket, {:ok, {:error, _error}}),
    do: put_flash(socket, :error, gettext("Couldn't test that destination."))

  defp put_test_flash(socket, {:exit, _reason}),
    do: put_flash(socket, :error, gettext("The test didn't finish. Try again."))

  # A read that hasn't answered in time: the page says so when it has nothing
  # earlier to show. The read is left to finish; no other starts while it
  # runs. A timer of an earlier read is ignored.
  @impl true
  def handle_info({:load_timeout, ref}, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      case socket.assigns do
        %{load_ref: ^ref, loading?: true, data: nil} ->
          {:noreply, assign(socket, :load_state, :timed_out)}

        _settled ->
          {:noreply, socket}
      end
    else
      deny(socket)
    end
  end

  # While a backup runs, the steps are read again every few seconds.
  def handle_info(:poll, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket),
      do: {:noreply, socket |> assign(:poll_timer, nil) |> load()},
      else: deny(socket)
  end

  # A backup's progress message: a nudge to read again, at most once per
  # #{@progress_throttle_ms} ms, never what the page shows.
  def handle_info({:kiln_backup_progress, 1, %{}}, socket) do
    cond do
      not KilnCMSWeb.LiveUserAuth.platform_admin?(socket) ->
        deny(socket)

      socket.assigns.progress_ref ->
        {:noreply, socket}

      true ->
        ref = make_ref()
        Process.send_after(self(), {:progress_reload, ref}, @progress_throttle_ms)
        {:noreply, assign(socket, :progress_ref, ref)}
    end
  end

  # A version this node doesn't know: the poll still follows the backup.
  def handle_info({:kiln_backup_progress, _version, _payload}, socket), do: {:noreply, socket}

  def handle_info({:progress_reload, ref}, %{assigns: %{progress_ref: ref}} = socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket),
      do: {:noreply, socket |> assign(:progress_ref, nil) |> load()},
      else: socket |> assign(:progress_ref, nil) |> deny()
  end

  def handle_info({:progress_reload, _stale}, socket), do: {:noreply, socket}

  ## Reading

  defp reload(socket), do: load(socket)

  # One read at a time, while connected; a reload asked for meanwhile runs
  # once the read in flight lands.
  defp load(%{assigns: %{loading?: true}} = socket), do: assign(socket, :dirty?, true)

  defp load(socket) do
    if connected?(socket) do
      ref = make_ref()
      Process.send_after(self(), {:load_timeout, ref}, load_timeout_ms())

      socket
      |> assign(:loading?, true)
      |> assign(:load_ref, ref)
      |> start_async(:load, reader(socket.assigns.current_user))
    else
      socket
    end
  end

  # `Setup.read_input/3`, shared with the Overview's backup line (#3847), and
  # the kinds of destination this page links to.
  defp reader(user) do
    status_reader = status_reader()
    encryption_reader = encryption_reader()
    locale = Gettext.get_locale(KilnCMSWeb.Gettext)

    fn ->
      Gettext.put_locale(KilnCMSWeb.Gettext, locale)

      user
      |> Setup.read_input(status_reader, encryption_reader)
      # Asks the plugins (#4043): here, never at render.
      |> Map.put(:adapters, BackupDestinationsLive.offered_adapters())
    end
  end

  defp poll(socket, %{in_flight: in_flight}) when not is_nil(in_flight) do
    if socket.assigns.poll_timer,
      do: socket,
      else: assign(socket, :poll_timer, Process.send_after(self(), :poll, @poll_ms))
  end

  defp poll(socket, _data), do: socket

  defp compute(%{assigns: %{data: nil}} = socket), do: socket

  defp compute(socket) do
    input = setup_input(socket.assigns)
    steps = Setup.steps(input)

    socket
    |> assign(:steps, steps)
    |> assign(:current, Setup.current(steps))
    |> assign(:protected, Setup.protected(steps, input))
  end

  defp setup_input(%{data: data, offsite_later?: later?}) do
    %{
      status: data.status,
      cron: data.cron,
      destinations: data.destinations,
      env_remote?: data.env_remote?,
      offsite_later?: later?,
      offsite_alarm?: offsite_headline(data.status.offsite) != nil,
      encryption: data.encryption
    }
  end

  # When a read moves the current step on (a schedule added, the first
  # backup verified) and the admin hasn't picked a step to look at, focus
  # follows the panel (`kiln:reveal`, assets/js/reveal_section.js).
  defp reveal_moved_step(socket, before) do
    if before && socket.assigns.current != before && is_nil(socket.assigns.step_param),
      do: push_event(socket, "kiln:reveal", %{id: "setup-panel"}),
      else: socket
  end

  # `config :kiln_cms, KilnCMSWeb.BackupSetupLive, load_timeout_ms: ...,
  # status_reader: ..., encryption_reader: ...`: seams for the tests.
  defp load_timeout_ms, do: Keyword.get(live_config(), :load_timeout_ms, @load_timeout_ms)
  defp status_reader, do: Keyword.get(live_config(), :status_reader, &Backups.status/0)

  defp encryption_reader,
    do: Keyword.get(live_config(), :encryption_reader, &Setup.encryption/0)

  defp live_config, do: Application.get_env(:kiln_cms, __MODULE__, [])

  ## Rendering

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, :shown, assigns.step_param || assigns.current || :backup)

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:backups}
    >
      <div id="backup-setup-page" class="mx-auto max-w-3xl space-y-6 p-4 sm:p-6">
        <div class="flex flex-wrap items-start justify-between gap-4">
          <div>
            <h1 class="text-2xl font-semibold">{gettext("Set up backups")}</h1>
            <p class="mt-1 text-sm text-base-content/70">
              {gettext(
                "A schedule, a copy off this server, a test of it, and a first backup. Leave whenever you like: this page works out where you are each time you open it."
              )}
            </p>
          </div>
          <.link navigate={~p"/editor/backups"} id="setup-skip" class="btn btn-default btn-sm">
            {gettext("Skip setup")}
          </.link>
        </div>

        <ConsoleOriginComponents.notice :if={@origin_refusal} id="console-origin-notice">
          {gettext(
            "On this page, the schedule presets, adding and testing destinations, generating a backup key, and Back up now are off. What is already set up keeps running."
          )}
        </ConsoleOriginComponents.notice>

        <section
          :if={is_nil(@data)}
          id="setup-pending"
          class="rounded-lg border border-base-content/10 p-4 text-sm text-base-content/70"
        >
          <p :if={@load_state == :loading}>{gettext("Reading where backups stand…")}</p>
          <p :if={@load_state in [:timed_out, :failed]} class="text-warning-ink">
            {gettext("Couldn't read where backups stand. Reload the page to try again.")}
          </p>
        </section>

        <p id="setup-progress" role="status" aria-live="polite" class="text-sm font-medium">
          {progress_text(@data, @steps, @current, @protected)}
        </p>

        <ol
          :if={@data}
          id="setup-steps"
          class="grid gap-2 sm:grid-cols-5"
          aria-label={gettext("Setup steps")}
        >
          <li
            :for={{step, n} <- Enum.with_index(@steps, 1)}
            id={"setup-step-#{step.key}"}
            data-state={step.state}
          >
            <.link
              patch={setup_path(@offsite_later?, step.key)}
              data-kiln-reveal="setup-panel"
              aria-current={step.key == @current && "step"}
              class={[
                "flex h-full items-start gap-2 rounded-lg border p-3 text-sm transition-colors hover:bg-base-200",
                if(step.key == @shown,
                  do: "border-primary bg-primary/5",
                  else: "border-base-content/10"
                )
              ]}
            >
              <span class={[
                "inline-flex size-6 shrink-0 items-center justify-center rounded-full text-xs font-semibold",
                step_marker_class(step.state)
              ]}>
                <.icon :if={step.state == :done} name="hero-check-mini" class="size-4" />
                <.icon :if={step.state == :skipped} name="hero-minus-mini" class="size-4" />
                <.icon
                  :if={step.state == :recommended}
                  name="hero-lock-open-mini"
                  class="size-4"
                />
                <span :if={step.state not in [:done, :skipped, :recommended]}>{n}</span>
              </span>
              <span class="min-w-0">
                <span class="block font-medium">{step_title(step.key)}</span>
                <span class="block text-xs text-base-content/70" data-role="state">
                  {step_state_label(step.state)}
                </span>
              </span>
            </.link>
          </li>
        </ol>

        <section
          :if={@data}
          id="setup-panel"
          data-step={@shown}
          class="card card-pad space-y-4"
          aria-labelledby="setup-panel-title"
        >
          <h2 id="setup-panel-title" class="text-lg font-semibold">{step_title(@shown)}</h2>

          <.schedule_panel
            :if={@shown == :schedule}
            step={step_of(@steps, :schedule)}
            status={@data.status}
            refused?={@origin_refusal != nil}
            cron_chosen?={@cron_chosen?}
          />
          <.destination_panel
            :if={@shown == :destination}
            step={step_of(@steps, :destination)}
            data={@data}
            refused?={@origin_refusal != nil}
          />
          <.test_panel
            :if={@shown == :test}
            step={step_of(@steps, :test)}
            data={@data}
            testing={@testing}
            refused?={@origin_refusal != nil}
          />
          <.encryption_panel
            :if={@shown == :encryption}
            step={step_of(@steps, :encryption)}
            encryption={@data.encryption}
            refused?={@origin_refusal != nil}
            key_reveal={@key_reveal}
            new_recipient={@new_recipient}
            recipient_error={@recipient_error}
          />
          <.backup_panel
            :if={@shown == :backup}
            step={step_of(@steps, :backup)}
            data={@data}
            refused?={@origin_refusal != nil}
          />
        </section>

        <.done_panel
          :if={@data}
          protected={@protected}
          steps={@steps}
          offsite_later?={@offsite_later?}
        />
      </div>
    </Layouts.console>
    """
  end

  attr :step, :map, required: true
  attr :status, :map, required: true
  attr :refused?, :boolean, required: true
  attr :cron_chosen?, :boolean, required: true

  defp schedule_panel(assigns) do
    assigns =
      assigns
      |> assign(:media?, :media in assigns.status.expected)
      |> assign(:zone, KilnCMS.Events.default_time_zone())
      |> assign(:offer_presets?, offer_presets?(assigns.step, assigns.status))

    ~H"""
    <div id="setup-schedule" class="space-y-4 text-sm">
      <p :if={@step.reason == :scheduled} data-role="done">
        {gettext("Backups are scheduled. Next: %{when}.", when: next_label(@status.next_at))}
        <.link navigate={~p"/editor/backups/schedules"} class="link ml-1">
          {gettext("Open the schedule")}
        </.link>
      </p>
      <p :if={@step.reason == :cron} data-role="done">
        {gettext("Host cron backed up every part of this server in the last 8 days.")}
      </p>

      <p :if={@step.state not in [:done, :skipped]} data-role="reason" class="text-base-content/70">
        {schedule_reason(@step.reason, @status)}
      </p>

      <div :if={@offer_presets?} class="grid gap-3 sm:grid-cols-2">
        <button
          type="button"
          id="setup-preset-daily"
          phx-click="preset"
          phx-value-preset="daily"
          phx-disable-with={gettext("Adding…")}
          disabled={@refused?}
          class="flex flex-col items-start gap-1 rounded-lg border border-base-content/10 p-3 text-left transition-colors hover:border-primary hover:bg-primary/5 disabled:cursor-not-allowed disabled:bg-base-200"
        >
          <span class="font-medium">
            {if @media?,
              do: gettext("Daily, database and files"),
              else: gettext("Daily")}
          </span>
          <span class="text-xs text-base-content/70">
            {gettext("Every day at 03:00 (%{zone}), each backup kept 14 days.", zone: @zone)}
          </span>
        </button>
        <button
          :if={@media?}
          type="button"
          id="setup-preset-split"
          phx-click="preset"
          phx-value-preset="split"
          phx-disable-with={gettext("Adding…")}
          disabled={@refused?}
          class="flex flex-col items-start gap-1 rounded-lg border border-base-content/10 p-3 text-left transition-colors hover:border-primary hover:bg-primary/5 disabled:cursor-not-allowed disabled:bg-base-200"
        >
          <span class="font-medium">{gettext("Database daily, files weekly")}</span>
          <span class="text-xs text-base-content/70">
            {gettext(
              "The database every day at 03:00, kept 14 days; files every week at 04:00, kept 28 days (%{zone}).",
              zone: @zone
            )}
          </span>
        </button>
      </div>

      <div :if={@step.state not in [:done, :skipped]} class="flex flex-wrap items-center gap-3">
        <button
          :if={not @cron_chosen?}
          type="button"
          id="setup-cron"
          phx-click="cron"
          class="btn btn-default btn-sm"
        >
          {gettext("I use host cron")}
        </button>
        <.link
          navigate={~p"/editor/backups/schedules"}
          id="setup-customize"
          class="btn btn-ghost btn-sm"
        >
          {gettext("Customize on the Schedule tab")}
        </.link>
      </div>

      <div
        :if={@cron_chosen? and @step.state not in [:done, :skipped]}
        id="setup-cron-guidance"
        class="space-y-2 rounded-lg border border-base-content/10 bg-base-200/40 p-3"
      >
        <p>
          {gettext(
            "Run scripts/backup.sh from the host's crontab. This step is done once a cron backup of every part of this server has been imported here in the last 8 days."
          )}
          <a
            href={docs_url("backups.md")}
            target="_blank"
            rel="noopener"
            class="link ml-1 inline-flex items-center gap-1"
          >
            {gettext("How scheduled backups are set up")}
            <.icon name="hero-arrow-top-right-on-square" class="size-3" />
            <span class="sr-only">{gettext("(opens in a new tab)")}</span>
          </a>
        </p>
        <button type="button" id="setup-cron-check" phx-click="refresh" class="btn btn-default btn-sm">
          {gettext("Check again")}
        </button>
      </div>
    </div>
    """
  end

  # Only while nothing is scheduled: a preset beside an enabled schedule
  # would add a second one (the event refuses that too).
  defp offer_presets?(%{state: state}, _status) when state in [:done, :skipped], do: false

  defp offer_presets?(_step, %{configured?: true, schedules: schedules}),
    do: not (is_list(schedules) and Enum.any?(schedules, & &1.schedule.enabled))

  defp offer_presets?(_step, _status), do: false

  defp schedule_reason(:scheduler_off, _status),
    do:
      gettext(
        "A schedule is on, but the in-app scheduler is off on this server (KILN_BACKUP_SCHEDULER_CRON), so it doesn't run. Turn the scheduler on, or back up with host cron."
      )

  defp schedule_reason(:unavailable, status),
    do: gettext("A schedule is on, but it can't run here: %{reason}", reason: reason_text(status))

  defp schedule_reason({:partial, components}, _status),
    do:
      gettext("Not every part of this server is scheduled yet: %{parts}.",
        parts: Enum.map_join(components, ", ", &component_label/1)
      )

  defp schedule_reason(:cron_unknown, _status),
    do: gettext("Couldn't check whether host cron backs this server up. Check again in a moment.")

  defp schedule_reason(:schedules_unreadable, _status),
    do: gettext("Couldn't read the backup schedules. Check again in a moment.")

  defp schedule_reason(:none, %{configured?: false} = status), do: reason_text(status)

  defp schedule_reason(_none, _status),
    do: gettext("Nothing backs this server up on a schedule yet. Pick one:")

  defp reason_text(status), do: unavailable_message(status.reason)

  defp next_label(%DateTime{} = at), do: until(at)
  defp next_label(_none), do: "—"

  attr :step, :map, required: true
  attr :data, :map, required: true
  attr :refused?, :boolean, required: true

  defp destination_panel(assigns) do
    assigns =
      assigns
      |> assign(:adapters, assigns.data.adapters)
      |> assign(:enabled, enabled_rows(assigns.data.destinations))

    ~H"""
    <div id="setup-destination" class="space-y-4 text-sm">
      <p :if={@step.reason == :env} data-role="done">
        {gettext("BACKUP_RCLONE_REMOTE is set: every backup is copied there.")}
      </p>
      <div :if={@step.reason == :stored} data-role="done" class="space-y-1">
        <p>{gettext("Backups are copied to:")}</p>
        <ul class="list-disc pl-5">
          <li :for={row <- @enabled}>{row.name}</li>
        </ul>
      </div>

      <div
        :if={@step.state == :skipped}
        id="setup-local-only"
        class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-warning-ink"
      >
        <p>
          {gettext(
            "Backups stay on this server only. A failed disk or a lost server takes them with it."
          )}
        </p>
        <.link patch={setup_path(false, :destination)} id="setup-offsite-after-all" class="link">
          {gettext("Add an off-site destination after all")}
        </.link>
      </div>

      <p :if={@step.state in [:current, :todo]} data-role="reason" class="text-base-content/70">
        {destination_reason(@step.reason)}
        <.link
          :if={@step.reason in [:trust_pending, :disabled]}
          navigate={~p"/editor/backups/destinations?#{%{return: "setup"}}"}
          id="setup-open-destinations"
          class="link ml-1"
        >
          {gettext("Open Destinations")}
        </.link>
      </p>

      <div :if={@step.state in [:current, :todo]} class="space-y-3">
        <p :if={@refused?} class="text-base-content/70">
          {gettext("Adding a destination is off while the console shares its address.")}
        </p>
        <div :if={not @refused?} class="flex flex-wrap gap-2">
          <.link
            :for={adapter <- @adapters}
            navigate={~p"/editor/backups/destinations?#{%{new: adapter.kind, return: "setup"}}"}
            id={"setup-add-#{adapter.kind}"}
            class="btn btn-default btn-sm"
          >
            <.icon name="hero-plus-mini" class="size-4" />{adapter.label}
          </.link>
        </div>
        <.link
          patch={setup_path(true, :destination)}
          id="setup-offsite-later"
          class="btn btn-ghost btn-sm"
        >
          {gettext("Not now (keep backups on this server only)")}
        </.link>
      </div>
    </div>
    """
  end

  defp destination_reason(:trust_pending),
    do:
      gettext(
        "An SFTP destination is waiting for its host key: check and trust it on the Destinations tab, then enable it."
      )

  defp destination_reason(:disabled),
    do: gettext("Every destination is disabled. Enable one on the Destinations tab.")

  defp destination_reason(:unreadable),
    do: gettext("Couldn't read the backup destinations. Check again in a moment.")

  defp destination_reason(_none),
    do:
      gettext(
        "Backups are kept on this server only so far. Add somewhere they are copied after each backup:"
      )

  attr :step, :map, required: true
  attr :data, :map, required: true
  attr :testing, :any, required: true
  attr :refused?, :boolean, required: true

  defp test_panel(assigns) do
    assigns = assign(assigns, :enabled, enabled_rows(assigns.data.destinations))

    ~H"""
    <div id="setup-test" class="space-y-4 text-sm">
      <p :if={@step.reason == :env} data-role="done">
        {gettext(
          "BACKUP_RCLONE_REMOTE needs no test here: every backup is copied to it. You can test it on the Destinations tab."
        )}
      </p>
      <p :if={@step.state == :skipped} class="text-base-content/70">
        {gettext("Skipped: backups stay on this server only.")}
      </p>
      <p :if={@step.reason == :no_destination} class="text-base-content/70">
        {gettext("Add a destination first.")}
      </p>
      <p :if={@step.reason == :passed} data-role="done">
        {gettext("A destination passed its test.")}
      </p>

      <ul
        :if={@step.reason in [:passed, :failed, :untested]}
        class="card divide-y divide-base-content/10"
      >
        <li
          :for={row <- @enabled}
          id={"setup-dest-#{row.id}"}
          class="flex flex-wrap items-center justify-between gap-3 px-3 py-2"
        >
          <div class="min-w-0">
            <p class="font-medium">{row.name}</p>
            <p class="text-xs text-base-content/70" data-role="last-test">{last_test(row)}</p>
          </div>
          <button
            type="button"
            id={"setup-test-#{row.id}"}
            phx-click="test"
            phx-value-id={row.id}
            disabled={@refused? or MapSet.member?(@testing, row.id)}
            class="btn btn-default btn-sm"
          >
            {if MapSet.member?(@testing, row.id), do: gettext("Testing…"), else: gettext("Test")}
          </button>
        </li>
      </ul>
    </div>
    """
  end

  defp last_test(%{last_test_ok: true, last_tested_at: at}),
    do: gettext("Passed %{when}", when: format_at(at))

  defp last_test(%{last_test_ok: false, last_test_error: error}),
    do: gettext("Failed: %{error}", error: error || "—")

  defp last_test(_row), do: gettext("Not tested yet")

  attr :step, :map, required: true
  attr :data, :map, required: true
  attr :refused?, :boolean, required: true

  defp backup_panel(assigns) do
    status = assigns.data.status

    assigns =
      assigns
      |> assign(:status, status)
      |> assign(:running?, not is_nil(assigns.data.in_flight))
      |> assign(:goods, for(c <- status.expected, do: {c, status.components[c].last_good}))

    ~H"""
    <div id="setup-backup" class="space-y-4 text-sm">
      <div :if={@step.state == :done} data-role="done" class="space-y-1">
        <p>{gettext("Every part of this server has a verified backup:")}</p>
        <ul class="list-disc pl-5">
          <li :for={{component, good} <- @goods}>
            {gettext("%{part}: %{when}", part: component_label(component), when: format_at(good.at))}
          </li>
        </ul>
      </div>

      <p :if={@step.reason == :failed} data-role="reason" class="text-error-ink">
        {gettext("The last backup failed.")}
        <.link navigate={~p"/editor/backups"} class="link ml-1">{gettext("See why on Backups")}</.link>
      </p>
      <p
        :if={match?({:unavailable, _}, @step.reason)}
        data-role="reason"
        class="text-base-content/70"
      >
        {unavailable_message(elem(@step.reason, 1))}
      </p>

      <p :if={@running?} id="setup-backup-running" class="flex items-center gap-2">
        <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
        {gettext("A backup is running. This page updates when it finishes.")}
      </p>

      <div :if={@step.state != :done} class="flex flex-wrap items-center gap-3">
        <button
          type="button"
          id="setup-backup-now"
          phx-click="backup_now"
          phx-disable-with={gettext("Requesting…")}
          disabled={@refused? or @running? or not @status.available?}
          class="btn btn-primary"
        >
          {gettext("Back up now")}
        </button>
        <span class="text-xs text-base-content/70">
          {gettext("The first backup can take a while on a large site; you can leave this page.")}
        </span>
      </div>
    </div>
    """
  end

  attr :step, :map, required: true
  attr :encryption, :map, required: true
  attr :refused?, :boolean, required: true
  attr :key_reveal, :any, required: true
  attr :new_recipient, :any, required: true
  attr :recipient_error, :any, required: true

  defp encryption_panel(assigns) do
    assigns =
      assigns
      |> assign(:done?, assigns.step.state == :done)
      |> assign(:ml_kem?, assigns.step.reason != :no_ml_kem)
      |> assign(:mode, assigns.encryption.mode)

    ~H"""
    <div id="setup-encryption" class="space-y-5 text-sm">
      <div :if={@done?} id="setup-encryption-on" data-role="done" class="space-y-1">
        <p>
          {encryption_mode_text(@mode)}
          <span
            :for={key_id <- @encryption.key_ids}
            data-role="key-id"
            title={gettext("Key id (a public fingerprint, not the key)")}
            class="ml-1 font-mono text-xs text-base-content/70"
          >
            {Crypt.short_key_id(key_id)}
          </span>
        </p>
        <p class="text-base-content/70">
          {gettext(
            "Every node needs the same setting: a node without it still writes plaintext backups."
          )}
          <a
            href={docs_url("backups.md#change-a-backup-encryption-key")}
            target="_blank"
            rel="noopener"
            class="link ml-1 inline-flex items-center gap-1"
          >
            {gettext("Rotating backup keys")}
            <.icon name="hero-arrow-top-right-on-square" class="size-3" />
            <span class="sr-only">{gettext("(opens in a new tab)")}</span>
          </a>
        </p>
        <.cron_encryption_note />
      </div>

      <div :if={not @done?} data-role="reason" class="space-y-2 text-base-content/70">
        <p>
          {gettext(
            "Recommended: each backup is then written as an age file, encrypted to a post-quantum public key (a recipient). Whoever holds the matching secret key can read every backup. Lose that key and nobody can restore the encrypted backups, Kiln included."
          )}
        </p>
        <p>
          {gettext(
            "With only the recipient on this server, a compromised server can't read its old backups. Restoring, and checking what a backup holds, then need the key on the machine that restores (restore.sh, bin/backup verify --identity-file)."
          )}
        </p>
      </div>

      <div
        :if={not @ml_kem?}
        id="setup-encryption-no-ml-kem"
        class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-warning-ink"
      >
        {gettext(
          "This server's OpenSSL has no ML-KEM-768, so it can't encrypt backups: setting a backup key or recipient here stops it booting. It needs OpenSSL 3.5 or later."
        )}
        <a
          href={docs_url("system-requirements.md")}
          target="_blank"
          rel="noopener"
          class="link ml-1 inline-flex items-center gap-1"
        >
          {gettext("System requirements")}
          <.icon name="hero-arrow-top-right-on-square" class="size-3" />
          <span class="sr-only">{gettext("(opens in a new tab)")}</span>
        </a>
      </div>

      <section id="setup-encryption-offline" class="space-y-2">
        <h3 class="font-medium">
          {if @done?,
            do: gettext("Rotate: generate a new key offline (recommended)"),
            else: gettext("Generate the key offline (recommended)")}
        </h3>
        <p class="text-base-content/70">
          {gettext(
            "On a machine that never touches this server, with age 1.3 or later, run the command below. Keep backup.key there, and paste only the age1pq1… public key it prints. The secret never reaches this server."
          )}
        </p>
        <pre
          tabindex="0"
          role="group"
          aria-label={gettext("The command that makes the key")}
          class="overflow-x-auto rounded-lg bg-base-200 px-3 py-2 font-mono text-xs"
        ><code>age-keygen -pq -o backup.key</code></pre>
        <form
          id="setup-recipient-check"
          phx-change="check_recipient"
          phx-submit="check_recipient"
          phx-auto-recover="ignore"
          class="space-y-2"
        >
          <.input
            type="textarea"
            name="recipient_or_secret"
            id="setup-recipient-input"
            value=""
            rows="3"
            label={gettext("Check a recipient")}
            placeholder="age1pq1…"
            autocomplete="off"
            spellcheck="false"
            phx-debounce="300"
            class="w-full rounded-lg border border-base-content/20 bg-base-100 px-3 py-2 font-mono text-xs"
          />
        </form>
        <p
          :if={@recipient_error}
          id="setup-recipient-error"
          role="alert"
          class="text-error-ink"
        >
          {recipient_error_text(@recipient_error)}
        </p>
      </section>

      <section :if={@ml_kem?} id="setup-encryption-generate" class="space-y-2">
        <h3 class="font-medium">{gettext("Or generate one here")}</h3>
        <p class="text-base-content/70">
          {gettext(
            "Convenient, but the key passes through this server's memory and your browser once: a server already compromised at that moment could keep a copy."
          )}
        </p>
        <button
          type="button"
          id="setup-generate-key"
          phx-click="generate_key"
          phx-disable-with={gettext("Generating…")}
          disabled={@refused?}
          class="btn btn-default btn-sm"
        >
          <.icon name="hero-key-mini" class="size-4" />
          {if @done?,
            do: gettext("Generate a new key (rotation)"),
            else: gettext("Generate a key here")}
        </button>
      </section>

      <.key_reveal :if={@key_reveal} reveal={@key_reveal} />

      <.encryption_next
        :if={@new_recipient}
        next={@new_recipient}
        mode={@mode}
        ml_kem?={@ml_kem?}
      />
    </div>
    """
  end

  attr :reveal, KeyReveal, required: true

  # No `name` and outside every form: no event carries the key back.
  defp key_reveal(assigns) do
    assigns = assign(assigns, :short, Crypt.short_key_id(assigns.reveal.key_id))

    ~H"""
    <section
      id="setup-key-reveal"
      phx-hook=".DownloadKey"
      data-filename={"kiln-backup-#{@short}.key"}
      class="space-y-3 rounded-lg border border-warning/30 bg-warning/10 p-3"
    >
      <p class="font-medium text-warning-ink">
        {gettext("Kiln doesn't keep this key. It won't be shown again.")}
      </p>
      <p class="text-base-content/70">
        {gettext("Key id:")}
        <code data-role="key-id" class="font-mono text-xs">{@short}</code>
      </p>
      <textarea
        id="setup-key-text"
        data-role="identity"
        readonly
        rows="4"
        autocomplete="off"
        spellcheck="false"
        aria-label={gettext("The new backup key")}
        class="w-full resize-none rounded-lg border border-base-content/20 bg-base-100 px-3 py-2 font-mono text-xs"
      >{@reveal.identity_file}</textarea>
      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          id="setup-key-download"
          data-action="download"
          class="btn btn-primary btn-sm"
        >
          <.icon name="hero-arrow-down-tray-mini" class="size-4" />
          {gettext("Download the key file")}
        </button>
        <button type="button" id="setup-key-copy" data-action="copy" class="btn btn-ghost btn-sm">
          <.icon name="hero-clipboard-document-mini" class="size-4" />
          {gettext("Copy")}
        </button>
      </div>
      <p class="text-xs text-base-content/70">
        {gettext(
          "A download may land in a synced Downloads folder, and a copy may stay in clipboard history or sync to your other devices: move the key somewhere safe and clear what's left."
        )}
      </p>
      <p class="text-xs text-warning-ink">
        {gettext(
          "Reloading, leaving this page, or a lost connection (sleep, a deploy) loses this key before you continue."
        )}
      </p>
      <%!-- Ids carry the key id, so a second Generate gets a fresh, unticked box. --%>
      <form
        id={"setup-key-confirm-#{@short}"}
        phx-submit="key_saved"
        phx-auto-recover="ignore"
        class="flex flex-wrap items-center gap-3"
      >
        <input type="hidden" name="key_id" value={@reveal.key_id} />
        <.input
          type="checkbox"
          name="saved"
          id={"setup-key-saved-#{@short}"}
          value={false}
          label={gettext("I saved the key somewhere other than this server")}
        />
        <button type="submit" id="setup-key-continue" class="btn btn-default btn-sm">
          {gettext("Continue")}
        </button>
      </form>
    </section>
    <script :type={ColocatedHook} name=".DownloadKey">
      // Builds the key file in the browser from the reveal's own text: no
      // route serves it. The object URL is revoked after a minute, not at
      // once: a browser may read the blob after the click, and the key is
      // shown only once.
      export default {
        mounted() {
          this.el.addEventListener("click", (e) => {
            const button = e.target.closest("[data-action]")
            const field = this.el.querySelector("[data-role=identity]")
            if (!button || !field) return
            const text = field.value

            if (button.dataset.action === "download") {
              const url = URL.createObjectURL(new Blob([text], {type: "application/octet-stream"}))
              const link = document.createElement("a")
              link.href = url
              link.download = this.el.dataset.filename || "kiln-backup.key"
              document.body.appendChild(link)
              link.click()
              link.remove()
              setTimeout(() => URL.revokeObjectURL(url), 60_000)
            } else if (button.dataset.action === "copy") {
              const selectIt = () => {
                field.focus()
                field.select()
                this.pushEvent("copy_failed", {selected: true})
              }
              if (navigator.clipboard && navigator.clipboard.writeText) {
                navigator.clipboard.writeText(text).then(() => this.pushEvent("copied", {}), selectIt)
              } else {
                selectIt()
              }
            }
          })
        },
      }
    </script>
    """
  end

  # `scripts/backup.sh` reads the variables from cron's environment, not the
  # app's, so the app's setting alone leaves those backups in plaintext.
  defp cron_encryption_note(assigns) do
    ~H"""
    <p data-role="cron-note" class="text-base-content/70">
      {gettext(
        "Backups from host cron (scripts/backup.sh) are separate: set the same variable in cron's own environment, and install age 1.3 or later with age-keygen on that host. Without the variable they stay in plaintext."
      )}
    </p>
    """
  end

  attr :next, :map, required: true
  attr :mode, :atom, required: true
  attr :ml_kem?, :boolean, required: true

  # A valid recipient on a node that can't encrypt: following the steps below
  # would stop its boot, so they aren't shown.
  defp encryption_next(%{ml_kem?: false} = assigns) do
    assigns = assign(assigns, :short, Crypt.short_key_id(assigns.next.key_id))

    ~H"""
    <section
      id="setup-encryption-next"
      data-mode="unsupported"
      class="space-y-2 rounded-lg border border-base-content/10 bg-base-200/40 p-3"
    >
      <p>
        {gettext("That recipient is valid. Key id:")}
        <code data-role="key-id" class="font-mono text-xs">{@short}</code>
      </p>
      <p data-role="instructions">
        {gettext(
          "Don't set it yet: this server can't encrypt, and wouldn't start. Give it OpenSSL 3.5 or later first."
        )}
      </p>
    </section>
    """
  end

  # What to set, by this node's current mode. The recipient is public.
  defp encryption_next(assigns) do
    assigns =
      assigns
      |> assign(:short, Crypt.short_key_id(assigns.next.key_id))
      |> assign(:inline, "BACKUP_ENCRYPTION_RECIPIENT=" <> assigns.next.recipient)

    ~H"""
    <section
      id="setup-encryption-next"
      data-mode={@mode}
      class="space-y-3 rounded-lg border border-base-content/10 bg-base-200/40 p-3"
    >
      <h3 class="font-medium">
        {gettext("Next: set it on every node")}
        <span class="ml-1 font-normal text-base-content/70">
          {gettext("Key id:")}
          <code data-role="key-id" class="font-mono text-xs">{@short}</code>
        </span>
      </h3>

      <p :if={@mode == :off} data-role="instructions">
        {gettext(
          "Save the recipient below in a file on every node and point BACKUP_ENCRYPTION_RECIPIENT_FILE at it (the value is about 1,950 characters), or set BACKUP_ENCRYPTION_RECIPIENT to it. Then restart each node: this step turns Done once this server reads it."
        )}
      </p>
      <p :if={@mode == :recipient} data-role="instructions">
        {gettext(
          "Replace the current recipient with this one, on every node, then restart each. In a routine rotation the old one may stay listed beside it for a while; after a compromise, remove it now."
        )}
      </p>
      <p :if={@mode == :key} data-role="instructions">
        {gettext(
          "On every node, save the new key as a new file beside the old one, readable only by the user Kiln runs as, and point BACKUP_ENCRYPTION_KEY_FILE at it. Don't overwrite the old file: older backups need it. Or switch to recipient mode: unset BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE and set the recipient below, beside any offline one already listed. Then restart each node. Until you do, the old key still gets every new backup."
        )}
      </p>

      <div class="space-y-1">
        <p class="text-xs font-medium">{gettext("Recommended: a file holding the recipient")}</p>
        <pre
          id="setup-env-file"
          tabindex="0"
          role="group"
          aria-label={gettext("The variable for a recipient file")}
          class="overflow-x-auto rounded-lg bg-base-200 px-3 py-2 font-mono text-xs"
        ><code>BACKUP_ENCRYPTION_RECIPIENT_FILE=/etc/kiln/backup.recipient</code></pre>
        <textarea
          id="setup-new-recipient"
          data-role="recipient"
          readonly
          rows="3"
          spellcheck="false"
          aria-label={gettext("The recipient (public key)")}
          class="w-full resize-none rounded-lg border border-base-content/20 bg-base-100 px-3 py-2 font-mono text-xs"
        >{@next.recipient}</textarea>
        <button
          type="button"
          id="setup-copy-recipient"
          phx-hook="Clipboard"
          data-clipboard-text={@next.recipient}
          data-clipboard-select="#setup-new-recipient"
          class="btn btn-default btn-sm"
        >
          <.icon name="hero-clipboard-document-mini" class="size-4" />
          {gettext("Copy the recipient")}
        </button>
      </div>

      <div class="space-y-1">
        <p class="text-xs font-medium">{gettext("Or inline")}</p>
        <pre
          id="setup-env-inline"
          class="overflow-x-auto whitespace-pre-wrap break-all rounded-lg bg-base-200 px-3 py-2 font-mono text-xs"
        ><code>{@inline}</code></pre>
      </div>

      <p data-role="one-of-pair" class="font-medium">
        {gettext(
          "Set a variable or its _FILE twin, never both: with both set, the server doesn't start."
        )}
      </p>
      <.cron_encryption_note />

      <p :if={@mode == :off} class="text-base-content/70">
        {gettext(
          "To let this server check backups on its own, set BACKUP_ENCRYPTION_KEY_FILE to a key file (mode 0600, owned by the user Kiln runs as). A compromised server can then read every backup encrypted to that key. Set the recipient of a second key, kept offline, beside it: you can then still restore if the server is lost."
        )}
      </p>
      <p :if={@mode != :off} class="text-base-content/70">
        {gettext(
          "Older backups still need the old key until they age out: check them with bin/backup verify --identity-file /path/to/old.key, and don't delete the old key before then."
        )}
      </p>
      <p class="text-base-content/70">
        {gettext("Every node needs Kiln 1.18 or later first: an older one writes plaintext backups.")}
        <a
          href={docs_url("backups.md#encrypting-backups")}
          target="_blank"
          rel="noopener"
          class="link ml-1 inline-flex items-center gap-1"
        >
          {gettext("Encrypting backups")}
          <.icon name="hero-arrow-top-right-on-square" class="size-3" />
          <span class="sr-only">{gettext("(opens in a new tab)")}</span>
        </a>
      </p>
    </section>
    """
  end

  defp encryption_mode_text(:key),
    do:
      gettext(
        "New backups this app makes are encrypted, and this server holds the key (key mode). Key ids:"
      )

  defp encryption_mode_text(_recipient),
    do:
      gettext(
        "New backups this app makes are encrypted to a recipient, without the key on this server (recipient mode). Key ids:"
      )

  defp recipient_error_text(:secret),
    do:
      gettext(
        "That is a secret key, not a recipient. Paste only the age1pq1… public key. The secret has now passed through this page: generate a new key rather than use that one."
      )

  defp recipient_error_text(:not_one_key),
    do: gettext("Paste one recipient at a time.")

  defp recipient_error_text(:wrong_type),
    do: gettext("That isn't a post-quantum recipient: it should start with age1pq1.")

  defp recipient_error_text(:wrong_length),
    do: gettext("That recipient has the wrong length: it may be cut short.")

  defp recipient_error_text(:invalid_key),
    do: gettext("That recipient isn't a usable key.")

  defp recipient_error_text(_not_bech32_or_empty),
    do: gettext("That isn't a recipient: check it was copied whole, from age1pq1 to the end.")

  attr :protected, :atom, required: true
  attr :steps, :list, required: true

  attr :offsite_later?, :boolean, required: true

  defp done_panel(assigns) do
    assigns =
      assigns
      |> assign(
        :all_done?,
        Enum.all?(assigns.steps, &(&1.state in [:done, :skipped, :recommended]))
      )
      |> assign(:encrypt?, encryption_recommended?(assigns.steps))

    ~H"""
    <section
      :if={@protected == :yes}
      id="setup-done"
      data-protected="yes"
      class="rounded-lg border border-success/30 bg-success/10 p-4 text-sm text-success-ink"
    >
      <p class="font-medium">
        {gettext(
          "Backups are set up: on a schedule, with an off-site destination and a verified backup."
        )}
      </p>
      <p :if={@encrypt?} data-role="encryption-recommended">
        {gettext("They aren't encrypted: encrypting them is recommended.")}
        <.link patch={setup_path(@offsite_later?, :encryption)} class="link ml-1">
          {gettext("Encryption")}
        </.link>
      </p>
      <.link navigate={~p"/editor/backups"} class="link">{gettext("Open Backups")}</.link>
    </section>
    <section
      :if={@protected == :local_only}
      id="setup-done"
      data-protected="local_only"
      class="rounded-lg border border-warning/30 bg-warning/10 p-4 text-sm text-warning-ink"
    >
      <p class="font-medium">
        {gettext(
          "Backups are set up on this server only: scheduled and verified, but not copied off-site."
        )}
      </p>
      <p :if={@encrypt?} data-role="encryption-recommended">
        {gettext("They aren't encrypted: encrypting them is recommended.")}
        <.link patch={setup_path(@offsite_later?, :encryption)} class="link ml-1">
          {gettext("Encryption")}
        </.link>
      </p>
      <.link navigate={~p"/editor/backups"} class="link">{gettext("Open Backups")}</.link>
    </section>
    <section
      :if={@protected == :no and @all_done?}
      id="setup-alarm"
      class="rounded-lg border border-error/30 bg-error/10 p-4 text-sm text-error-ink"
    >
      <p class="font-medium">
        {gettext("Every step is done, but the Backups tab reports a problem.")}
      </p>
      <.link navigate={~p"/editor/backups"} class="link">{gettext("See what's wrong")}</.link>
    </section>
    """
  end

  defp step_of(steps, key), do: Enum.find(steps, &(&1.key == key))

  defp encryption_recommended?(steps),
    do: match?(%{state: :recommended}, step_of(steps, :encryption))

  defp enabled_rows(rows) when is_list(rows), do: Enum.filter(rows, & &1.enabled)
  defp enabled_rows(_unreadable), do: []

  defp setup_path(later?, step) do
    query = if later?, do: %{offsite: "later", step: step}, else: %{step: step}
    ~p"/editor/backups/setup?#{query}"
  end

  defp step_title(:schedule), do: gettext("Schedule")
  defp step_title(:destination), do: gettext("Off-site copy")
  defp step_title(:test), do: gettext("Test")
  defp step_title(:encryption), do: gettext("Encryption")
  defp step_title(:backup), do: gettext("First backup")

  defp step_state_label(:done), do: gettext("Done")
  defp step_state_label(:current), do: gettext("Next")
  defp step_state_label(:todo), do: gettext("To do")
  defp step_state_label(:skipped), do: gettext("Skipped")
  defp step_state_label(:recommended), do: gettext("Recommended")

  defp step_marker_class(:done), do: "bg-success text-success-content"
  defp step_marker_class(:current), do: "bg-primary text-primary-content"
  defp step_marker_class(_todo_or_skipped), do: "bg-base-200 text-base-content"

  defp progress_text(nil, _steps, _current, _protected), do: nil

  defp progress_text(_data, steps, _current, :yes) do
    if encryption_recommended?(steps),
      do: gettext("Backups are set up. Encrypting them is recommended."),
      else: gettext("Backups are set up.")
  end

  defp progress_text(_data, steps, _current, :local_only) do
    if encryption_recommended?(steps),
      do: gettext("Backups are set up on this server only. Encrypting them is recommended."),
      else: gettext("Backups are set up on this server only.")
  end

  defp progress_text(_data, _steps, nil, _protected),
    do: gettext("Every step is done.")

  defp progress_text(_data, steps, current, _protected) do
    n = Enum.find_index(steps, &(&1.key == current)) + 1

    gettext("Step %{n} of %{total}: %{title}",
      n: n,
      total: length(steps),
      title: step_title(current)
    )
  end

  defp format_at(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp format_at(_none), do: "—"
end
