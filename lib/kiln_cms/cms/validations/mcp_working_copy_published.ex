defmodule KilnCMS.CMS.Validations.McpWorkingCopyPublished do
  @moduledoc """
  Refuses a `save_*_working_copy` tool call (`kiln_surface: :mcp`, set by
  `KilnCMSWeb.Plugs.McpSurface`) on a record that is not published, and names
  the tool that edits it (#4070).

  Only a published record has a working copy, and `:save_working_copy` filters
  its row on that. Without this, the filter's miss would reach
  `KilnCMS.CMS.Changes.ReportWriteConflict`, which would tell the model that
  someone changed the record meanwhile and to retry, for a call that can never
  succeed.

  The state is the one the call itself read, through the key's own read policy,
  so naming it tells the caller nothing it could not read. A record that leaves
  `:published` after that read is the race, and answers as one.

  The other side of `KilnCMS.CMS.Validations.McpDraftOnly`, which refuses
  `update_*` on a published record. AshAi's tool-listing probe asks about a
  blank record, which passes.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidChanges

  @impl true
  def validate(
        %{context: %{kiln_surface: :mcp}, data: %{id: id, state: state}},
        _opts,
        _context
      )
      when not is_nil(id) and state != :published do
    {:error,
     InvalidChanges.exception(
       message:
         "this record is not published, so it has no working copy to hold the change; " <>
           "use the update_* tool to edit it"
     )}
  end

  def validate(_changeset, _opts, _context), do: :ok
end
