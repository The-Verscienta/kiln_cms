defmodule KilnCMS.CMS.Changes.DeleteBlockEvents do
  @moduledoc """
  On a hard delete (`:purge`, `:purge_expired`), deletes the document's block
  events (`KilnCMS.History.DocumentEvent`): the cascade a foreign key would
  give them if one could point into every content table at once. The events
  hold the document's block bodies, so they must not outlive it.

  Runs in `after_action`, so inside the purge's own transaction: the document
  and its events go together, or neither does.
  `KilnCMS.History.purge_document/3` fails closed, and a raise there rolls the
  purge back. A soft delete does not run this: a restore brings the document
  back with its history.

  A no-op for a content type the log does not record
  (`KilnCMS.CMS.Changes.RecordBlockEvents.document_type/1`).
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.RecordBlockEvents
  alias KilnCMS.History

  @impl true
  def change(changeset, _opts, _context) do
    case RecordBlockEvents.document_type(changeset.resource) do
      nil ->
        changeset

      type ->
        Ash.Changeset.after_action(changeset, fn _changeset, record ->
          :ok = History.purge_document(type, record.id, org_id: record.org_id)
          {:ok, record}
        end)
    end
  end
end
