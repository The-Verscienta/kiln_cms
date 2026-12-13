defmodule KilnCMS.Backups.Settings do
  @moduledoc """
  The backup settings the Settings tab shows (`KilnCMSWeb.BackupSettingsLive`,
  part of #2231): each one's value as this node runs with it, and where that
  value came from.

  ## Sources

  `config/runtime/prod/backups.exs` records, beside each value it reads, a
  `sources:` map from the variable's name to one of:

    * `:env`: the environment set a value, and it was used;
    * `:default`: the variable is unset or blank, so the value comes from
      elsewhere: the default, or another config file (a project's
      `config/prod.exs`, say). So `:default` means "not from the
      environment", not "equal to the default";
    * `:refused`: the variable was set to something the reader refused, so
      the default stands (the boot warned about it).

  The map is under `KilnCMS.Backups`, the eight `BACKUP_BEFORE_*`
  variables' under `KilnCMS.Backups.Before`, and the two encryption
  variables' under `KilnCMS.Backups.Crypt` (#2224), beside their values. An
  encryption source is never `:refused`: a value that can't be used stops
  the boot instead (`KilnCMS.Backups.Crypt.Config`). Dev and
  test configure no environment reader, so every source there reads
  `:default` (`config/config.exs` sets `sources: %{}`).

  ## What is never here

  A refused value's raw text: only that it was refused. The boot's warnings
  (`:config_warnings`) carry the raw text and are not read here.
  `BACKUP_RCLONE_REMOTE` is only "set" or "not set" (a remote can carry
  credentials), and `BACKUP_DATABASE_URL` has no row at all. The encryption
  rows (`BACKUP_ENCRYPTION_RECIPIENT`, `BACKUP_ENCRYPTION_KEY`, each standing
  for its `_FILE` twin too) carry only the key ids, public fingerprints
  (`KilnCMS.Backups.Crypt.key_id/1`), never a key. `BACKUP_DIR`
  and the `BACKUP_MEDIA_EXCLUDE` globs are paths on this server; the page
  decides whether to show them.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, Preflight}
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig

  @type source :: :env | :default | :refused

  @typedoc """
  One setting. `value` is typed by `kind`:

    * `:flag`: a boolean;
    * `:path`: the directory, a string;
    * `:days`, `:hours`, `:mb`, `:seconds`, `:minutes`: an integer in that unit;
    * `:globs`: a list of glob strings, `[]` for none;
    * `:operations`: a list of operation names, `[]` for none;
    * `:presence`: whether the variable is set, a boolean;
    * `:encryption`: the key ids configured through the variable (or its
      `_FILE` twin), `[]` for not set.
  """
  @type kind ::
          :flag
          | :path
          | :days
          | :hours
          | :mb
          | :seconds
          | :minutes
          | :globs
          | :operations
          | :presence
          | :encryption

  @type row :: %{
          var: String.t(),
          kind: kind(),
          value: term(),
          source: source()
        }

  @doc "Every row, in the order the Settings tab shows them."
  @spec rows() :: [row()]
  def rows do
    [
      row("BACKUP_ENABLED", :flag, Backups.enabled?()),
      row("BACKUP_DIR", :path, Backups.dir()),
      row("BACKUP_KEEP_DAYS", :days, Backups.keep_days()),
      row("BACKUP_STALE_AFTER_HOURS", :hours, Backups.stale_after_hours()),
      row("BACKUP_MEDIA_PART_MB", :mb, div(Backups.media_part_bytes(), 1_048_576)),
      row("BACKUP_MEDIA_EXCLUDE", :globs, Backups.media_exclude()),
      row("BACKUP_LOCK_WAIT_SECONDS", :seconds, div(Backups.lock_wait_ms(), 1000)),
      row("BACKUP_FREE_SPACE_CHECK", :flag, Preflight.enabled?()),
      row("BACKUP_RCLONE_REMOTE", :presence, not is_nil(Backups.rclone_remote())),
      row("BACKUP_RCLONE_REMOTE_PRUNE", :flag, Backups.rclone_remote_prune?()),
      row("BACKUP_BEFORE_MIGRATE", :flag, Before.migrate?()),
      row("BACKUP_BEFORE_MIGRATE_REUSE_MINUTES", :minutes, Before.migrate_reuse_minutes()),
      row(
        "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES",
        :minutes,
        div(Before.migrate_timeout_ms(), 60_000)
      ),
      row("BACKUP_BEFORE_EMPTY_TRASH", :flag, Before.editor_operation?(:empty_trash)),
      row(
        "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES",
        :minutes,
        Before.reuse_minutes(:empty_trash)
      ),
      row("BACKUP_BEFORE_DELETE_FORM", :flag, Before.editor_operation?(:delete_form)),
      row(
        "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES",
        :minutes,
        Before.reuse_minutes(:delete_form)
      ),
      row(
        "BACKUP_BEFORE_ALLOW_FAILURE",
        :operations,
        Enum.map(Before.allow_failure(), &Atom.to_string/1)
      ),
      row("BACKUP_ENCRYPTION_KEY", :encryption, List.wrap(CryptConfig.key_id())),
      row("BACKUP_ENCRYPTION_RECIPIENT", :encryption, CryptConfig.recipient_key_ids())
    ]
  end

  @doc """
  Where `var`'s value came from (see the moduledoc). Anything the sources
  map doesn't say, or says in a form this release doesn't know, is
  `:default`.
  """
  @spec source(String.t()) :: source()
  def source(var) when is_binary(var) do
    case Map.get(sources(), var) do
      source when source in [:env, :refused] -> source
      _unset_or_unknown -> :default
    end
  end

  defp row(var, kind, value), do: %{var: var, kind: kind, value: value, source: source(var)}

  defp sources do
    Backups
    |> sources_of()
    |> Map.merge(sources_of(Before))
    |> Map.merge(sources_of(KilnCMS.Backups.Crypt))
  end

  defp sources_of(module) do
    case :kiln_cms |> Application.get_env(module, []) |> Keyword.get(:sources) do
      %{} = sources -> sources
      _none -> %{}
    end
  end
end
