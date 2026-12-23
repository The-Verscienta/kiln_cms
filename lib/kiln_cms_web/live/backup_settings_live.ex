defmodule KilnCMSWeb.BackupSettingsLive do
  @moduledoc """
  The Settings tab of the Backups pages (`/editor/backups/settings`, part of
  #2231): the backup settings this node runs with, read-only, each with where
  its value came from (`KilnCMS.Backups.Settings`). They are environment
  variables, so the page changes nothing; each row says which variable to set.

  ## Who

  A backup covers the whole instance, so, as on `KilnCMSWeb.BackupLive`,
  `mount/3` and `handle_params/3` ask `KilnCMSWeb.LiveUserAuth.platform_admin?/1`
  again: a user demoted, or whose grant expired, since the mount is sent to
  the access-denied page. The page sends no events and subscribes to
  nothing, so there is no other callback to guard.

  ## What it never shows

  `BACKUP_RCLONE_REMOTE`'s value (a remote can carry credentials: only
  whether it is set, with a link to the Destinations tab),
  `BACKUP_DATABASE_URL` (no row at all), a refused value's raw text (only
  that it was refused and the default used), and any encryption key: the
  `BACKUP_ENCRYPTION_KEY` and `BACKUP_ENCRYPTION_RECIPIENT` rows (#2224) say
  "Set" or "Not set" and show only the short key ids, public fingerprints a
  manifest will use to name the key a backup needs.

  ## Encryption applies to new backups

  A backup started while an encryption row is set is encrypted (#3824), so
  a set row carries the note "Applied to new backups" (ADR 0112): backups
  taken before it was set stay as they were written, and a backup running
  when it changed is refused a resume rather than mixing the two.

  ## While the console shares an origin

  `BACKUP_DIR` and the `BACKUP_MEDIA_EXCLUDE` globs are paths on this server.
  While the console shares its address with several organizations' sites
  (threat model, residual 16) the page shows the shared notice
  (`KilnCMSWeb.ConsoleOriginComponents.notice/1`) and leaves those two values
  out, asking `KilnCMSWeb.ConsoleOriginComponents.refusal/0` (fail-closed)
  again on every patch. The History tab (`KilnCMSWeb.BackupLive`) hides
  the same paths under the same check (#3781).

  ## A setting that has no effect

  "Back up before migrations", "Back up before Empty trash" and "Back up
  before deleting a form" keep the values their variables give them, but
  while in-app backups are off (`BACKUP_ENABLED=false`) those backups are
  skipped (`KilnCMS.Backups.Before.skip_reason/1` is `:disabled`), so an "On"
  there gets the note "Off while in-app backups are off" beside it (#3780):
  the row would otherwise read as a promise the server won't keep.

  ## Sources

  A row's source is "Environment" only when the environment set the value.
  Anything else, a default or a value set by another config file, reads
  "Not set in the environment" (see `KilnCMS.Backups.Settings`).
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Settings
  alias KilnCMSWeb.ConsoleOriginComponents

  import KilnCMSWeb.BackupComponents, only: [tabs: 1]

  # The rows whose values are paths on this server, hidden under a shared
  # origin.
  @path_vars ~w(BACKUP_DIR BACKUP_MEDIA_EXCLUDE)

  # The on/off rows of the backups taken before an operation, by the
  # operation `KilnCMS.Backups.Before.skip_reason/1` is asked about.
  @operation_vars %{
    "BACKUP_BEFORE_MIGRATE" => :migrate,
    "BACKUP_BEFORE_EMPTY_TRASH" => :empty_trash,
    "BACKUP_BEFORE_DELETE_FORM" => :delete_form
  }

  @impl true
  def mount(_params, _session, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:ok,
       socket
       |> assign(:page_title, gettext("Backup settings"))
       |> assign(:rows, [])
       |> assign(:skipped_vars, [])
       |> assign(:origin_refusal, nil)
       # The anchor `KilnCMSWeb.SettingsLive` renders the backup-email choice
       # under, for the same predicate, so the link never leads nowhere.
       |> assign(
         :backup_reports?,
         KilnCMS.Accounts.Scoping.platform_admin?(socket.assigns.current_user)
       )}
    else
      {:ok, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  # Re-checked here because `handle_params/3` runs on every patch, long after
  # the mount guard was evaluated. The rows and the origin are read here, not
  # at mount, so each patch reads them fresh.
  @impl true
  def handle_params(_params, _uri, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:noreply,
       socket
       |> assign(:origin_refusal, ConsoleOriginComponents.refusal())
       |> assign(:rows, Settings.rows())
       |> assign(:skipped_vars, skipped_vars())}
    else
      {:noreply, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:backups}
    >
      <div id="backup-settings-page" class="mx-auto max-w-3xl space-y-6 p-4 sm:p-6">
        <.tabs active={:settings} />

        <ConsoleOriginComponents.notice :if={@origin_refusal} id="console-origin-notice">
          {gettext("The backup directory and the media exclusion patterns are hidden too.")}
        </ConsoleOriginComponents.notice>

        <div>
          <h1 class="text-2xl font-semibold">{gettext("Backup settings")}</h1>
          <p class="mt-1 text-sm text-base-content/70">
            {gettext(
              "What this server backs up with. These are environment variables: change one on the server and restart to apply it."
            )}
            <a
              href={docs_url("environment-variables.md#in-app-backups-484")}
              target="_blank"
              rel="noopener"
              class="link ml-1 inline-flex items-center gap-1"
            >
              {gettext("All backup variables")}
              <.icon name="hero-arrow-top-right-on-square" class="size-3" />
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
          </p>
        </div>

        <ul id="backup-settings" class="card divide-y divide-base-content/10">
          <li
            :for={row <- @rows}
            id={"backup-setting-#{row.var}"}
            data-source={row.source}
            class="flex flex-wrap items-start justify-between gap-x-4 gap-y-2 px-4 py-3"
          >
            <div class="min-w-0 space-y-0.5">
              <p class="text-sm font-medium">{label(row.var)}</p>
              <p class="font-mono text-xs text-base-content/70">{row.var}</p>
            </div>
            <div class="flex min-w-0 flex-col items-end gap-1 text-right">
              <.setting_value row={row} hidden?={hidden?(row, @origin_refusal)} />
              <span
                :if={row.kind == :encryption and row.value != []}
                id={applied_note_id(row.var)}
                data-role="note"
                class="inline-flex items-center gap-1 text-xs text-base-content/70"
              >
                <.icon name="hero-lock-closed" class="size-3.5 shrink-0" />
                {gettext("Applied to new backups")}
              </span>
              <span
                :if={row.var in @skipped_vars and row.value == true}
                id={skipped_note_id(row.var)}
                data-role="note"
                class="inline-flex items-center gap-1 text-xs text-warning-ink"
              >
                <.icon name="hero-exclamation-triangle" class="size-3.5 shrink-0" />
                {gettext("Off while in-app backups are off")}
              </span>
              <span data-role="source">
                <.badge variant={source_variant(row.source)}>{source_label(row.source)}</.badge>
              </span>
            </div>
          </li>
        </ul>

        <.backup_emails user={@current_user} link?={@backup_reports?} />
      </div>
    </Layouts.console>
    """
  end

  attr :user, :map, required: true

  attr :link?, :boolean,
    required: true,
    doc: "whether `KilnCMSWeb.SettingsLive` renders `#notify-on-backup` for this user"

  @doc """
  The signed-in admin's own backup-email choice (`User.notify_on_backup`),
  with a link to where they change it only when that page draws the choice
  (`link?`), so the link never leads nowhere.
  """
  def backup_emails(assigns) do
    ~H"""
    <section id="backup-settings-report" class="card card-pad space-y-1 text-sm">
      <h2 class="font-medium">{gettext("Backup emails")}</h2>
      <p class="text-base-content/70">
        {gettext("Your choice: %{choice}. Each platform admin picks their own.",
          choice: report_choice(@user)
        )}
        <.link
          :if={@link?}
          id="backup-settings-report-link"
          navigate={~p"/editor/settings" <> "#notify-on-backup"}
          class="link ml-1"
        >
          {gettext("Change it in your settings")}
        </.link>
      </p>
    </section>
    """
  end

  attr :row, :map, required: true
  attr :hidden?, :boolean, required: true

  defp setting_value(%{hidden?: true} = assigns) do
    ~H"""
    <span data-role="value" class="text-sm text-base-content/70">
      <.icon name="hero-lock-closed" class="mr-1 size-4" />{gettext("Hidden")}
    </span>
    """
  end

  defp setting_value(%{row: %{kind: :presence}} = assigns) do
    ~H"""
    <span data-role="value" class="text-sm">
      {if @row.value, do: gettext("Set"), else: gettext("Not set")}
      <.link navigate={~p"/editor/backups/destinations"} class="link ml-1 text-xs">
        {gettext("Destinations")}
      </.link>
    </span>
    """
  end

  defp setting_value(%{row: %{kind: :encryption}} = assigns) do
    ~H"""
    <span data-role="value" class="text-sm">
      <%= if @row.value == [] do %>
        {gettext("Not set")}
      <% else %>
        {gettext("Set")}
        <span
          :for={key_id <- @row.value}
          data-role="key-id"
          title={gettext("Key id (a public fingerprint, not the key)")}
          class="ml-1 font-mono text-xs text-base-content/70"
        >
          {KilnCMS.Backups.Crypt.short_key_id(key_id)}
        </span>
      <% end %>
    </span>
    """
  end

  defp setting_value(assigns) do
    ~H"""
    <span data-role="value" class="break-words text-sm">{value_text(@row)}</span>
    """
  end

  defp hidden?(%{var: var}, refusal), do: not is_nil(refusal) and var in @path_vars

  # The on/off rows whose backup is skipped because in-app backups are off.
  defp skipped_vars do
    for {var, operation} <- @operation_vars,
        Before.skip_reason(operation) == :disabled,
        do: var
  end

  # "BACKUP_BEFORE_EMPTY_TRASH" -> "backup-before-empty-trash-skipped".
  defp skipped_note_id(var),
    do: (var |> String.downcase() |> String.replace("_", "-")) <> "-skipped"

  # "BACKUP_ENCRYPTION_KEY" -> "backup-encryption-key-applied".
  defp applied_note_id(var),
    do: (var |> String.downcase() |> String.replace("_", "-")) <> "-applied"

  defp label("BACKUP_ENABLED"), do: gettext("In-app backups")
  defp label("BACKUP_DIR"), do: gettext("Backup directory")
  defp label("BACKUP_KEEP_DAYS"), do: gettext("Keep local backups for")
  defp label("BACKUP_STALE_AFTER_HOURS"), do: gettext("Warn when the newest backup is older than")
  defp label("BACKUP_MEDIA_PART_MB"), do: gettext("Media archive part size")
  defp label("BACKUP_MEDIA_EXCLUDE"), do: gettext("Media left out")
  defp label("BACKUP_LOCK_WAIT_SECONDS"), do: gettext("Wait for a table lock")
  defp label("BACKUP_FREE_SPACE_CHECK"), do: gettext("Free-space check")
  defp label("BACKUP_RCLONE_REMOTE"), do: gettext("Off-site rclone remote")
  defp label("BACKUP_RCLONE_REMOTE_PRUNE"), do: gettext("Prune the rclone remote")
  defp label("BACKUP_BEFORE_MIGRATE"), do: gettext("Back up before migrations")

  defp label("BACKUP_BEFORE_MIGRATE_REUSE_MINUTES"),
    do: gettext("Reuse a backup before migrations from the last")

  defp label("BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES"),
    do: gettext("Time limit for the backup before migrations")

  defp label("BACKUP_BEFORE_EMPTY_TRASH"), do: gettext("Back up before Empty trash")

  defp label("BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES"),
    do: gettext("Reuse a backup before Empty trash from the last")

  defp label("BACKUP_BEFORE_DELETE_FORM"),
    do: gettext("Back up before deleting a form with submissions")

  defp label("BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES"),
    do: gettext("Reuse a backup before deleting a form from the last")

  defp label("BACKUP_BEFORE_ALLOW_FAILURE"), do: gettext("Go ahead when the backup fails")
  defp label("BACKUP_ENCRYPTION_KEY"), do: gettext("Encryption key (can restore)")
  defp label("BACKUP_ENCRYPTION_RECIPIENT"), do: gettext("Encryption recipients (encrypt only)")

  defp value_text(%{kind: :flag, value: true}), do: gettext("On")
  defp value_text(%{kind: :flag, value: false}), do: gettext("Off")
  defp value_text(%{kind: :path, value: path}), do: path
  defp value_text(%{kind: :days, value: n}), do: ngettext("1 day", "%{count} days", n)
  defp value_text(%{kind: :hours, value: n}), do: ngettext("1 hour", "%{count} hours", n)
  defp value_text(%{kind: :mb, value: n}), do: gettext("%{count} MB", count: n)
  defp value_text(%{kind: :seconds, value: n}), do: ngettext("1 second", "%{count} seconds", n)
  defp value_text(%{kind: :minutes, value: n}), do: ngettext("1 minute", "%{count} minutes", n)
  defp value_text(%{kind: :globs, value: []}), do: gettext("Nothing")
  defp value_text(%{kind: :globs, value: globs}), do: Enum.join(globs, ", ")
  defp value_text(%{kind: :operations, value: []}), do: gettext("Never")
  defp value_text(%{kind: :operations, value: names}), do: Enum.join(names, ", ")

  defp source_label(:env), do: gettext("Environment")
  defp source_label(:refused), do: gettext("Your value was refused, default used")
  defp source_label(_default), do: gettext("Not set in the environment")

  defp source_variant(:env), do: "info"
  defp source_variant(:refused), do: "warning"
  defp source_variant(_default), do: "neutral"

  # As `KilnCMS.Notifications.backup_mail?/2` reads it: a value a newer
  # release stored is the default.
  defp report_choice(%{notify_on_backup: :every_run}), do: gettext("Every run")
  defp report_choice(%{notify_on_backup: :off}), do: gettext("Off")
  defp report_choice(_failures_or_unknown), do: gettext("Failures only")
end
