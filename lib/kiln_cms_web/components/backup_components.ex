defmodule KilnCMSWeb.BackupComponents do
  @moduledoc """
  What the Backups pages share (part of #2219): the tabs, and the words for a
  schedule's cadence, its next window, its last outcome and the alarm
  threshold it sets.

  `KilnCMSWeb.BackupLive` (the Backups tab, `/editor/backups`),
  `KilnCMSWeb.BackupScheduleLive` (the Schedule tab,
  `/editor/backups/schedules`) and the home strips in
  `KilnCMSWeb.OverviewLive` all say these things, so they say them from here.

  The tabs are links to separate pages, each its own LiveView at
  `/editor/backups/<tab>`, so the tabs #2231 adds slot in as one more entry
  each, as Destinations (`KilnCMSWeb.BackupDestinationsLive`, #2220) and Log
  (`KilnCMSWeb.BackupLogLive`, part of #2230) and Settings
  (`KilnCMSWeb.BackupSettingsLive`, part of #2231) did. The setup page
  (`KilnCMSWeb.BackupSetupLive`, part of #2231) is not a tab: the Backups
  tab links to it (`setup_banner/1`) while setup is incomplete.
  """
  use KilnCMSWeb, :html

  alias KilnCMS.Types.UnknownAtom

  @tabs [:history, :schedule] ++ [:destinations, :settings, :log]

  @doc "The tab keys, in the order they are shown."
  @spec tab_keys() :: [atom()]
  def tab_keys, do: @tabs

  attr :active, :atom, required: true, values: @tabs

  @doc "The Backups pages' tabs, with `aria-current` on the one shown."
  def tabs(assigns) do
    assigns = assign(assigns, :tabs, Enum.map(@tabs, &tab/1))

    ~H"""
    <nav id="backup-tabs" class="tabs" aria-label={gettext("Backup pages")}>
      <.link
        :for={tab <- @tabs}
        id={"backup-tab-#{tab.key}"}
        navigate={tab.path}
        class={["tab", tab.key == @active && "tab-active"]}
        aria-current={tab.key == @active && "page"}
      >
        {tab.label}
      </.link>
    </nav>
    """
  end

  defp tab(:history), do: %{key: :history, path: ~p"/editor/backups", label: gettext("Backups")}

  defp tab(:schedule),
    do: %{key: :schedule, path: ~p"/editor/backups/schedules", label: gettext("Schedule")}

  defp tab(:destinations),
    do: %{
      key: :destinations,
      path: ~p"/editor/backups/destinations",
      label: gettext("Destinations")
    }

  defp tab(:settings),
    do: %{key: :settings, path: ~p"/editor/backups/settings", label: gettext("Settings")}

  defp tab(:log), do: %{key: :log, path: ~p"/editor/backups/log", label: gettext("Log")}

  @doc """
  The off-site alarm line for `Backups.status/0`'s `offsite`, or nil when
  there is no alarm. The Backups page and the home strip both say it.

    * a backup that reached only some of its off-site destinations (#2220):
      how many, and which failed;
    * a backup that succeeded but was copied to no destination at all (the
      stored destinations couldn't be read and `BACKUP_RCLONE_REMOTE` was
      unset, #2951): why.

  Only the failed destinations still configured are named (`failed`,
  #2951); those removed since (`gone`) are counted beside them. Once every
  failed destination was removed, there is no line. Anything else with
  nothing in `failed` keeps the line: no alarm is dropped on a guess.
  """
  @spec offsite_headline(map() | nil) :: String.t() | nil
  def offsite_headline(%{failed: [], gone: [_ | _]}), do: nil

  def offsite_headline(%{state: :failed, succeeded?: true, failed: failed}) do
    gettext("The last backup was not copied off-site: %{reasons}",
      reasons: Enum.map_join(failed, "; ", &not_copied_reason/1)
    )
  end

  def offsite_headline(%{state: :partial, ok: ok, total: total, failed: failed} = offsite) do
    names = Enum.map_join(failed, ", ", &run_destination_label(&1.key, &1.label))

    case Map.get(offsite, :gone, []) do
      [] ->
        gettext(
          "The last backup reached %{ok} of %{total} off-site destinations — %{names} failed",
          ok: ok,
          total: total,
          names: names
        )

      gone ->
        ngettext(
          "The last backup reached %{ok} of %{total} off-site destinations — %{names} failed (%{count} more failed and was removed since)",
          "The last backup reached %{ok} of %{total} off-site destinations — %{names} failed (%{count} more failed and were removed since)",
          length(gone),
          ok: ok,
          total: total,
          names: names
        )
    end
  end

  def offsite_headline(_offsite), do: nil

  @doc """
  The freshness alarm lines for `Backups.status/0`'s `destinations_stale`
  (#2229), one per destination no backup has reached lately, as
  `%{id: id, text: text}`: "No backup has reached X in N hours", or "in the
  last N days" when nothing reached it as far back as the status looked
  (at least a day).
  When only some of the expected components are stale there, the line names
  the one that is. `id` is `"dest-<id>"` for a stored destination and
  `"env"` for `BACKUP_RCLONE_REMOTE`, never the key, which can carry the
  remote's text. The Backups page, the Schedule tab and the home strip all
  say them, beside the last backup's off-site line.
  """
  @spec freshness_lines(map()) :: [%{id: String.t(), text: String.t()}]
  def freshness_lines(%{destinations_stale: [_ | _] = stale} = status) do
    expected = Map.get(status, :expected, [])

    for entry <- stale do
      %{id: freshness_id(entry.key), text: freshness_text(entry, expected)}
    end
  end

  def freshness_lines(_status), do: []

  @doc """
  Where backups stand, as three short facts for the home page (part of
  #2231): the schedule, the last verified backup and the off-site copy,
  each `%{key: key, text: text, ok?: ok?}`, in that order. `ok?` is `false`
  for a fact that needs fixing, `true` for one that doesn't, and `nil` for
  one this status can't judge (no in-app schedule: host cron may run one;
  no off-site copy recorded and no destination waiting for one).

  Worked out from `Backups.status/0` alone, like the strips' headlines:

    * `:schedule` — when the next backup is, if every expected component
      has a schedule that fires here (each one's `next_at`); otherwise
      which component isn't scheduled here, that an in-app schedule exists
      but can't run here, that the schedules couldn't be read, or that
      there is no in-app schedule;
    * `:verified` — how long ago the last verified backup (`last_good`) of
      the component backed up longest ago was, so it never reads fresher
      than the weakest one, or which component has none;
    * `:offsite` — what the last backup with destinations did off-site,
      as a count of destinations.

  Counts and times only, never a destination's label or key, nor a path:
  the line is safe to show when the console shares an origin with the
  public site (`KilnCMSWeb.ConsoleOriginComponents.refusal/0`).
  """
  @spec status_facts(map()) :: [%{key: atom(), text: String.t(), ok?: boolean() | nil}]
  def status_facts(status) do
    [
      Map.put(schedule_fact(status), :key, :schedule),
      Map.put(verified_fact(status), :key, :verified),
      Map.put(offsite_fact(status), :key, :offsite)
    ]
  end

  defp schedule_fact(%{schedules: :unreadable}),
    do: %{text: gettext("The backup schedules couldn't be read"), ok?: false}

  defp schedule_fact(status) do
    expected = Map.get(status, :expected, [])

    next_ats =
      for component <- expected,
          at = get_in(status, [:components, component, :next_at]),
          match?(%DateTime{}, at),
          into: %{},
          do: {component, at}

    unscheduled = Enum.reject(expected, &Map.has_key?(next_ats, &1))

    cond do
      next_ats != %{} and unscheduled == [] ->
        %{
          text:
            gettext("Next backup %{when}", when: until(Enum.min(Map.values(next_ats), DateTime))),
          ok?: true
        }

      next_ats != %{} ->
        %{
          text:
            gettext("Next backup %{when}; %{component} isn't scheduled here",
              when: until(Enum.min(Map.values(next_ats), DateTime)),
              component: Enum.map_join(unscheduled, ", ", &freshness_component_name/1)
            ),
          ok?: false
        }

      enabled_schedule?(Map.get(status, :schedules)) ->
        %{text: gettext("The in-app schedule isn't running here"), ok?: false}

      true ->
        %{text: gettext("No in-app schedule (host cron, if set up)"), ok?: nil}
    end
  end

  defp enabled_schedule?(schedules) when is_list(schedules),
    do: Enum.any?(schedules, & &1.schedule.enabled)

  defp enabled_schedule?(_schedules), do: false

  defp verified_fact(status) do
    expected = Map.get(status, :expected, [])
    goods = for c <- expected, do: {c, get_in(status, [:components, c, :last_good])}

    {have, missing} =
      Enum.split_with(goods, fn {_c, good} -> match?(%{at: %DateTime{}}, good) end)

    cond do
      have == [] ->
        %{text: gettext("No verified backup yet"), ok?: false}

      missing != [] ->
        [{component, _} | _] = missing

        %{
          text:
            gettext("No verified %{component} backup yet",
              component: freshness_component_name(component)
            ),
          ok?: false
        }

      true ->
        oldest = have |> Enum.map(fn {_c, good} -> good.at end) |> Enum.min(DateTime)

        healthy? =
          Enum.all?(expected, fn c ->
            cs = get_in(status, [:components, c])
            not (cs.stale? or cs.failed?)
          end)

        %{text: gettext("Last verified backup %{ago} ago", ago: ago(oldest)), ok?: healthy?}
    end
  end

  defp offsite_fact(status) do
    offsite = Map.get(status, :offsite) || %{state: :none}
    fresh? = Map.get(status, :destinations_stale, []) == []

    case offsite do
      %{state: :complete, total: total} ->
        %{
          text:
            ngettext(
              "Copied off-site to %{count} destination",
              "Copied off-site to %{count} destinations",
              total
            ),
          ok?: fresh?
        }

      %{state: :partial, ok: ok, total: total} ->
        %{
          text:
            gettext("Copied off-site to %{ok} of %{total} destinations", ok: ok, total: total),
          ok?: offsite_ok?(offsite, fresh?)
        }

      %{state: :failed} ->
        %{text: gettext("Not copied off-site"), ok?: offsite_ok?(offsite, fresh?)}

      %{state: :unknown} ->
        %{text: gettext("The off-site copy couldn't be checked"), ok?: false}

      _none ->
        %{text: gettext("No off-site copy recorded"), ok?: if(fresh?, do: nil, else: false)}
    end
  end

  # A partial or failed copy is fixable only while a failed destination is
  # still configured: once each was removed, `offsite_headline/1` drops its
  # alarm and this says nothing either way. A backup that failed outright is
  # the component's own alarm, and not ok here.
  defp offsite_ok?(%{failed: [], gone: [_ | _]}, true = _fresh?), do: nil
  defp offsite_ok?(_offsite, _fresh?), do: false

  defp freshness_id("dest:" <> id), do: "dest-" <> id
  defp freshness_id(_env_key), do: "env"

  defp freshness_text(entry, expected) do
    destination = run_destination_label(entry.key, entry.label)

    case freshness_component(entry.components, expected) do
      nil -> freshness_any(entry, destination)
      component -> freshness_of(entry, destination, component)
    end
  end

  # The component to name: the one stale component when another expected one
  # is fine there; nil (say "backup") otherwise.
  defp freshness_component([component], [_, _ | _]), do: freshness_component_name(component)
  defp freshness_component(_components, _expected), do: nil

  defp freshness_component_name(:db), do: gettext("database")
  defp freshness_component_name(:media), do: gettext("media")
  defp freshness_component_name(_other), do: nil

  defp freshness_any(%{last_at: nil, lookback_days: days}, destination)
       when days >= 1 do
    ngettext(
      "No backup has reached %{destination} in the last %{count} day.",
      "No backup has reached %{destination} in the last %{count} days.",
      days,
      destination: destination
    )
  end

  defp freshness_any(%{hours: hours}, destination) do
    ngettext(
      "No backup has reached %{destination} in %{count} hour.",
      "No backup has reached %{destination} in %{count} hours.",
      hours,
      destination: destination
    )
  end

  defp freshness_of(%{last_at: nil, lookback_days: days}, destination, component)
       when days >= 1 do
    ngettext(
      "No %{component} backup has reached %{destination} in the last %{count} day.",
      "No %{component} backup has reached %{destination} in the last %{count} days.",
      days,
      destination: destination,
      component: component
    )
  end

  defp freshness_of(%{hours: hours}, destination, component) do
    ngettext(
      "No %{component} backup has reached %{destination} in %{count} hour.",
      "No %{component} backup has reached %{destination} in %{count} hours.",
      hours,
      destination: destination,
      component: component
    )
  end

  defp not_copied_reason(%{key: key, label: label}) do
    if key == KilnCMS.Backups.RunDestination.unreadable_key(),
      do: gettext("couldn't read the backup destinations, and BACKUP_RCLONE_REMOTE was not set"),
      else: gettext("%{name} failed", name: label || key)
  end

  @doc """
  The alarm lines for retention that was skipped or stopped part-way (#2487),
  one per place in `Backups.status/0`'s `retention`, as `%{id: id, text: text}`:
  `id` is `"local-<dir id>"` for a backup directory with a `.kiln-dir-id`,
  `"local"` for one without, `"cron-<dir id>"` or `"cron"` for the host's
  `backup.sh prune` of one (#3003), and `"dest-<id>"` for a destination. Each
  names the backup whose prune it was by its date (a cron prune's line by
  when it ran). When more than one backup directory has a line (a cluster
  whose nodes back up to their own disks), each local and cron line also
  names its directory by the first eight characters of its id. The reason
  stays English, as the run log or the cron log says it. The Backups page
  and the home strip both say them.
  """
  @spec retention_lines(map()) :: [%{id: String.t(), text: String.t()}]
  def retention_lines(%{retention: notices}) when is_list(notices) do
    several_dirs? =
      notices
      |> Enum.filter(&(&1.scope in [:local, :cron]))
      |> Enum.uniq_by(& &1[:dir_id])
      |> length() > 1

    Enum.map(notices, &retention_line(&1, several_dirs?))
  end

  def retention_lines(_status), do: []

  defp retention_line(%{scope: :local} = n, several_dirs?) do
    text = retention_text(n, nil)
    text = if several_dirs?, do: with_directory(text, n[:dir_id]), else: text

    %{id: local_line_id(n[:dir_id]), text: text}
  end

  defp retention_line(%{scope: :cron} = n, several_dirs?) do
    text = cron_retention_text(n)
    text = if several_dirs?, do: with_directory(text, n[:dir_id]), else: text

    %{id: cron_line_id(n[:dir_id]), text: text}
  end

  defp retention_line(%{scope: {:destination, "dest:" <> id}} = n, _several_local?) do
    %{id: "dest-" <> id, text: retention_text(n, n.label)}
  end

  # The env destination's notices are one per backup directory (#2950).
  defp retention_line(%{scope: {:destination, key}} = n, _several_local?) do
    id = if n[:dir_id], do: "dest-" <> key <> "-" <> n[:dir_id], else: "dest-" <> key
    %{id: id, text: retention_text(n, n.label)}
  end

  defp local_line_id(nil), do: "local"
  defp local_line_id(dir_id), do: "local-" <> dir_id

  defp cron_line_id(nil), do: "cron"
  defp cron_line_id(dir_id), do: "cron-" <> dir_id

  defp with_directory(text, nil),
    do: gettext("%{line} (backup directory without an id)", line: text)

  defp with_directory(text, dir_id),
    do:
      gettext("%{line} (backup directory %{id})",
        line: text,
        id: String.slice(dir_id, 0, 8)
      )

  defp retention_text(%{outcome: :skipped} = n, nil),
    do:
      gettext(
        "Retention was skipped on the backup of %{date}: %{reason}. Nothing was deleted, so local backups will build up until this is fixed.",
        date: retention_date(n),
        reason: n.reason || "—"
      )

  defp retention_text(%{outcome: :stopped} = n, nil),
    do:
      gettext(
        "Retention stopped part-way on the backup of %{date}: %{reason}. What it hadn't reached stays until this is fixed.",
        date: retention_date(n),
        reason: n.reason || "—"
      )

  defp retention_text(%{outcome: :skipped} = n, name),
    do:
      gettext(
        "Retention on %{name} was skipped on the backup of %{date}: %{reason}. Nothing was deleted there, so backups will build up there until this is fixed.",
        name: name,
        date: retention_date(n),
        reason: n.reason || "—"
      )

  defp retention_text(%{outcome: :stopped} = n, name),
    do:
      gettext(
        "Retention on %{name} stopped part-way on the backup of %{date}: %{reason}. What it hadn't reached stays until this is fixed.",
        name: name,
        date: retention_date(n),
        reason: n.reason || "—"
      )

  # The host's `backup.sh prune` (#3003), dated by when it ran.
  defp cron_retention_text(%{outcome: :skipped} = n),
    do:
      gettext(
        "The host's backup.sh prune was skipped on %{date}: %{reason}. Nothing was deleted, so local backups will build up until this is fixed.",
        date: retention_date(n),
        reason: n.reason || "—"
      )

  defp cron_retention_text(%{outcome: :stopped} = n),
    do:
      gettext(
        "The host's backup.sh prune on %{date} kept what it couldn't check or delete: %{reason}. Those backups stay until this is fixed.",
        date: retention_date(n),
        reason: n.reason || "—"
      )

  # The backup's own time (its stamp), or when the notice was written.
  defp retention_date(%{stamp: stamp, at: at}) do
    when_at =
      case is_binary(stamp) && KilnCMS.Backups.Artifact.parse_stamp(stamp) do
        {:ok, %DateTime{} = started} -> started
        _none -> at
      end

    Calendar.strftime(when_at, "%Y-%m-%d %H:%M UTC")
  end

  @doc """
  The warning for backups a schedule or an editor operation keeps (#2228)
  that were found deleted outside the app (#2931): one sentence per notice of `Backups.status/0`'s
  `held_deleted` (one per backup directory), what it usually means, and a
  link to the guide's "The hold markers". The Backups page and the Schedule
  tab both show it; `id` is the element's id. Each sentence is dated by the
  detection and names up to ten backups by component and date, with "and N
  more" past that.
  """
  attr :id, :string, required: true
  attr :notices, :list, required: true

  def held_deleted_warning(assigns) do
    ~H"""
    <div id={@id} class="space-y-1">
      <p :for={{notice, n} <- Enum.with_index(@notices)} id={"#{@id}-#{n}"} class="font-medium">
        {held_deleted_line(notice)}
      </p>
      <p>
        {gettext(
          "This usually means the host's scripts/backup.sh is older than this release and ignores .hold markers. Replace it with this release's copy."
        )}
        <a
          id={"#{@id}-docs"}
          href={docs_url("backups.md#the-hold-markers")}
          target="_blank"
          rel="noopener"
          class="link inline-flex items-center gap-1"
        >
          {gettext("About the hold markers")}
          <.icon name="hero-arrow-top-right-on-square" class="size-3" />
        </a>
      </p>
    </div>
    """
  end

  @doc """
  The note a Backups page shows while the console shares an origin with
  several organizations' sites, or that can't be told
  (`KilnCMS.Backups.console_origin_refusal/1`; threat model, residual 16):
  what is off on that page, why, and how to lift it. `page` picks the
  sentence: `:backups` (downloads, Back up now, Resume, Re-send) or
  `:destinations` (adding, changing, testing and trusting destinations).
  On `:backups`, `reason` (`KilnCMS.Backups.download_refusal_reason/0`) picks
  the why: `:org_count_unknown` says Kiln can't tell yet how many
  organizations there are; anything else says there is more than one.
  """
  attr :id, :string, required: true
  attr :page, :atom, required: true, values: [:backups, :destinations]

  attr :reason, :atom,
    default: :several_orgs,
    doc: "`KilnCMS.Backups.download_refusal_reason/0`, on the `:backups` page"

  def console_origin_note(assigns) do
    ~H"""
    <p
      id={@id}
      class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning-ink"
    >
      {console_origin_sentence(@page, @reason)}
      <a
        href={docs_url("code-injection.md")}
        target="_blank"
        rel="noopener"
        class="link ml-1 inline-flex items-center gap-1"
      >
        {gettext("Learn more")}
        <.icon name="hero-arrow-top-right-on-square" class="size-3" />
        <span class="sr-only">{gettext("(opens in a new tab)")}</span>
      </a>
    </p>
    """
  end

  defp console_origin_sentence(:backups, :org_count_unknown),
    do:
      gettext(
        "Downloads, Back up now, Resume and Re-send are off: the console shares its address with your organizations' sites (KILN_CONSOLE_HOST is unset and Kiln can't tell yet how many organizations there are), so a site's injected code could use them. Scheduled backups still run. Set KILN_CONSOLE_HOST, or use bin/backup on the server."
      )

  defp console_origin_sentence(:backups, _several_orgs),
    do:
      gettext(
        "Downloads, Back up now, Resume and Re-send are off: the console shares its address with your organizations' sites (KILN_CONSOLE_HOST is unset and there is more than one organization), so a site's injected code could use them. Scheduled backups still run. Set KILN_CONSOLE_HOST, or use bin/backup on the server."
      )

  defp console_origin_sentence(:destinations, _reason),
    do:
      gettext(
        "Adding, editing, enabling, testing and trusting destinations is off: the console shares its address with your organizations' sites (KILN_CONSOLE_HOST is unset and there is more than one organization), so a site's injected code could send your backups somewhere of its choosing. Set KILN_CONSOLE_HOST to turn it back on. Deleting a destination still works."
      )

  @doc """
  The flash for a click `KilnCMS.Backups.console_origin_refusal/1` refused.
  """
  @spec console_origin_flash() :: String.t()
  def console_origin_flash, do: KilnCMSWeb.ConsoleOriginComponents.flash()

  @doc """
  One held-deleted notice (`Backups.status/0`'s `held_deleted`) in words:
  when it was found, how many backups, and which (up to ten listed).
  """
  @spec held_deleted_line(map()) :: String.t()
  def held_deleted_line(%{units: units, at: at} = notice) do
    total = max(notice[:total] || 0, length(units))
    listed = Enum.map_join(units, ", ", &held_unit_label/1)

    named =
      case total - length(units) do
        more when more > 0 ->
          ngettext("%{units} and %{count} more", "%{units} and %{count} more", more,
            units: listed
          )

        _none ->
          listed
      end

    ngettext(
      "On %{date}, a backup a schedule or an editor operation keeps was deleted outside the app: %{units}.",
      "On %{date}, %{count} backups a schedule or an editor operation keeps were deleted outside the app: %{units}.",
      total,
      date: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC"),
      units: named
    )
  end

  # `"<kind>:<stamp>"`: the component and the backup's date; anything else
  # (a kind or stamp a newer release wrote) as stored.
  defp held_unit_label(unit) do
    with [kind, stamp] <- String.split(unit, ":", parts: 2),
         {:ok, component} <- held_component(kind),
         {:ok, at} <- KilnCMS.Backups.Artifact.parse_stamp(stamp) do
      gettext("%{component} backup of %{date}",
        component: component,
        date: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
      )
    else
      _unknown -> unit
    end
  end

  defp held_component("db"), do: {:ok, component_label(:db)}
  defp held_component("media"), do: {:ok, component_label(:media)}
  defp held_component(_other), do: :error

  @doc """
  What a run's off-site destination is called: the label the run recorded,
  or, for the entry a run records when the stored destinations couldn't be
  read (`KilnCMS.Backups.RunDestination.unreadable_key/0`), a sentence.
  """
  @spec run_destination_label(String.t(), String.t() | nil) :: String.t()
  def run_destination_label(key, label) do
    if key == KilnCMS.Backups.RunDestination.unreadable_key(),
      do: gettext("the stored destinations (couldn't be read)"),
      else: label || key
  end

  @doc "A component's name: Database, Media, or what a newer release stored."
  @spec component_label(atom() | UnknownAtom.t()) :: String.t()
  def component_label(:db), do: gettext("Database")
  def component_label(:media), do: gettext("Media")
  # A component a newer release wrote (#2219): shown as stored.
  def component_label(%UnknownAtom{value: value}), do: value

  @doc "A backup run's status (`KilnCMS.Backups.Run`)."
  @spec run_status_label(atom()) :: String.t()
  def run_status_label(:succeeded), do: gettext("Succeeded")
  def run_status_label(:failed), do: gettext("Failed")
  def run_status_label(:running), do: gettext("Running")
  def run_status_label(:skipped), do: gettext("Skipped")
  def run_status_label(:canceled), do: gettext("Canceled")

  @doc "Why a backup can't run here (`KilnCMS.Backups.availability/0`'s reason)."
  @spec unavailable_message(atom() | nil) :: String.t()
  def unavailable_message(:disabled),
    do: gettext("In-app backups are turned off (BACKUP_ENABLED).")

  def unavailable_message(:no_database_url),
    do: gettext("No database connection is configured for backups.")

  def unavailable_message(reason) when reason in [:no_pg_dump, :no_pg_restore],
    do:
      gettext(
        "PostgreSQL client tools aren't installed in this image, so a backup can't run here. Cron backups on the host are unaffected."
      )

  def unavailable_message(:console_shares_origin), do: console_origin_flash()

  def unavailable_message(_reason), do: gettext("A backup can't run on this deployment.")

  @doc """
  The flash for a backup request `KilnCMS.Backups.request/2` queued or
  folded (`status`), for a fresh backup (`:backup`) or a resume
  (`:resume`). The Backups tab and the setup page both say it.
  """
  @spec queued_message(:queued | :folded, :backup | :resume) :: String.t()
  def queued_message(:queued, _asked),
    do: gettext("A backup is running; this one starts when it finishes.")

  # A request folds only into a queued one of its own kind (#2540).
  def queued_message(:folded, :backup),
    do:
      gettext(
        "A backup is running and another is already queued; that queued backup covers this request."
      )

  def queued_message(:folded, :resume),
    do:
      gettext(
        "A backup is running and a resume of this backup is already queued; that queued resume covers this request."
      )

  @doc """
  The flash for a request refused as `{:queue_busy, queued}` (#2540): one of
  another kind is queued, so nothing was. `asked` is what was asked for.
  """
  @spec queue_busy_message(:backup | :resume, :backup | {:resume, String.t()}) :: String.t()
  def queue_busy_message(:backup, {:resume, stamp}),
    do:
      gettext(
        "A backup is running and a resume of %{stamp} is queued after it, so this backup was not queued. Try again once the queue clears.",
        stamp: stamp
      )

  def queue_busy_message(:resume, {:resume, stamp}),
    do:
      gettext(
        "A backup is running and a resume of %{stamp} is queued after it, so this resume was not queued. Try again once the queue clears.",
        stamp: stamp
      )

  def queue_busy_message(:resume, :backup),
    do:
      gettext(
        "A backup is running and a new backup is queued after it, so this resume was not queued. Try again once the queue clears."
      )

  @doc """
  The Backups tab's "Set up backups" banner (part of #2231), linking to the
  setup page. The tab shows it while `KilnCMS.Backups.Setup.banner?/2` holds.
  """
  attr :id, :string, default: "backup-setup-banner"

  def setup_banner(assigns) do
    ~H"""
    <section
      id={@id}
      class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-primary/30 bg-primary/5 p-4 text-sm"
    >
      <div class="flex min-w-0 items-start gap-2">
        <.icon name="hero-shield-check" class="mt-0.5 size-5 shrink-0 text-primary-ink" />
        <div class="min-w-0">
          <p class="font-medium">{gettext("Backups aren't set up yet")}</p>
          <p class="text-base-content/70">
            {gettext(
              "No schedule backs this server up, and there is no backup from the last 8 days. Setup walks you through a schedule, an off-site copy, a test and the first backup."
            )}
          </p>
        </div>
      </div>
      <.link
        navigate={~p"/editor/backups/setup"}
        data-role="open-setup"
        class="btn btn-primary btn-sm"
      >
        {gettext("Set up backups")}
      </.link>
    </section>
    """
  end

  @sub_daily_hours %{every_2h: 2, every_4h: 4, every_8h: 8, every_12h: 12}

  @doc "A weekday (1 = Monday) through gettext, never `Calendar.strftime/2` (not translated)."
  @spec weekday(1..7) :: String.t()
  def weekday(1), do: gettext("Monday")
  def weekday(2), do: gettext("Tuesday")
  def weekday(3), do: gettext("Wednesday")
  def weekday(4), do: gettext("Thursday")
  def weekday(5), do: gettext("Friday")
  def weekday(6), do: gettext("Saturday")
  def weekday(7), do: gettext("Sunday")

  @doc """
  A schedule's cadence in words: "Every week on Thursday at 02:30
  (Etc/UTC)". Takes anything with the four timing fields, so the Schedule
  form previews an unsaved one.
  """
  @spec cadence(map()) :: String.t()
  def cadence(%{interval: interval, time_of_day: time, time_zone: zone, starts_on: start}) do
    time = time |> Time.to_string() |> String.slice(0, 5)

    case interval do
      :daily ->
        gettext("Every day at %{time} (%{zone})", time: time, zone: zone)

      :weekly ->
        gettext("Every week on %{weekday} at %{time} (%{zone})",
          weekday: weekday(Date.day_of_week(start)),
          time: time,
          zone: zone
        )

      :fortnightly ->
        gettext("Every 2 weeks on %{weekday} at %{time} (%{zone}), from %{date}",
          weekday: weekday(Date.day_of_week(start)),
          time: time,
          zone: zone,
          date: Date.to_iso8601(start)
        )

      :monthly ->
        gettext("Every month on day %{day} at %{time} (%{zone})",
          day: start.day,
          time: time,
          zone: zone
        )

      every when is_map_key(@sub_daily_hours, every) ->
        gettext("Every %{hours} hours from %{time} (%{zone})",
          hours: Map.fetch!(@sub_daily_hours, every),
          time: time,
          zone: zone
        )

      %UnknownAtom{value: value} ->
        gettext("An interval this release doesn't know (%{value})", value: value)
    end
  end

  @doc """
  How long until `at`: "in 3 hours", or "due now" for a window in the past
  (one that is due and waiting, a queued resume ahead of it). Messages that
  use it take the whole phrase as `%{when}`.
  """
  @spec until(DateTime.t()) :: String.t()
  def until(%DateTime{} = at) do
    seconds = DateTime.diff(at, DateTime.utc_now(), :second)

    cond do
      seconds <= 0 ->
        gettext("due now")

      seconds < 3600 ->
        minutes = max(div(seconds, 60), 1)

        gettext("in %{duration}",
          duration: ngettext("%{count} minute", "%{count} minutes", minutes, count: minutes)
        )

      seconds < 86_400 ->
        hours = div(seconds, 3600)

        gettext("in %{duration}",
          duration: ngettext("%{count} hour", "%{count} hours", hours, count: hours)
        )

      true ->
        days = div(seconds, 86_400)

        gettext("in %{duration}",
          duration: ngettext("%{count} day", "%{count} days", days, count: days)
        )
    end
  end

  @doc "What a schedule's last window did, or nil before its first."
  @spec outcome_label(map()) :: String.t() | nil
  def outcome_label(%{last_outcome: :started}), do: gettext("Last window: started")

  def outcome_label(%{last_outcome: :queued}),
    do: gettext("Last window: queued behind another backup")

  def outcome_label(%{last_outcome: :folded}),
    do: gettext("Last window: joined a queued backup")

  # A deferred window waits either behind a queued backup of another kind
  # (#2540) or for a node that can run backups (the one that checked lacked
  # pg_dump, pg_restore or a database URL).
  def outcome_label(%{last_outcome: :deferred, last_error: "queue_busy" <> _}),
    do:
      gettext("Waiting: another kind of backup is queued; this one starts once the queue clears.")

  def outcome_label(%{last_outcome: :deferred, last_error: error})
      when error in ["no_pg_dump", "no_pg_restore", "no_database_url"],
      do:
        gettext(
          "Waiting: the server that checked can't run backups (%{reason}); another server can take it.",
          reason: error
        )

  def outcome_label(%{last_outcome: :deferred}),
    do: gettext("Waiting: this window is asked for again each minute.")

  def outcome_label(%{last_outcome: :refused, last_error: error}),
    do: gettext("Last window refused: %{reason}", reason: error || "—")

  def outcome_label(_other), do: nil

  @doc "A component's alarm threshold and where it comes from (`Backups.status/0`)."
  @spec threshold_label(map()) :: String.t()
  def threshold_label(%{stale_after_hours: hours, stale_source: {:schedule, _id}}) do
    ngettext(
      "Alarm after %{count} hour without a good backup (its schedule)",
      "Alarm after %{count} hours without a good backup (its schedule)",
      hours,
      count: hours
    )
  end

  def threshold_label(%{stale_after_hours: hours, stale_source: {:cron, var}}) do
    ngettext(
      "Alarm after %{count} hour without a good backup (%{var}; host cron backs it up too)",
      "Alarm after %{count} hours without a good backup (%{var}; host cron backs it up too)",
      hours,
      count: hours,
      var: var
    )
  end

  def threshold_label(%{stale_after_hours: hours, stale_source: {:env, var}}) do
    ngettext(
      "Alarm after %{count} hour without a good backup (%{var})",
      "Alarm after %{count} hours without a good backup (%{var})",
      hours,
      count: hours,
      var: var
    )
  end

  # Suggestions for the Schedule form's time zone box, which takes any zone
  # the database knows (`Schedule.Validations.KnownZone` decides).
  @common_zones ~w(
    Etc/UTC Europe/London Europe/Dublin Europe/Lisbon Europe/Paris Europe/Berlin
    Europe/Madrid Europe/Rome Europe/Amsterdam Europe/Stockholm Europe/Warsaw
    Europe/Athens Europe/Helsinki Europe/Istanbul Europe/Moscow Africa/Lagos
    Africa/Johannesburg Africa/Cairo Asia/Dubai Asia/Kolkata Asia/Bangkok
    Asia/Singapore Asia/Shanghai Asia/Tokyo Asia/Seoul Australia/Sydney
    Pacific/Auckland America/Sao_Paulo America/Mexico_City America/New_York
    America/Chicago America/Denver America/Los_Angeles America/Anchorage
    Pacific/Honolulu
  )

  @doc """
  The time zones the Schedule form suggests: about thirty common ones, plus
  the deployment's default and `current` (the schedule's own), de-duplicated.
  """
  @spec time_zone_suggestions(String.t() | nil) :: [String.t()]
  def time_zone_suggestions(current \\ nil) do
    [KilnCMS.Events.default_time_zone(), current | @common_zones]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  attr :run_id, :string, required: true

  attr :offers, :list,
    required: true,
    doc:
      "`[%{kind, files: [%{name, size}], sidecar, parts?, incomplete?}]`, one per artifact with a file to offer"

  @doc """
  A History row's Download menu (part of #2225): each local file of the run
  that is here and not pruned, with its size, and each artifact's checksum
  file. One button per file; the click asks the page for a one-minute link
  (`KilnCMSWeb.BackupLive`'s `"download"` event), never a URL rendered here.
  """
  def download_menu(assigns) do
    ~H"""
    <details
      id={"download-#{@run_id}"}
      data-role="download"
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group relative"
    >
      <summary class="btn btn-sm btn-default cursor-pointer list-none">
        <.icon name="hero-arrow-down-tray" class="mr-1 size-4" />
        {gettext("Download")}
        <.icon
          name="hero-chevron-down-mini"
          class="ml-1 size-4 transition-transform group-open:rotate-180"
        />
      </summary>
      <div class="mt-2 w-full space-y-3 rounded-md border border-base-content/10 p-3 text-xs sm:w-96">
        <p class="font-medium">{gettext("Download a file of this backup")}</p>
        <div
          :for={offer <- @offers}
          data-role="download-artifact"
          data-kind={offer.kind}
          class="space-y-1"
        >
          <p class="flex flex-wrap items-center gap-2 text-base-content/70">
            <span>{component_label(offer.kind)}</span>
            <span
              :if={offer.incomplete?}
              data-role="download-incomplete"
              class="rounded bg-warning/15 px-1.5 py-0.5 text-[10px] font-semibold uppercase text-warning-ink"
            >
              {gettext("Incomplete set")}
            </span>
          </p>
          <div role="list" class="space-y-1">
            <div :for={file <- offer.files} role="listitem">
              <button
                type="button"
                phx-click="download"
                phx-value-id={@run_id}
                phx-value-file={file.name}
                data-role="download-file"
                data-file={file.name}
                class="link inline-flex items-center gap-1 text-left font-mono text-primary-ink"
              >
                <.icon name="hero-arrow-down-tray-mini" class="size-3.5 shrink-0" />
                {gettext("%{name} (%{size})", name: file.name, size: file.size)}
              </button>
            </div>
            <div role="listitem">
              <button
                type="button"
                phx-click="download"
                phx-value-id={@run_id}
                phx-value-file={offer.sidecar}
                data-role="download-file"
                data-file={offer.sidecar}
                class="link inline-flex items-center gap-1 text-left font-mono text-primary-ink"
              >
                <.icon name="hero-check-badge-mini" class="size-3.5 shrink-0" />
                {gettext("Checksum file")} · {offer.sidecar}
              </button>
            </div>
          </div>
          <p :if={offer.parts?} class="text-base-content/70">
            {gettext("Parts download one at a time; at most 10 downloads a minute.")}
          </p>
        </div>
      </div>
    </details>
    """
  end
end
