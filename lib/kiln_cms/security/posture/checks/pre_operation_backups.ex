defmodule KilnCMS.Security.Posture.Checks.PreOperationBackups do
  @moduledoc """
  `core.pre_operation_backups` (#2228): whether a failed backup before a
  risky operation (release migrations, Empty trash, deleting a form that has
  submissions) still stops it. Warns while `BACKUP_BEFORE_ALLOW_FAILURE`
  (`KilnCMS.Backups.Before.allow_failure/0`) names an operation whose backup
  is on: the override is meant for one deploy, and left set it lets the next
  such operation run with no backup behind it. Naming an operation that takes
  no backup changes nothing, so it does not warn.

  An operation's backup is off when `BACKUP_ENABLED=false` or its own
  setting (`BACKUP_BEFORE_MIGRATE`, `BACKUP_BEFORE_EMPTY_TRASH`,
  `BACKUP_BEFORE_DELETE_FORM`) is false. When every one is off the check is
  `:n_a` and says so: there is no backup for a failure to stop on, and an
  installation that backs its database up another way chose that, so a
  standing warning would only teach the page to be ignored. When only some
  are off, the summary names them, whatever the status.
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
  def run(_context) do
    skip_reasons = Map.new(Before.operations(), &{&1, Before.skip_reason(&1)})
    assess(skip_reasons, Before.allow_failure())
  end

  # The setting that turns each operation's backup off, in the order the
  # summary names them.
  @settings [
    migrate: "BACKUP_BEFORE_MIGRATE",
    empty_trash: "BACKUP_BEFORE_EMPTY_TRASH",
    delete_form: "BACKUP_BEFORE_DELETE_FORM"
  ]

  @doc false
  # The judgement, apart from the config it reads: each operation's
  # `Before.skip_reason/1`, and the operations `BACKUP_BEFORE_ALLOW_FAILURE`
  # names.
  @spec assess(%{Before.operation() => Before.skip_reason() | nil}, [atom()]) ::
          Kiln.Security.Check.Result.t()
  def assess(skip_reasons, allowed) when is_map(skip_reasons) and is_list(allowed) do
    names = Enum.map(allowed, &Atom.to_string/1)
    {on, off} = Enum.split_with(Keyword.keys(@settings), &is_nil(skip_reasons[&1]))

    opts = [
      docs_url: Posture.docs_url("pre-operation-backups"),
      facts: %{enabled: on != [], allow_failure: names}
    ]

    # An override only matters for an operation that takes a backup.
    overridden = for op <- on, op in allowed, do: Atom.to_string(op)

    cond do
      on == [] and Enum.any?(off, &(skip_reasons[&1] == :disabled)) ->
        n_a(
          gettext(
            "In-app backups are off (BACKUP_ENABLED=false), so none is taken before risky operations."
          ),
          opts
        )

      on == [] ->
        n_a(
          gettext("No backup is taken before any risky operation (%{settings}).",
            settings: off_settings(off)
          ),
          opts
        )

      overridden == [] ->
        pass(
          with_off(gettext("A failed backup stops the operation it was taken for."), off),
          opts
        )

      true ->
        warn(
          with_off(
            gettext(
              "BACKUP_BEFORE_ALLOW_FAILURE lets these run after a failed backup: %{operations}.",
              operations: Enum.join(overridden, ", ")
            ),
            off
          ),
          opts
        )
    end
  end

  # Some operations take no backup (their own setting is false): say which,
  # so a summary about the others is not read as covering them.
  defp with_off(summary, []), do: summary

  defp with_off(summary, off) do
    summary <>
      " " <>
      gettext("No backup is taken before %{operations} (%{settings}).",
        operations: Enum.map_join(off, ", ", &Atom.to_string/1),
        settings: off_settings(off)
      )
  end

  defp off_settings(off), do: Enum.map_join(off, ", ", &"#{Keyword.fetch!(@settings, &1)}=false")
end
