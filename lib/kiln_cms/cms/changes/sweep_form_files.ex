defmodule KilnCMS.CMS.Changes.SweepFormFiles do
  @moduledoc """
  After an entry or a form is deleted, queues the deletion of the files it had
  (`KilnCMS.Forms.Files.sweep_released/1`, part of #2263). In the deletion's
  transaction, where the foreign keys have already let the files go.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn _changeset, record ->
      KilnCMS.Forms.Files.sweep_released(record.org_id)
      {:ok, record}
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}
end
