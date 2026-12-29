defmodule KilnCMS.CMS.Errors.FieldValuesWouldBeLost do
  @moduledoc """
  A change of a field's type, or of plain text to formatted, refused because it would lose stored values that
  the caller has not agreed to lose (`KilnCMS.CMS.FieldRetype`, #3881).

  The whole change rolls back: the definition, every record's live and held
  values, their reference edges and `lock_version` are as they were.

    * `removed`: values the new type cannot hold. The update goes ahead only
      with `remove_at_most` at this number or above.
    * `rewritten`: values that convert but cannot be converted back, such as
      rich text losing its markup. The same, with `rewrite_at_most`.
    * `documents`: records that hold one of either, those in the trash
      included, and `trashed`: how many of them are in the trash.
    * `examples`: up to three rewritten values, as `%{from:, to:}`, for the
      screen of the admin who is changing the field. They are content, so they
      are left out of the message and of `inspect/1`, and with them out of
      every log.

  The numbers are exact: they are counted by the conversion itself, under its
  locks, before it is rolled back.
  """
  @derive {Inspect, except: [:examples]}
  use Splode.Error,
    fields: [:field, :removed, :rewritten, :documents, :trashed, examples: []],
    class: :invalid

  @impl true
  def message(error) do
    "changing the type or text format of #{inspect(error.field)} would remove #{error.removed} stored value(s) " <>
      "and rewrite #{error.rewritten} that can't be converted back, on #{error.documents} " <>
      "record(s) (#{error.trashed} in the trash); nothing was changed. To go ahead, pass " <>
      "remove_at_most: #{error.removed}, rewrite_at_most: #{error.rewritten}"
  end
end
