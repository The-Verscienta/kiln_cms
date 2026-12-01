defmodule KilnCMS.Backups.OperationHold.Changes.QueueKeepRelease do
  @moduledoc """
  As a hold ends (`:succeed`, `:abandon`, `:release`), queue the removal of
  its `.keep` (`KilnCMS.Backups.OperationHoldKeepWorker`) **in the same
  transaction**: the hold never ends without it, and a job that can't be
  queued fails the transition (and, for `:release`, its audit event) with
  it. The job names the hold and its directory only. It reads the token from
  the row when it runs.

  With `hide_token?: true` the result doesn't carry the token: `:release` is
  a person's action.
  """
  use Ash.Resource.Change

  alias KilnCMS.Backups.OperationHoldKeepWorker

  require Logger

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, hold ->
      case insert().(OperationHoldKeepWorker.release_job(hold)) do
        {:ok, _job} ->
          {:ok, result(hold, Keyword.get(opts, :hide_token?, false))}

        {:error, _reason} ->
          Logger.error(
            "Backup hold #{hold.id} was not ended: the job that removes its .keep " <>
              "couldn't be queued"
          )

          {:error,
           Ash.Error.Changes.InvalidChanges.exception(
             fields: [:status],
             message: "the removal of its .keep couldn't be queued"
           )}
      end
    end)
  end

  defp result(hold, false), do: hold

  defp result(hold, true),
    do: %{hold | keep_token: %Ash.NotLoaded{type: :attribute, field: :keep_token}}

  # `config :kiln_cms, KilnCMS.Backups.OperationHold, insert_job:`: a seam for
  # the tests (an insert that fails). Never set outside them.
  defp insert do
    :kiln_cms
    |> Application.get_env(KilnCMS.Backups.OperationHold, [])
    |> Keyword.get(:insert_job, &Oban.insert/1)
  end
end
