defmodule KilnCMS.Backups.Setup do
  @moduledoc """
  Where backup setup stands (part of #2231): the steps the setup page
  (`KilnCMSWeb.BackupSetupLive`) walks through, each `:done`, `:current`,
  `:todo`, `:skipped` or `:recommended`, and whether the Backups tab shows its "Set up
  backups" banner.

  Nothing here is stored: every answer is worked out from what the caller
  read (`KilnCMS.Backups.status/0` above all), so it survives a reload or a
  restart and every platform admin sees the same thing. Pure, but for
  `read_input/3`, the one read: what the setup page and the Overview's
  backup line (#3847) both work from.

  ## The steps

    1. `:schedule` — every expected component (`status.expected`) is backed
       up on a schedule: an in-app one that can fire here (the component's
       `next_at` in `status.components`, which is nil while the scheduler is
       off, backups are unavailable or the schedule is paused), or host cron,
       which backed it up in the last eight days
       (`KilnCMS.Backups.cron_backup_seen/1`). A cron read that failed
       counts as not seen: this page never says "done" on a guess.
    2. `:destination` — an off-site destination: `BACKUP_RCLONE_REMOTE`, or
       an enabled stored one. `:skipped` while the admin chose "Not now"
       (`offsite_later?`) and there is none.
    3. `:test` — a destination passed its Test: `BACKUP_RCLONE_REMOTE` counts
       without one (host cron has always copied there; its Test is on the
       Destinations tab), a stored one by its recorded `last_test_ok`.
       There is no "tested before its last edit" rule. `:skipped` with the
       destination step.
    4. `:encryption` — this node encrypts new backups (#3824): a key or a
       recipient is configured (`KilnCMS.Backups.Crypt.Config.mode/0`).
       Before the first backup, so it is already encrypted. Recommended,
       never required: while off it is `:recommended`, never `:current`,
       and `protected/2` doesn't ask about it, so setup is never held up and
       the Overview never nags about it. The input says only what *this*
       node read; every node needs the same setting, which nothing here
       checks.
    5. `:backup` — every expected component has a good backup (a succeeded
       run with a verified file of it, or an ok manifest: `last_good`).

  The current step is the first one neither done, skipped nor recommended;
  the steps after it that aren't done are `:todo`.

  ## Protected

  `protected/2` is `:yes` only when every step but `:encryption` is done
  (`:local_only` when the off-site steps were skipped) **and** `alarm?/2` is false. `alarm?/2`
  is the one predicate behind the Backups tab's red headline too: a
  component stale or failed (`status.stale?`, `status.failed?`), an
  off-site alarm (`offsite_alarm?`, the caller's
  `KilnCMSWeb.BackupComponents.offsite_headline/1`), a destination left
  stale (`status.destinations_stale`) or retention skipped or stopped
  (`status.retention`). So the page never says "protected" while the
  Backups tab alarms.

  ## The banner

  `banner?/2`: backups are configured here, there is no enabled schedule,
  and no component has a good backup from the last eight days (host cron's
  included). Unreadable schedules show no banner.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Destination

  @steps [:schedule, :destination, :test, :encryption, :backup]

  @recent_days 8

  @type key :: :schedule | :destination | :test | :encryption | :backup
  @type state :: :done | :current | :todo | :skipped | :recommended
  @type step :: %{key: key(), state: state(), reason: term()}

  @typedoc """
  What `steps/1` works from:

    * `status` — `KilnCMS.Backups.status/0`;
    * `cron` — `%{component => {:ok, boolean} | {:error, term}}`, whether
      host cron backed each expected component up in the last eight days;
    * `destinations` — the stored destinations, or `:unreadable`;
    * `env_remote?` — whether `BACKUP_RCLONE_REMOTE` is set;
    * `offsite_later?` — the admin chose "Not now" for off-site copies;
    * `offsite_alarm?` — the last backup's off-site outcome raises the alarm;
    * `encryption` — `t:encryption/0`. Optional: absent, encryption counts
      as off, which decides nothing but the `:encryption` step.
  """
  @type input :: %{
          required(:status) => map(),
          required(:cron) => %{optional(atom()) => {:ok, boolean()} | {:error, term()}},
          required(:destinations) => [map()] | :unreadable,
          required(:env_remote?) => boolean(),
          required(:offsite_later?) => boolean(),
          required(:offsite_alarm?) => boolean(),
          optional(:encryption) => encryption()
        }

  @typedoc """
  This node's backup encryption, as `encryption/0` reads it: the mode
  (`KilnCMS.Backups.Crypt.Config.mode/0`), the key ids backups are encrypted
  to (the key's own first in key mode; public fingerprints, never a key),
  and whether this node's `:crypto` offers ML-KEM-768
  (`KilnCMS.Backups.Crypt.available?/0`).
  """
  @type encryption :: %{
          required(:mode) => :off | :key | :recipient,
          required(:key_ids) => [String.t()],
          required(:ml_kem?) => boolean()
        }

  @typedoc """
  What `read_input/3` reads: `status`, `cron`, `destinations`,
  `env_remote?` and `encryption` as in `t:input/0`, and `in_flight`
  (`KilnCMS.Backups.in_flight/0`). The caller adds `offsite_later?` and
  `offsite_alarm?`, which are its own to decide.
  """
  @type read :: %{
          required(:status) => map(),
          required(:cron) => %{optional(atom()) => {:ok, boolean()} | {:error, term()}},
          required(:destinations) => [map()] | :unreadable,
          required(:env_remote?) => boolean(),
          required(:encryption) => encryption(),
          required(:in_flight) => term()
        }

  @doc """
  Reads what `steps/1` works from: `status_reader` (`Backups.status/0`
  unless a test replaces it), whether host cron backed each expected
  component up lately, the stored destinations, read **as `user`** so
  the destination policies decide (a refused read is `:unreadable`, never a
  system-actor read), and `encryption_reader` (`encryption/0` unless a test
  replaces it). Blocking: `Backups.status/0` reads `manifest.json`,
  which may sit on a network mount, so callers run it in a task with a
  timeout.
  """
  @spec read_input(term(), (-> map()), (-> encryption())) :: read()
  def read_input(user, status_reader \\ &Backups.status/0, encryption_reader \\ &encryption/0) do
    status = status_reader.()

    %{
      status: status,
      cron: Map.new(status.expected, &{&1, Backups.cron_backup_seen(&1)}),
      destinations: read_destinations(user),
      env_remote?: Destination.env_destination() != nil,
      encryption: encryption_reader.(),
      in_flight: Backups.in_flight()
    }
  end

  @doc """
  This node's backup encryption (`t:encryption/0`), from what
  `KilnCMS.Backups.Crypt.Config` read at boot. Key ids only: never a key.
  """
  @spec encryption() :: encryption()
  def encryption do
    %{
      mode: Crypt.Config.mode(),
      key_ids: List.wrap(Crypt.Config.key_id()) ++ Crypt.Config.recipient_key_ids(),
      ml_kem?: Crypt.available?()
    }
  end

  defp read_destinations(user) do
    case Backups.list_backup_destinations(actor: user) do
      {:ok, rows} -> Enum.sort_by(rows, &{&1.position, &1.name})
      {:error, _error} -> :unreadable
    end
  end

  @doc "The step keys, in order."
  @spec keys() :: [key()]
  def keys, do: @steps

  @doc "How many days back a backup or a cron run counts as recent."
  @spec recent_days() :: pos_integer()
  def recent_days, do: @recent_days

  @doc """
  The steps, in order, each with its state and a reason (see the
  moduledoc). The reasons:

    * `:schedule` — done: `:scheduled` or `:cron`; otherwise
      `:schedules_unreadable`, `:scheduler_off` (an enabled schedule exists
      but the scheduler is off), `:unavailable` (one exists but backups
      can't run here), `{:partial, components}` (these aren't covered),
      `:cron_unknown` (the cron read failed) or `:none`;
    * `:destination` — done: `:env` or `:stored`; skipped: `:later`;
      otherwise `:unreadable`, `:trust_pending` (an SFTP destination waits
      for its host key), `:disabled` (every stored one is disabled) or
      `:none`;
    * `:test` — done: `:env` or `:passed`; skipped: `:later`; otherwise
      `:no_destination`, `:failed` or `:untested`;
    * `:encryption` — done: `:key` or `:recipient` (the mode); otherwise
      `:recommended`, with `:off`, or `:no_ml_kem` when this node's
      `:crypto` lacks ML-KEM-768 (setting a key here would stop the boot);
    * `:backup` — done: `:verified`; otherwise `:failed`,
      `{:unavailable, reason}` or `:none`.
  """
  @spec steps(input()) :: [step()]
  def steps(input) do
    [
      {:schedule, schedule(input)},
      {:destination, destination(input)},
      {:test, test(input)},
      {:encryption, encryption(input)},
      {:backup, backup(input)}
    ]
    |> number()
  end

  @doc "The current step's key, or nil when every step is done or skipped."
  @spec current([step()]) :: key() | nil
  def current(steps) do
    Enum.find_value(steps, fn %{key: key, state: state} -> state == :current && key end)
  end

  @doc """
  `:yes`, `:local_only` or `:no` (see the moduledoc), from `steps/1`'s
  result and the same input. The `:encryption` step is not asked about.
  """
  @spec protected([step()], input()) :: :yes | :local_only | :no
  def protected(steps, %{status: status, offsite_alarm?: offsite_alarm?}) do
    states =
      for %{key: key, state: state} <- steps, key != :encryption, into: %{}, do: {key, state}

    cond do
      Enum.any?(states, fn {_key, state} -> state not in [:done, :skipped] end) -> :no
      alarm?(status, offsite_alarm?) -> :no
      states.destination == :skipped -> :local_only
      true -> :yes
    end
  end

  @doc """
  Whether `Backups.status/0` raises the backup alarm (see the moduledoc):
  the Backups tab's red headline and `protected/2` both ask this.
  `offsite_alarm?` is whether the caller shows an off-site headline for
  `status.offsite`.
  """
  @spec alarm?(map(), boolean()) :: boolean()
  def alarm?(status, offsite_alarm?) do
    status.stale? or status.failed? or offsite_alarm? or
      Map.get(status, :destinations_stale, []) != [] or
      Map.get(status, :retention, []) != []
  end

  @doc """
  Whether the Backups tab shows "Set up backups" (see the moduledoc).
  """
  @spec banner?(map(), DateTime.t()) :: boolean()
  def banner?(status, now \\ DateTime.utc_now())

  def banner?(%{configured?: true, schedules: schedules} = status, now)
      when is_list(schedules) or schedules == :none do
    not enabled_schedule?(schedules) and not recent_backup?(status, now)
  end

  def banner?(_status, _now), do: false

  defp enabled_schedule?(schedules) when is_list(schedules),
    do: Enum.any?(schedules, & &1.schedule.enabled)

  defp enabled_schedule?(_none), do: false

  defp recent_backup?(%{components: components}, now) do
    since = DateTime.add(now, -@recent_days * 86_400, :second)

    Enum.any?(components, fn
      {_component, %{last_good: %{at: %DateTime{} = at}}} -> DateTime.compare(at, since) != :lt
      _never -> false
    end)
  end

  # `{key, {:done | :skipped | :recommended | :open, reason}}` → steps with
  # the first open one current. `:recommended` is never made current.
  defp number(results) do
    {steps, _seen_current?} =
      Enum.map_reduce(results, false, fn {key, {outcome, reason}}, seen? ->
        case outcome do
          :open when not seen? -> {%{key: key, state: :current, reason: reason}, true}
          :open -> {%{key: key, state: :todo, reason: reason}, seen?}
          other -> {%{key: key, state: other, reason: reason}, seen?}
        end
      end)

    steps
  end

  ## The schedule

  defp schedule(%{status: status, cron: cron}) do
    expected = status.expected

    by_schedule =
      for c <- expected, match?(%DateTime{}, get_in(status.components, [c, :next_at])), do: c

    by_cron = for c <- expected, Map.get(cron, c) == {:ok, true}, do: c
    missing = expected -- (by_schedule ++ by_cron)

    cond do
      missing == [] and by_cron != [] and by_schedule == [] -> {:done, :cron}
      missing == [] -> {:done, :scheduled}
      true -> {:open, schedule_gap(status, cron, missing, by_schedule ++ by_cron)}
    end
  end

  defp schedule_gap(status, cron, missing, covered) do
    cond do
      status.schedules == :unreadable -> :schedules_unreadable
      enabled_schedule?(status.schedules) and not status.scheduler_enabled? -> :scheduler_off
      enabled_schedule?(status.schedules) and not status.available? -> :unavailable
      covered != [] -> {:partial, missing}
      Enum.any?(missing, &match?({:error, _}, Map.get(cron, &1))) -> :cron_unknown
      true -> :none
    end
  end

  ## Off-site

  defp destination(%{env_remote?: true}), do: {:done, :env}

  defp destination(%{destinations: :unreadable, offsite_later?: later?}),
    do: if(later?, do: {:skipped, :later}, else: {:open, :unreadable})

  defp destination(%{destinations: rows, offsite_later?: later?}) do
    cond do
      Enum.any?(rows, & &1.enabled) -> {:done, :stored}
      later? -> {:skipped, :later}
      Enum.any?(rows, &trust_pending?/1) -> {:open, :trust_pending}
      rows != [] -> {:open, :disabled}
      true -> {:open, :none}
    end
  end

  # An SFTP destination is saved disabled until a host key is trusted
  # (#2222).
  defp trust_pending?(%{kind: "sftp", enabled: false} = row), do: is_nil(Map.get(row, :host_key))
  defp trust_pending?(_row), do: false

  defp test(%{env_remote?: true}), do: {:done, :env}

  defp test(input) do
    case destination(input) do
      {:skipped, reason} ->
        {:skipped, reason}

      {:open, _reason} ->
        {:open, :no_destination}

      {:done, :stored} ->
        enabled = Enum.filter(input.destinations, & &1.enabled)

        cond do
          Enum.any?(enabled, &(&1.last_test_ok == true)) -> {:done, :passed}
          Enum.any?(enabled, &(&1.last_test_ok == false)) -> {:open, :failed}
          true -> {:open, :untested}
        end
    end
  end

  ## Encryption

  # Absent (the Overview's hand-built input) is off.
  defp encryption(input) do
    case Map.get(input, :encryption) do
      %{mode: mode} when mode in [:key, :recipient] -> {:done, mode}
      %{ml_kem?: false} -> {:recommended, :no_ml_kem}
      _off -> {:recommended, :off}
    end
  end

  ## The first backup

  defp backup(%{status: status}) do
    cond do
      Enum.all?(status.expected, &get_in(status.components, [&1, :last_good])) ->
        {:done, :verified}

      status.failed? ->
        {:open, :failed}

      not status.available? ->
        {:open, {:unavailable, status.reason}}

      true ->
        {:open, :none}
    end
  end
end
