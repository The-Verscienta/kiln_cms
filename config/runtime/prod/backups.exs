import Config

alias KilnCMS.Config.Env

# A fragment of config/runtime.exs, evaluated by it inside its
# `config_env() == :prod` guard — nothing here applies in dev or test. It sits
# at the position this block always occupied; evaluation ORDER matters, see the
# header of config/runtime.exs before moving anything.

# In-app backups (#484). Every one of these mirrors an environment variable
# `scripts/backup.sh` already reads, and by the same name — the cron path and
# the app path are two front doors to one backup directory, and an operator
# who configured the script should not have to configure this separately.
#
# BACKUP_ENABLED=false turns the in-app path off (the panel then explains
# why) without touching the cron one.

# Blank counts as UNSET, the convention this file already follows for
# DATABASE_SSL_CACERTFILE. `MEDIA_DIR=` is a routine `.env`/compose artifact,
# and reading it as set gave `media_dir: ""` — `File.dir?("")` is false, so
# every in-app backup failed, while `backup.sh`'s `[ -n … ]` correctly
# skipped media and succeeded. `BACKUP_DIR=` was worse: `""` is truthy in
# Elixir, so backups would land in a relative `db/` under the release's cwd.
backup_env = fn var ->
  case System.get_env(var) do
    nil -> nil
    raw -> if String.trim(raw) == "", do: nil, else: raw
  end
end

# Where each value below came from, for the Backups page's Settings tab
# (#2231, `KilnCMS.Backups.Settings`): `:env` (the environment's value was
# used), `:default` (unset or blank) or `:refused` (set, refused with a boot
# warning, so the default stands). Never the raw value. Each variable is read
# ONCE, by the reader whose answer decides both the value and the source: a
# second read would warn twice and add a second `:config_warnings` entry.
source = fn
  {:ok, _value} -> :env
  :unset -> :default
  :unrecognized -> :refused
end

present = fn
  nil -> :default
  _value -> :env
end

# `Env.fetch/1` for the booleans and `Env.positive_integer/1` for the counts —
# one shared parser each, see this file's header — with the answer's value,
# else the default (what `Env.flag/2` does, split so the same answer also
# gives the source). The counts used to be a hand-rolled `Integer.parse` here
# and in three other places (#1009). An unparseable or non-positive value
# keeps the default and warns rather than being interpreted:
# `BACKUP_KEEP_DAYS=0` read literally would delete every backup it had just
# taken.
value_or = fn
  {:ok, value}, _default -> value
  _unset_or_unrecognized, default -> default
end

enabled = Env.fetch("BACKUP_ENABLED")
dir = backup_env.("BACKUP_DIR")
keep_days = Env.positive_integer("BACKUP_KEEP_DAYS")
stale_after_hours = Env.positive_integer("BACKUP_STALE_AFTER_HOURS")

backup_opts =
  [
    enabled: value_or.(enabled, true),
    dir: dir || "/var/backups/kiln",
    keep_days: value_or.(keep_days, 14),
    stale_after_hours: value_or.(stale_after_hours, 36)
  ]

sources = %{
  "BACKUP_ENABLED" => source.(enabled),
  "BACKUP_DIR" => present.(dir),
  "BACKUP_KEEP_DAYS" => source.(keep_days),
  "BACKUP_STALE_AFTER_HOURS" => source.(stale_after_hours)
}

# Media archives are written as independent `.partNN.tar.gz` parts (#2218);
# this is the target ceiling on one part's INPUT bytes, in MB. Bounded on both
# sides: 16 MB is below what makes a part worth its sidecar and manifest
# entry, 10240 MB (10 GB) is past what a single request to most off-site
# stores survives. Out of range keeps the default and warns, never clamps.
# Stored in BYTES so tests can use a few KiB.
media_part_mb = Env.integer_in("BACKUP_MEDIA_PART_MB", 16, 10_240)
sources = Map.put(sources, "BACKUP_MEDIA_PART_MB", source.(media_part_mb))

backup_opts =
  case media_part_mb do
    {:ok, mb} -> Keyword.put(backup_opts, :media_part_bytes, mb * 1_048_576)
    _unset_or_unrecognized -> backup_opts
  end

# How long pg_dump waits for each table lock before giving up (#2844), in
# seconds: a dump that starts behind a migration's or VACUUM FULL's ACCESS
# EXCLUSIVE lock otherwise waits as long as that lock is held. 1 to 3600, kept
# below the backup step's 2-hour job timeout so the lock, not the timeout, is
# the error recorded; no 0, which pg_dump would read as "wait forever". Out of
# range keeps the default (600) and warns, never clamps. Stored in
# milliseconds, what `--lock-wait-timeout` takes.
lock_wait_seconds = Env.integer_in("BACKUP_LOCK_WAIT_SECONDS", 1, 3600)
sources = Map.put(sources, "BACKUP_LOCK_WAIT_SECONDS", source.(lock_wait_seconds))

