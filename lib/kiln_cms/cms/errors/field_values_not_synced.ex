defmodule KilnCMS.CMS.Errors.FieldValuesNotSynced do
  @moduledoc """
  A field definition rename, delete or reshape refused because the values
  stored under the field could not be rewritten with it
  (`KilnCMS.CMS.Changes.SyncFieldValues`), or a rename refused because what
  names the field could not follow it (`KilnCMS.CMS.Changes.RenameFieldReferences`).

  `subject` tells the two apart (#3902): `:values` (the default) or
  `:references`, the grants, saved views, list columns, type patterns and other
  fields that name the field.

  The rewrite runs in the definition's own transaction (#3372), so the write
  rolls back with it: the definition, every record's live and held values,
  their reference edges and `lock_version` are all left as they were. Its own
  type so the fields admin can say why the save or delete was refused.

  `operation` says what was being done and to which field (`moved "subtitle"
  to "tagline" on`, or for `:references` the names alone, `"subtitle" to
  "tagline"`); `reason` is the failed statement's error, or the read or
  raise that stopped it.
  """
  use Splode.Error, fields: [:operation, :reason, subject: :values], class: :invalid

  @impl true
  def message(%{subject: :references, operation: operation, reason: reason}) do
    "could not move the grants, saved views, list columns, type patterns and other " <>
      "fields naming the field (#{operation}): #{describe(reason)}; nothing was changed"
  end

  def message(%{operation: operation, reason: reason}) do
    "could not sync (#{operation} records): #{describe(reason)}; nothing was changed"
  end

  @doc false
  # Why the values could not be reached or rewritten, as a sentence. Shared with
  # a plan of the change (`Changes.SyncFieldValues.loss/2`).
  def describe(:unresolved), do: "the content type no longer resolves"
  def describe(:gone), do: "the field it belongs to is gone"
  def describe(:unreadable), do: "the field registry could not be read"

  def describe(:too_deep),
    do: "the item path is deeper than flexible fields nest, so no statement can address its items"

  def describe(reason) when is_binary(reason), do: reason
  def describe(%{__exception__: true} = reason), do: Exception.message(reason)
  def describe(reason), do: inspect(reason)
end
