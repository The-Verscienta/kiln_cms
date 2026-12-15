defmodule KilnCMS.CMS.Errors.FieldValuesNotSynced do
  @moduledoc """
  A field definition rename, delete or reshape refused because the values
  stored under the field could not be rewritten with it
  (`KilnCMS.CMS.Changes.SyncFieldValues`).

  The rewrite runs in the definition's own transaction (#3372), so the write
  rolls back with it: the definition, every record's live and held values,
  their reference edges and `lock_version` are all left as they were. Its own
  type so the fields admin can say why the save or delete was refused.

  `operation` says what was being done and to which field (`moved "subtitle"
  to "tagline" on`); `reason` is the failed statement's error, or the read or
  raise that stopped it.
  """
  use Splode.Error, fields: [:operation, :reason], class: :invalid

  @impl true
  def message(%{operation: operation, reason: reason}) do
    "could not sync (#{operation} records): #{describe(reason)}; nothing was changed"
  end

  defp describe(:unresolved), do: "the content type no longer resolves"
  defp describe(:unreadable), do: "the field registry could not be read"

  defp describe(:too_deep),
    do: "the item path is deeper than flexible fields nest, so no statement can address its items"

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(%{__exception__: true} = reason), do: Exception.message(reason)
  defp describe(reason), do: inspect(reason)
end