backup_opts =
  case lock_wait_seconds do
    {:ok, seconds} -> Keyword.put(backup_opts, :lock_wait_ms, seconds * 1000)
    _unset_or_unrecognized -> backup_opts
  end

# Comma-separated globs, matched against the path relative to the media
# directory. Unset (or blank, or only separators) leaves exclusions off, and
# its source is the default.
media_exclude =
  case backup_env.("BACKUP_MEDIA_EXCLUDE") do
    nil ->
      []

    raw ->
      raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
  end

{backup_opts, sources} =
  case media_exclude do
    [] ->
      {backup_opts, Map.put(sources, "BACKUP_MEDIA_EXCLUDE", :default)}

    globs ->
      {Keyword.put(backup_opts, :media_exclude, globs),
       Map.put(sources, "BACKUP_MEDIA_EXCLUDE", :env)}
  end

# Same variable the script uses, so the app path copies off-site too — a
# backup that exists only on the machine being backed up is not a backup of
# that machine.
rclone_remote = backup_env.("BACKUP_RCLONE_REMOTE")
sources = Map.put(sources, "BACKUP_RCLONE_REMOTE", present.(rclone_remote))

backup_opts =
  case rclone_remote do
    nil -> backup_opts
    remote -> Keyword.put(backup_opts, :rclone_remote, remote)
  end

# Opt-in pruning of that remote by in-app backups (#2950, ADR 0064): only
# what this backup directory's in-app runs sent there. App-only:
# `scripts/backup.sh` never reads it, so cron never prunes the remote.
rclone_remote_prune = Env.fetch("BACKUP_RCLONE_REMOTE_PRUNE")
sources = Map.put(sources, "BACKUP_RCLONE_REMOTE_PRUNE", source.(rclone_remote_prune))

backup_opts =
  Keyword.put(backup_opts, :rclone_remote_prune, value_or.(rclone_remote_prune, false))

# Escape hatch for a connection `KilnCMS.Backups.database_url/0` can't
# derive — a unix-socket repo, or one whose `DATABASE_URL` reaches the
# database through something `pg_dump` can't use. Ordinary deployments never
# set it: `DATABASE_URL` is already the first thing consulted.
backup_opts =
  case backup_env.("BACKUP_DATABASE_URL") do
    nil -> backup_opts
    url -> Keyword.put(backup_opts, :database_url, url)
  end

# Unset on an S3 deployment, deliberately — the bucket is backed up
# provider-side, and tarring the wrong directory yields an archive that
# looks like a media backup and restores nothing.
#
# Defaults to KILN_MEDIA_ROOT (#1529) — the directory the Local adapter
# actually writes to once that is set — so a volume-backed deployment backs
# its media up without stating the path twice. `MediaRoot.fetch/0` is already
# `:unset` under S3, keeping the rule above.
media_root =
  case KilnCMS.Config.MediaRoot.fetch() do
    {:ok, root} -> root
    _unset_or_unusable -> nil
  end

backup_opts =
  case backup_env.("MEDIA_DIR") || media_root do
    nil -> backup_opts
    media_dir -> Keyword.put(backup_opts, :media_dir, media_dir)
  end

# Directories a Local backup destination may write under (#2220), comma
# separated, each absolute. Unset (or blank) means Local destinations are not
# offered. One unusable entry (relative, or with a `..`) drops the whole list
# with a warning rather than keeping the rest: a typo must not change where a
# database dump may be written.
backup_opts =
  case backup_env.("BACKUP_LOCAL_DESTINATION_ROOTS") do
    nil ->
      backup_opts

    raw ->
      case KilnCMS.Backups.Destination.Local.parse_roots(raw) do
        {:ok, roots} ->
          Keyword.put(backup_opts, :local_destination_roots, roots)

        :error ->
          Env.record_unusable(
            "BACKUP_LOCAL_DESTINATION_ROOTS",
            raw,
            "comma-separated absolute directories, none containing .."
          )

          backup_opts
      end
  end

# The free-space check before a backup writes its dump or its media (#2423).
# On by default; off for a library the estimate refuses although it fits
# (its input size is an upper bound). `scripts/backup.sh` reads the same
# variable. An unrecognized value keeps it on and warns.
free_space_check = Env.fetch("BACKUP_FREE_SPACE_CHECK")
sources = Map.put(sources, "BACKUP_FREE_SPACE_CHECK", source.(free_space_check))

