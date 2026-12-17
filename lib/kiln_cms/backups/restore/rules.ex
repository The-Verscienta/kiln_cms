defmodule KilnCMS.Backups.Restore.Rules do
  @moduledoc """
  Every decision the restore preflight makes (part of #2226). Pure: facts in,
  checks out. Nothing here reads a database, file or clock, or runs a command.

  ## Sections

    * `:backup`: the files, their checksums and the archive. This is the only
      section that says anything about the backup.
    * `:runbook`: what `scripts/restore.sh` needs on this host.
    * `:in_app`: what restoring in the app would need. It isn't available,
      and this section always says so.

  No rule puts a result about the server, its role, versions or extensions,
  or this site's media storage, in `:backup`. So neither of the other two
  sections can make a good backup look bad.

  ## Results

  `:ok`, `:warn`, `:block` or `:unknown`. Unknown means the check couldn't
  be made, and never counts as ok. `section/1` turns a section's checks into
  `:blocked`, `:incomplete` (nothing blocks, but something is unknown, or
  nothing was checked) or `:no_blockers_found`. None of these means a
  restore will work.

  ## What a check can say

  `detail` is fixed text for its `code`. `values` holds only migration
  versions, checked extension names and, for an encrypted file, the key ids
  its run records (`sha256:<hex>`, never a key). `file` holds only a name
  `KilnCMS.Backups.Artifact` parses. Nothing read from a backup or an error
  is copied.

  ## Encrypted backups (#3824)

  An encrypted component is checked only with a key (`--identity-file`, or
  the configured key in key mode; `KilnCMS.Backups.Restore.Key`). Without
  one it blocks as `:encrypted`, as before, and so does a configured key
  that can't be read (`:key_unreadable`). With one, a file that doesn't
  decrypt in full blocks, and says why: the wrong key (`:wrong_key`, with the
  key ids it needs), a damaged header (`:header_damaged`), either
  (`:wrong_key_or_damaged`, when no key ids were recorded), or a damaged or
  truncated file (`:encrypted_damaged`). So does a key on a node that can't
  decrypt (`:no_ml_kem`): it is never skipped here.
  """

  alias KilnCMS.Backups.Artifact
  alias KilnCMS.Backups.Restore.Migrations

  @max_values 20
  # The oldest PostgreSQL Kiln supports (`KilnCMS.Repo.min_pg_version/0`).
  @min_server 16
  @verify_checks [:name, :present, :sha256, :set_sha256, :sidecar, :pg_restore, :decrypt]

  @type section :: :backup | :runbook | :in_app
  @type result :: :ok | :warn | :block | :unknown
  @type verdict :: :blocked | :incomplete | :no_blockers_found
  @type component :: :db | :media

  @type check :: %{
          id: atom(),
          section: section(),
          component: component() | nil,
          file: String.t() | nil,
          result: result(),
          known: boolean(),
          code: atom(),
          detail: String.t(),
          values: [integer() | String.t()],
          count: non_neg_integer() | nil
        }

  @text %{
    # The set
    set_found: "the backup's files were identified",
    unsafe_stamp: "the stamp isn't a real backup stamp",
    unsafe_name: "a recorded file name isn't one of this backup's; nothing was read under it",
    in_progress: "this backup is still being written, or left unfinished work behind",
    no_artifacts: "the run records no files for this backup",
    ambiguous: "more than one set of files fits this component, so none was chosen",
    parts_incomplete: "a data file or part is missing, so the component isn't complete",
    run_and_files_disagree:
      "this backup directory holds a file of this backup that its run doesn't record; the " <>
        "run and the files disagree",
    set_aside: "a file of this backup was set aside because its content changed",
    unexpected_file: "a file of this stamp has a name this release doesn't know",
    component_missing: "this component was asked for, and the backup doesn't have it",
    encrypted:
      "this component is encrypted (age), and no key was given, so it wasn't decrypted: pass " <>
        "--identity-file <key file> (or run with BACKUP_ENCRYPTION_KEY set) to check it. To " <>
        "restore, decrypt each file first with age -d -i <key file> -o <its name without " <>
        ".age> <file>, then restore the decrypted files with scripts/restore.sh",
    key_unreadable:
      "this component is encrypted (age), and the configured key (BACKUP_ENCRYPTION_KEY) " <>
        "couldn't be read now, so it wasn't decrypted; pass --identity-file <key file>",
    # The run
    recorded: "the backup's run was read",
    not_recorded:
      "no run is recorded for this stamp (normal for a pre-migrate backup); the sidecars are " <>
        "the only checksums",
    run_not_read:
      "the run couldn't be read, so whether it disagrees with these files isn't known",
    run_succeeded: "the run succeeded",
    run_not_succeeded: "the run didn't succeed, so in-app use is blocked",
    run_failed_component_verified: "run failed, but this component verified",
    run_failed: "the run didn't succeed; this component's own checks say whether it can be used",
    same_directory: "the run doesn't name another backup directory",
    other_directory:
      "the run was recorded in another backup directory; the files checked are the ones in " <>
        "this backup directory",
    directory_not_known:
      "this backup directory's id couldn't be read, so whether the run was recorded in it " <>
        "isn't known",
    not_in_progress: "the backup lock doesn't hold this backup",
    lock_not_read: "the backup lock couldn't be read, so a backup may still be writing this set",
    # Files
    checksum_matches: "matches the expected checksum",
    checksum_changed: "doesn't match the expected checksum",
    no_checksum: "there is no checksum to compare this file with",
    sidecar_matches: "the sidecar lists the recorded checksums",
    sidecar_missing: "the checksum sidecar is missing",
    sidecar_malformed: "the checksum sidecar can't be read as one",
    sidecar_mismatch: "the checksum sidecar doesn't match this component's files",
    file_missing: "the file isn't in this backup directory",
    file_not_here:
      "the file isn't in this backup directory (pruned, or kept only off-site); no copy was fetched",
    not_regular: "it isn't a regular file",
    file_unreadable: "the file couldn't be read",
    directory_unreadable: "the backup directory couldn't be listed",
    unexpected_result: "the file check gave a result this release doesn't know",
    files_unchanged:
      "no change was seen between the first and last read; this isn't atomic and can become " <>
        "out of date",
    files_changed: "a file changed while it was being checked",
    files_not_compared: "whether a file changed during the checks couldn't be told",
    # The archive
    archive_lists: "pg_restore lists the archive",
    archive_unreadable: "pg_restore can't list the archive",
    archive_not_listed:
      "the archive couldn't be listed within the limits, or with this pg_restore",
    archive_encrypted: "the dump is encrypted, so pg_restore can't list it without the key",
    # Decryption
    decrypted: "decrypts with the key given: every chunk authenticated",
    wrong_key: "isn't encrypted to the key given; it needs one of these keys",
    header_damaged:
      "is encrypted to the key given, but its header doesn't open with it: the header is damaged",
    wrong_key_or_damaged:
      "doesn't open with the key given: the wrong key, or a damaged header (no key ids were " <>
        "recorded to tell which)",
    encrypted_damaged: "doesn't decrypt: the file is damaged or truncated",
    no_ml_kem:
      "a key was given, but this node's crypto library has no ML-KEM-768, so it can't decrypt " <>
        "(it needs OTP built against OpenSSL 3.5 or later)",
    archive_custom: "the archive is in custom format",
    archive_format: "the archive isn't known to be in custom format",
    archive_not_read: "the archive's contents list couldn't be read",
    migrations_read: "the archive's migration versions were read",
    migrations_not_read: "the archive's migration versions couldn't be read in full",
    # pg_restore and versions
    tool_found: "pg_restore was found",
    pg_restore_missing: "pg_restore isn't installed here",
    pg_restore_too_old: "this pg_restore is older than 12, so it wasn't asked to read anything",
    pg_restore_version_unknown:
      "pg_restore's version couldn't be read, so it wasn't asked to read anything",
    pair_not_proved:
      "whether this pg_restore and the server it restores to work together isn't proved",
    server_older: "the app's server is older than the one the dump came from",
    server_unsupported: "the app's server is older than PostgreSQL 16, the oldest Kiln supports",
    server_not_older: "the app's server isn't older than the one the dump came from",
    versions_not_known: "the app's server version or the dump's isn't known",
    # Migrations
    migrations_newer: "the dump has migrations newer than this release's newest",
    no_newer: "the dump has no migration newer than this release's newest",
    migrations_unknown:
      "the dump has migrations this release doesn't have, though they aren't newer (a removed " <>
        "plugin, for example)",
    no_unknown: "every other migration in the dump is one this release has",
    migrations_pending: "migrations of this release that the dump doesn't have",
    migrations_not_compared: "the dump's migrations couldn't be compared with this release's",
    live_same: "the live database has the same migrations as the dump",
    live_differs: "migrations in only one of the dump and the live database",
    live_not_read: "the live database's migrations couldn't be read",
    # The server
    extension_missing: "the app's server doesn't offer an extension the dump needs",
    extensions_not_proved:
      "the app's server offers the extensions the dump needs; the right to create them isn't proved",
    no_extensions: "the dump creates no extension",
    extensions_not_known: "the dump's extensions or the server's couldn't be read",
    right_present: "the app's database role has this right",
    right_not_proved:
      "not proved for a future restore: the app's role doesn't have this right, and a restore " <>
        "could use another role",
    role_not_read: "the app's database role couldn't be read",
    database_is_primary: "the app's database isn't a replica",
    database_is_replica: "the app's database is a replica, which can't be written",
    replica_not_read: "whether the app's database is a replica couldn't be read",
    # Media
    media_layout_fact: "this site's media storage, as a fact; it says nothing about the archive",
    media_layout_unknown: "this site's media storage isn't known",
    # Host tools, and what is always said
    tar_found: "tar was found",
    tar_missing: "tar isn't installed here",
    checksum_tool_found: "a SHA-256 tool was found",
    checksum_tool_missing: "neither sha256sum nor shasum is installed here",
    target_not_checked: "where restore.sh would restore to isn't checked",
    not_checked:
      "not checked. Restore with the SECRET_KEY_BASE the backup was taken under: without it, " <>
        "the keys stored in the database can't be decrypted. Keep it with your backups",
    in_app_unavailable: "in-app restore isn't available in this release; use scripts/restore.sh"
  }

  @doc "The fixed text of `code`. Raises for a code that has none."
  @spec describe(atom()) :: String.t()
  def describe(code), do: Map.fetch!(@text, code)

  @doc """
  One check. Options: `:component`, `:file`, `:values` (the first 20 are
  kept) and `:count` (default: how many values there were).
  """
  @spec check(section(), atom(), result(), atom(), keyword()) :: check()
  def check(section, id, result, code, opts \\ [])
      when section in [:backup, :runbook, :in_app] and result in [:ok, :warn, :block, :unknown] do
    values = Keyword.get(opts, :values, [])

    %{
      id: id,
      section: section,
      component: Keyword.get(opts, :component),
      file: opts |> Keyword.get(:file) |> file_name(),
      result: result,
      known: result != :unknown,
      code: code,
      detail: describe(code),
      values: Enum.take(values, @max_values),
      count: Keyword.get(opts, :count, if(values != [], do: length(values)))
    }
  end

  # Only a name this module's owner can parse is ever shown.
  defp file_name(name) when is_binary(name) do
    if match?({:ok, _}, Artifact.parse_file(name)) or
         match?({:ok, _}, Artifact.parse_sidecar_name(name)),
       do: name
  end

  defp file_name(_none), do: nil

  @doc "What a section's checks add up to."
  @spec section([check()]) :: verdict()
  def section(checks) do
    results = Enum.map(checks, & &1.result)

    cond do
      :block in results -> :blocked
      checks == [] or :unknown in results -> :incomplete
      true -> :no_blockers_found
    end
  end

  ## The set and its run

  @doc """
  The components to check, and a block for each one asked for that the set
  doesn't have. With no request (`nil`), that is whatever the set has.
  """
  @spec components([component()] | nil, [component()]) :: {[component()], [check()]}
  def components(nil, kinds), do: {kinds, []}

  def components(requested, kinds) do
    {found, missing} = Enum.split_with(requested, &(&1 in kinds))
    {found, for(kind <- missing, do: refused(kind, :component_missing))}
  end

  @doc "A set, or one component of it, that can't be checked (`Set`'s refusals)."
  @spec refused(component() | nil, atom()) :: check()
  def refused(component, code), do: check(:backup, :set, :block, code, component: component)

  @doc """
  The run. `verified` says which components passed every check made now. It
  is never the run's own stored flag, which isn't read here.
  """
  @spec run({:ok, map() | nil} | {:error, atom()}, %{optional(component()) => boolean()}) ::
          [check()]
  def run({:ok, nil}, _verified), do: [check(:backup, :run_record, :ok, :not_recorded)]
  def run({:error, _code}, _verified), do: [check(:backup, :run_record, :unknown, :run_not_read)]

  def run({:ok, %{status: :succeeded}}, _verified),
    do: [
      check(:backup, :run_record, :ok, :recorded),
      check(:backup, :run_status, :ok, :run_succeeded)
    ]

  # A failed run can hold a whole, good component: that's a warning about the
  # run, not a bad backup.
  def run({:ok, %{status: _not_succeeded}}, verified) do
    components =
      for {component, verified?} <- Enum.sort(verified) do
        code = if verified?, do: :run_failed_component_verified, else: :run_failed
        check(:backup, :run_status, :warn, code, component: component)
      end

    [check(:backup, :run_record, :ok, :recorded)] ++
      components ++ [check(:in_app, :run_status, :block, :run_not_succeeded)]
  end

  @doc """
  Whether the run was recorded in this backup directory. Never a block: the
  files here are checked against the run's own checksums either way. A
  matching id doesn't show which host this is, since directories can be
  shared or cloned.
  """
  @spec directory(:same | :unpinned | :other | :unknown) :: check()
  def directory(same) when same in [:same, :unpinned],
    do: check(:backup, :directory, :ok, :same_directory)

  def directory(:other), do: check(:backup, :directory, :warn, :other_directory)
  def directory(:unknown), do: check(:backup, :directory, :warn, :directory_not_known)

  @doc "Whether the backup lock, as read, holds `stamp`."
  @spec in_progress({:ok, String.t() | nil} | {:error, atom()}, String.t()) :: check()
  def in_progress({:ok, stamp}, stamp), do: check(:backup, :in_progress, :block, :in_progress)
  def in_progress({:ok, _other}, _stamp), do: check(:backup, :in_progress, :ok, :not_in_progress)

  def in_progress({:error, _code}, _stamp),
    do: check(:backup, :in_progress, :unknown, :lock_not_read)

  @doc """
  A block for each encrypted component that isn't decrypted: `code` is
  `:encrypted` when no key was given, `:key_unreadable` when the configured
  key couldn't be read.
  """
  @spec encrypted(%{optional(component()) => boolean()}, :encrypted | :key_unreadable) ::
          [check()]
  def encrypted(components, code \\ :encrypted) when code in [:encrypted, :key_unreadable] do
    for {component, true} <- Enum.sort(components),
        do: check(:backup, :encryption, :block, code, component: component)
  end

  ## Files

  @doc """
  `KilnCMS.Backups.Verify`'s checks, each as a fixed code. `detail` is never
  copied: every check here has its own fixed text.
  """
  @spec verify([map()]) :: [check()]
  def verify(checks), do: Enum.map(checks, &verified/1)

  defp verified(%{check: name, result: result, code: code} = found) do
    {result, code} = verdict(name, result, code)
    id = if name in @verify_checks, do: name, else: :file
    values = if code == :wrong_key, do: Map.get(found, :key_ids, []), else: []
    check(:backup, id, result, code, component: found.kind, file: found.file, values: values)
  end

  defp verdict(name, :ok, _code) when name in [:sha256, :set_sha256], do: {:ok, :checksum_matches}
  defp verdict(:sidecar, :ok, _code), do: {:ok, :sidecar_matches}
  defp verdict(:pg_restore, :ok, _code), do: {:ok, :archive_lists}
  defp verdict(:decrypt, :ok, _code), do: {:ok, :decrypted}
  defp verdict(:pg_restore, :failed, :decrypt_changed), do: {:block, :files_changed}
  defp verdict(:present, :skipped, _code), do: {:block, :file_not_here}
  defp verdict(_name, :failed, :unsafe_name), do: {:block, :unsafe_name}
  defp verdict(_name, :failed, :missing), do: {:block, :file_missing}
  defp verdict(_name, :failed, :not_regular), do: {:block, :not_regular}
  defp verdict(_name, :failed, :unreadable), do: {:block, :file_unreadable}
  defp verdict(_name, :failed, :changed), do: {:block, :checksum_changed}
  defp verdict(_name, :failed, :no_digest), do: {:block, :no_checksum}
  defp verdict(_name, :failed, :sidecar_missing), do: {:block, :sidecar_missing}
  defp verdict(_name, :failed, :sidecar_changed), do: {:block, :sidecar_mismatch}
  defp verdict(_name, :failed, :sidecar_malformed), do: {:block, :sidecar_malformed}
  defp verdict(:pg_restore, :failed, :pg_restore_list), do: {:block, :archive_unreadable}

  # An encrypted file, with a key (#3824). A key this node can't use blocks.
  defp verdict(:decrypt, :failed, :wrong_key), do: {:block, :wrong_key}
  defp verdict(:decrypt, :failed, :header_damaged), do: {:block, :header_damaged}
  defp verdict(:decrypt, :failed, :wrong_key_or_damaged), do: {:block, :wrong_key_or_damaged}
  defp verdict(:decrypt, :failed, :damaged), do: {:block, :encrypted_damaged}
  defp verdict(:decrypt, :failed, :no_ml_kem), do: {:block, :no_ml_kem}
  defp verdict(:decrypt, :failed, :key_unreadable), do: {:block, :key_unreadable}

  # No pg_restore, or one stopped at a limit: that says nothing about the dump.
  defp verdict(:pg_restore, :failed, code)
       when code in [:pg_restore_missing, :pg_restore_stopped],
       do: {:unknown, :archive_not_listed}

  # An encrypted dump (#3824): its digest is checked, its listing needs the key.
  defp verdict(:pg_restore, :skipped, :encrypted), do: {:unknown, :archive_encrypted}
  defp verdict(_name, _result, _code), do: {:unknown, :unexpected_result}

  @doc "Whether the files were the same before the first read and after the last."
  @spec unchanged(:same | :changed | :unknown) :: check()
  def unchanged(:same), do: check(:backup, :file_changes, :ok, :files_unchanged)
  def unchanged(:changed), do: check(:backup, :file_changes, :block, :files_changed)
  def unchanged(:unknown), do: check(:backup, :file_changes, :unknown, :files_not_compared)

  ## The archive

  @doc "The archive's format, from its contents list."
  @spec archive({:ok, %{format: atom()}} | {:error, atom()}) :: [check()]
  def archive({:ok, %{format: :custom}}),
    do: [check(:backup, :archive_format, :ok, :archive_custom, component: :db)]

  def archive({:ok, _other_format}),
    do: [check(:backup, :archive_format, :unknown, :archive_format, component: :db)]

  def archive({:error, _code}),
    do: [check(:backup, :archive_format, :unknown, :archive_not_read, component: :db)]

  @doc """
  The dump's migrations against this release's, and against the live
  database's. Differences only ever block in-app use. A dump whose versions
  can't be read leaves the backup section incomplete.
  """
  @spec migrations(
          {:ok, Migrations.versions()} | {:error, atom()},
          {:ok, Migrations.versions()} | {:error, atom()},
          {:ok, Migrations.versions()} | {:error, atom()}
        ) :: [check()]
  def migrations(dump, release, live),
    do: [dump_read(dump)] ++ against_release(dump, release) ++ [against_live(dump, live)]

  defp dump_read({:ok, _versions}),
    do: check(:backup, :archive_migrations, :ok, :migrations_read, component: :db)

  defp dump_read({:error, _code}),
    do: check(:backup, :archive_migrations, :unknown, :migrations_not_read, component: :db)

  defp against_release({:ok, dump}, {:ok, release}) do
    %{newer: newer, unknown: unknown, pending: pending} = Migrations.compare(dump, release)

    [
      found(:migrations_newer, newer, :migrations_newer, :no_newer),
      found(:migrations_unknown, unknown, :migrations_unknown, :no_unknown),
      check(:in_app, :migrations_pending, :ok, :migrations_pending,
        component: :db,
        values: pending,
        count: length(pending)
      )
    ]
  end

  defp against_release(_dump, _release) do
    for id <- [:migrations_newer, :migrations_unknown],
        do: check(:in_app, id, :unknown, :migrations_not_compared, component: :db)
  end

  defp found(id, [], _code, none), do: check(:in_app, id, :ok, none, component: :db)

  defp found(id, versions, code, _none),
    do: check(:in_app, id, :block, code, component: :db, values: versions)

  # A fact, not proof: a version that is in both can still be unknown here.
  defp against_live({:ok, dump}, {:ok, live}) do
    case dump |> MapSet.symmetric_difference(live) |> Enum.sort() do
      [] ->
        check(:in_app, :migrations_live, :ok, :live_same, component: :db)

      versions ->
        check(:in_app, :migrations_live, :warn, :live_differs, component: :db, values: versions)
    end
  end

  defp against_live(_dump, _live),
    do: check(:in_app, :migrations_live, :unknown, :live_not_read, component: :db)

  ## Tools, versions and the server

  @doc "The `pg_restore` that `restore.sh db` would run."
  @spec tool({:ok, map()} | {:error, atom()}) :: [check()]
  def tool({:ok, _tool}),
    do: [check(:runbook, :pg_restore_tool, :ok, :tool_found, component: :db)]

  def tool({:error, :pg_restore_missing}),
    do: [check(:runbook, :pg_restore_tool, :block, :pg_restore_missing, component: :db)]

  def tool({:error, code}),
    do: [check(:runbook, :pg_restore_tool, :unknown, code, component: :db)]

  @doc "What else `restore.sh` needs: a SHA-256 tool, and `tar` for media."
  @spec host_tools([component()], %{tar: boolean(), sha256: boolean()}) :: [check()]
  def host_tools(components, %{tar: tar?, sha256: sha256?}) do
    media =
      if :media in components,
        do: [needed(:tar, tar?, :tar_found, :tar_missing, :media)],
        else: []

    [needed(:checksum_tool, sha256?, :checksum_tool_found, :checksum_tool_missing, nil) | media]
  end

  defp needed(id, true, found, _missing, component),
    do: check(:runbook, id, :ok, found, component: component)

  defp needed(id, false, _found, missing, component),
    do: check(:runbook, id, :block, missing, component: component)

  @doc """
  The client (`pg_restore`), source (the dump's server) and server versions.
  No pair is ever called compatible: nothing here restores to prove one.
  """
  @spec versions(
          {:ok, pos_integer()} | {:error, atom()},
          {:ok, pos_integer()} | :unknown,
          {:ok, pos_integer()} | {:error, atom()}
        ) :: [check()]
  def versions(_client, source, server) do
    pairs =
      for section <- [:runbook, :in_app],
          do: check(section, :client_server_pair, :unknown, :pair_not_proved, component: :db)

    [server_version(source, server) | pairs]
  end

  defp server_version(_source, {:ok, server}) when server < @min_server,
    do: server_check(:block, :server_unsupported)

  defp server_version({:ok, source}, {:ok, server}) when server < source,
    do: server_check(:block, :server_older)

  defp server_version({:ok, _source}, {:ok, _server}), do: server_check(:ok, :server_not_older)
  defp server_version(_source, _server), do: server_check(:unknown, :versions_not_known)

  defp server_check(result, code),
    do: check(:in_app, :server_version, result, code, component: :db)

  @doc "The dump's extensions against those the app's server offers."
  @spec extensions({:ok, [String.t()]} | :unknown, {:ok, [String.t()]} | {:error, atom()}) ::
          [check()]
  def extensions({:ok, []}, _available), do: [extension_check(:ok, :no_extensions, [])]

  def extensions({:ok, needed}, {:ok, available}) do
    case needed -- available do
      [] -> [extension_check(:unknown, :extensions_not_proved, needed)]
      missing -> [extension_check(:block, :extension_missing, missing)]
    end
  end

  def extensions(_needed, _available),
    do: [extension_check(:unknown, :extensions_not_known, [])]

  defp extension_check(result, code, names),
    do: check(:in_app, :extensions, result, code, component: :db, values: names)

  @doc """
  The app role's rights. One it lacks is "not proved for a future restore",
  never a block: a restore could use another role.
  """
  @spec role({:ok, map()} | {:error, atom()}) :: [check()]
  def role({:ok, %{superuser: superuser?, createdb: createdb?, owner: owner?}}) do
    [
      right(:role_createdb, superuser? or createdb?),
      right(:role_owner, superuser? or owner?)
    ]
  end

  def role({:error, _code}) do
    for id <- [:role_createdb, :role_owner],
        do: check(:in_app, id, :unknown, :role_not_read, component: :db)
  end

  defp right(id, true), do: check(:in_app, id, :ok, :right_present, component: :db)
  defp right(id, false), do: check(:in_app, id, :unknown, :right_not_proved, component: :db)

  @doc "Whether the app's database is a replica."
  @spec replica({:ok, boolean()} | {:error, atom()}) :: [check()]
  def replica({:ok, true}), do: [replica_check(:block, :database_is_replica)]
  def replica({:ok, false}), do: [replica_check(:ok, :database_is_primary)]
  def replica({:error, _code}), do: [replica_check(:unknown, :replica_not_read)]

  defp replica_check(result, code),
    do: check(:in_app, :replica, result, code, component: :db)

  ## Media, and what is always said

  @doc "This site's media storage: a fact that says nothing about the archive."
  @spec media(%{storage: atom(), layout: atom()}) :: [check()]
  def media(%{layout: :unknown}),
    do: [check(:in_app, :media_storage, :unknown, :media_layout_unknown, component: :media)]

  def media(_facts),
    do: [check(:in_app, :media_storage, :ok, :media_layout_fact, component: :media)]

  @doc """
  What every report says: in-app restore isn't available, `restore.sh`'s
  target isn't checked, and, for a database, neither is the key.
  """
  @spec always([component()]) :: [check()]
  def always(components) do
    key =
      if :db in components,
        do: [check(:runbook, :secret_key, :unknown, :not_checked, component: :db)],
        else: []

    [
      check(:in_app, :availability, :block, :in_app_unavailable),
      check(:runbook, :target, :unknown, :target_not_checked)
      | key
    ]
  end
end
