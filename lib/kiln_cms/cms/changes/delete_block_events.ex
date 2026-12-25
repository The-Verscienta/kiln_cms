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

  Every content tier, an entry included. The type is the resource's own, not
  `KilnCMS.CMS.Changes.RecordBlockEvents.document_type/1`: that one answers
  `nil` for a compiled type whose domain has left `:content_domains`, and
  such a type may have recorded events while it was registered. A delete
  appends nothing, so it needs no registry to agree.
  """
  use Ash.Resource.Change

  alias KilnCMS.History

  @impl true
  def change(changeset, _opts, _context) do
    case own_type(changeset.resource) do
      nil ->
        changeset

      type ->
        Ash.Changeset.after_action(changeset, fn _changeset, record ->
          :ok = History.purge_document(type, record.id, org_id: record.org_id)
          {:ok, record}
        end)
    end
  end

  defp own_type(resource) do
    cond do
      function_exported?(resource, :__kiln_dynamic_entry__, 0) -> :entry
      function_exported?(resource, :__kiln_content_type__, 0) -> resource.__kiln_content_type__()
      true -> nil
    end
  end
end