backup_opts =
  backup_opts
  |> Keyword.put(:free_space_check, value_or.(free_space_check, true))
  |> Keyword.put(:sources, sources)

config :kiln_cms, KilnCMS.Backups, backup_opts

# Backups before risky operations (#2228, KilnCMS.Backups.Before). Env only.
# A failed backup blocks the operation unless BACKUP_BEFORE_ALLOW_FAILURE
# names it; an unknown name there refuses the whole value (so nothing is
# overridden), never reads as `all`. Out-of-range counts keep the default
# and warn, never clamp. The timeout is stored in milliseconds so a test can
# use a fraction of a second. Each variable is read once, and its source
# goes beside the values, as above.
migrate = Env.fetch("BACKUP_BEFORE_MIGRATE")
reuse_minutes = Env.integer_in("BACKUP_BEFORE_MIGRATE_REUSE_MINUTES", 0, 1440)
timeout_minutes = Env.integer_in("BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES", 1, 1440)

# The editor operations (#2228 part 3): Empty trash and deleting a form that
# has submissions. Each backs up first unless its own variable is false.
empty_trash = Env.fetch("BACKUP_BEFORE_EMPTY_TRASH")
empty_trash_reuse = Env.integer_in("BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES", 0, 1440)
delete_form = Env.fetch("BACKUP_BEFORE_DELETE_FORM")
delete_form_reuse = Env.integer_in("BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES", 0, 1440)

allow_failure =
  Env.list_of("BACKUP_BEFORE_ALLOW_FAILURE", KilnCMS.Backups.Before.allow_failure_names())

before_opts = [
  migrate: value_or.(migrate, true),
  empty_trash: value_or.(empty_trash, true),
  delete_form: value_or.(delete_form, true)
]

before_opts =
  Enum.reduce(
    [empty_trash_reuse_minutes: empty_trash_reuse, delete_form_reuse_minutes: delete_form_reuse],
    before_opts,
    fn
      {key, {:ok, minutes}}, opts -> Keyword.put(opts, key, minutes)
      {_key, _unset_or_unrecognized}, opts -> opts
    end
  )

before_opts =
  case reuse_minutes do
    {:ok, minutes} -> Keyword.put(before_opts, :migrate_reuse_minutes, minutes)
    _unset_or_unrecognized -> before_opts
  end

before_opts =
  case timeout_minutes do
    {:ok, minutes} -> Keyword.put(before_opts, :migrate_timeout_ms, minutes * 60_000)
    _unset_or_unrecognized -> before_opts
  end

before_opts =
  case allow_failure do
    {:ok, names} ->
      Keyword.put(before_opts, :allow_failure, KilnCMS.Backups.Before.parse_allow_failure(names))

    _unset_or_unrecognized ->
      before_opts
  end

before_opts =
  Keyword.put(before_opts, :sources, %{
    "BACKUP_BEFORE_MIGRATE" => source.(migrate),
    "BACKUP_BEFORE_MIGRATE_REUSE_MINUTES" => source.(reuse_minutes),
    "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES" => source.(timeout_minutes),
    "BACKUP_BEFORE_ALLOW_FAILURE" => source.(allow_failure),
    "BACKUP_BEFORE_EMPTY_TRASH" => source.(empty_trash),
    "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES" => source.(empty_trash_reuse),
    "BACKUP_BEFORE_DELETE_FORM" => source.(delete_form),
    "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES" => source.(delete_form_reuse)
  })

config :kiln_cms, KilnCMS.Backups.Before, before_opts

# Encryption of backup artifacts in the age format (#2224, #3824, ADR 0112).
# Applied to every new backup when set: the dump, the media parts and the
# pre-migrate dump are written as age files to these recipients.
# BACKUP_ENCRYPTION_RECIPIENT / _FILE (age1pq1… recipients: encrypt only) and
# BACKUP_ENCRYPTION_KEY / _FILE (an AGE-SECRET-KEY-PQ-1… identity: encrypt,
# verify and restore). Read once here, by `KilnCMS.Backups.Crypt.Config`.
#
# Unlike every reader above, a value it can't use stops the boot rather than
# keeping a default and warning: the default is "not encrypted", so falling
# back would write plaintext for an operator who asked for encryption. Never
# routed through `KilnCMS.Config.Env`, whose warnings carry the raw value; the
# error here names the variable and never repeats a key.
case KilnCMS.Backups.Crypt.Config.read(backup_env, KilnCMS.Crypto.Capabilities.report()) do
  {:ok, crypt_opts} -> config :kiln_cms, KilnCMS.Backups.Crypt, crypt_opts
  {:error, message} -> raise message
end
