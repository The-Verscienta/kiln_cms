defmodule KilnCMS.Security.Posture.Checks.PreOperationBackups do
  @moduledoc """
  `core.pre_operation_backups` (#2228): whether a failed backup before a
  risky operation still stops it. Warns while `BACKUP_BEFORE_ALLOW_FAILURE`
  names any operation (`KilnCMS.Backups.Before.allow_failure/0`): the
  override is meant for one deploy, and left set it lets the next migration
  run with no backup behind it.

  Passes only while the backup before migrations is on. When it is off
  (`BACKUP_ENABLED=false` or `BACKUP_BEFORE_MIGRATE=false`) the check is
  `:n_a` and says so: there is no backup for a failure to stop on, and an
  installation that backs its database up another way chose that, so a
  standing warning would only teach the page to be ignored.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Backups.Before
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.pre_operation_backups"

  @impl Kiln.Security.Check
  def title, do: gettext("Backups before risky operations")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A migration that goes wrong without a backup taken just before it can only be undone from an older backup."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def run(_context), do: assess(Before.skip_reason(:migrate), Before.allow_failure())

  @doc false
  # The judgement, apart from the config it reads.
  @spec assess(Before.skip_reason() | nil, [atom()]) :: Kiln.Security.Check.Result.t()
  def assess(skip_reason, allowed) when is_list(allowed) do
    names = Enum.map(allowed, &Atom.to_string/1)

    opts = [
      docs_url: Posture.docs_url("pre-operation-backups"),
      facts: %{enabled: is_nil(skip_reason), allow_failure: names}
    ]

    cond do
      skip_reason == :disabled ->
        n_a(
          gettext(
            "In-app backups are off (BACKUP_ENABLED=false), so none is taken before migrations."
          ),
          opts
        )

      skip_reason == :operation_off ->
        n_a(gettext("No backup is taken before migrations (BACKUP_BEFORE_MIGRATE=false)."), opts)

      names == [] ->
        pass(gettext("A failed backup stops the operation it was taken for."), opts)

      true ->
        warn(
          gettext(
            "BACKUP_BEFORE_ALLOW_FAILURE lets these run after a failed backup: %{operations}.",
            operations: Enum.join(names, ", ")
          ),
          opts
        )
    end
  end
end
