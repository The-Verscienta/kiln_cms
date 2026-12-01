defmodule KilnCMS.Backups.OperationHold.Changes.RecordRelease do
  @moduledoc """
  Records `backup_hold_released` in the instance security log when a platform
  admin releases a hold (`KilnCMS.Backups.OperationHold`'s `:release`), in
  the release's own transaction: an event that isn't written (an error, or
  `:skipped`) fails the release, which then rolls back. The event names the
  stamp and the operation; the actor is the admin, the target the hold. Only
  the kind of failure is logged: an error can hold anything the write was
  given.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Recorder

  require Logger

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, hold ->
      case record(changeset, hold) do
        {:ok, _event} ->
          {:ok, hold}

        other ->
          Logger.error(
            "Backup hold release refused: the backup_hold_released event wasn't recorded " <>
              "(#{kind(other)}); hold=#{hold.id}"
          )

          {:error,
           Ash.Error.Changes.InvalidChanges.exception(
             fields: [:status],
             message: "the release couldn't be recorded in the security log"
           )}
      end
    end)
  end

  defp record(changeset, hold) do
    recorder().(:backup_hold_released,
      scope: :instance,
      user: changeset.context[:private][:actor],
      target_type: "backup_operation_hold",
      target_id: hold.id,
      metadata: %{"stamp" => hold.stamp, "operation" => to_string(hold.operation)},
      request: changeset.context[Recorder.context_key()]
    )
  end

  defp kind(:skipped), do: "skipped"
  defp kind({:error, %{__exception__: true, __struct__: module}}), do: inspect(module)
  defp kind(_other), do: "error"

  # `config :kiln_cms, KilnCMS.Backups.OperationHold, recorder:`: a seam for
  # the tests (a recorder that fails). Never set outside them.
  defp recorder do
    :kiln_cms
    |> Application.get_env(KilnCMS.Backups.OperationHold, [])
    |> Keyword.get(:recorder, &Recorder.record/2)
  end
end
