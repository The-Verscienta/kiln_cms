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

# `Env.flag/2` for the boolean and `Env.positive_integer/1` for the counts —
# one shared parser each, see this file's header. The counts used to be a
# hand-rolled `Integer.parse` here and in three other places (#1009). An
# unparseable or non-positive value keeps the default and warns rather than
# being interpreted: `BACKUP_KEEP_DAYS=0` read literally would delete every
# backup it had just taken.
backup_int = fn var, default ->
  case Env.positive_integer(var) do
    {:ok, parsed} -> parsed
    _unset_or_unrecognized -> default
  end
end

backup_opts =
  [
    enabled: Env.flag("BACKUP_ENABLED", true),
    dir: backup_env.("BACKUP_DIR") || "/var/backups/kiln",
    keep_days: backup_int.("BACKUP_KEEP_DAYS", 14),
    stale_after_hours: backup_int.("BACKUP_STALE_AFTER_HOURS", 36)
  ]

# Media archives are written as independent `.partNN.tar.gz` parts (#2218);
# this is the target ceiling on one part's INPUT bytes, in MB. Bounded on both
# sides: 16 MB is below what makes a part worth its sidecar and manifest
# entry, 10240 MB (10 GB) is past what a single request to most off-site
# stores survives. Out of range keeps the default and warns, never clamps.
# Stored in BYTES so tests can use a few KiB.
backup_opts =
  case Env.integer_in("BACKUP_MEDIA_PART_MB", 16, 10_240) do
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
backup_opts =
  case Env.integer_in("BACKUP_LOCK_WAIT_SECONDS", 1, 3600) do
    {:ok, seconds} -> Keyword.put(backup_opts, :lock_wait_ms, seconds * 1000)
    _unset_or_unrecognized -> backup_opts
  end

# Comma-separated globs, matched against the path relative to the media
# directory. Unset (or blank) leaves exclusions off.
backup_opts =
  case backup_env.("BACKUP_MEDIA_EXCLUDE") do
    nil ->
      backup_opts

    raw ->
      globs =
        raw
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      if globs == [], do: backup_opts, else: Keyword.put(backup_opts, :media_exclude, globs)
  end

# Same variable the script uses, so the app path copies off-site too — a
# backup that exists only on the machine being backed up is not a backup of
# that machine.
backup_opts =
  case backup_env.("BACKUP_RCLONE_REMOTE") do
    nil -> backup_opts
    remote -> Keyword.put(backup_opts, :rclone_remote, remote)
  end

# Opt-in pruning of that remote by in-app backups (#2950, ADR 0064): only
# what this backup directory's in-app runs sent there. App-only:
# `scripts/backup.sh` never reads it, so cron never prunes the remote.
backup_opts =
  Keyword.put(backup_opts, :rclone_remote_prune, Env.flag("BACKUP_RCLONE_REMOTE_PRUNE", false))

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
backup_opts =
  Keyword.put(backup_opts, :free_space_check, Env.flag("BACKUP_FREE_SPACE_CHECK", true))

config :kiln_cms, KilnCMS.Backups, backup_opts

# Backups before risky operations (#2228, KilnCMS.Backups.Before). Env only.
# A failed backup blocks the operation unless BACKUP_BEFORE_ALLOW_FAILURE
# names it; an unknown name there refuses the whole value (so nothing is
# overridden), never reads as `all`. Out-of-range counts keep the default
# and warn, never clamp. The timeout is stored in milliseconds so a test can
# use a fraction of a second.
before_opts = [migrate: Env.flag("BACKUP_BEFORE_MIGRATE", true)]

before_opts =
  case Env.integer_in("BACKUP_BEFORE_MIGRATE_REUSE_MINUTES", 0, 1440) do
    {:ok, minutes} -> Keyword.put(before_opts, :migrate_reuse_minutes, minutes)
    _unset_or_unrecognized -> before_opts
  end

before_opts =
  case Env.integer_in("BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES", 1, 1440) do
    {:ok, minutes} -> Keyword.put(before_opts, :migrate_timeout_ms, minutes * 60_000)
    _unset_or_unrecognized -> before_opts
  end

before_opts =
  case Env.list_of(
         "BACKUP_BEFORE_ALLOW_FAILURE",
         KilnCMS.Backups.Before.allow_failure_names()
       ) do
    {:ok, names} ->
      Keyword.put(before_opts, :allow_failure, KilnCMS.Backups.Before.parse_allow_failure(names))

    _unset_or_unrecognized ->
      before_opts
  end

config :kiln_cms, KilnCMS.Backups.Before, before_opts
