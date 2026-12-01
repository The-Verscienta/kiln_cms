defmodule KilnCMS.Backups.OperationHold.Changes.KeepTokenOnce do
  @moduledoc """
  A hold's `keep_token` is written once. When the row **as locked** has one
  already, the token given is dropped and the saved one stays, so a retried
  claim, or two claims at once, all get the token whose file may already
  exist. Declared after `get_and_lock_for_update()`.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn
      %{data: %{keep_token: token}} = changeset when is_binary(token) ->
        Ash.Changeset.clear_change(changeset, :keep_token)

      changeset ->
        changeset
    end)
  end
end
