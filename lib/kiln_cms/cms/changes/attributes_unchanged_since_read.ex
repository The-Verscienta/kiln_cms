defmodule KilnCMS.CMS.Changes.AttributesUnchangedSinceRead do
  @moduledoc """
  A compare-and-swap on the attributes a write changes, for those listed in
  `attributes:`. The `UPDATE` matches only a row that still stores the value
  the caller read (#4027).

  A custom field rename rewrites what names the field, in SQL and without
  touching `updated_at` (`KilnCMS.CMS.Changes.RenameFieldReferences`): the
  patterns of a content type, and the formulas, copied defaults and selections
  of other fields. A form opened before the rename still holds the old name,
  and saving an edit of that same pattern or formula would write the name back.
  Comparing the value itself catches that, and another admin's edit of the same
  attribute.

  On a field's `name` it keeps a second rename honest: every step of a rename
  moves what is stored under the name the caller read, so a rename from a
  struct read before another one would move the wrong name.

  Only an attribute **this** write changes is compared, so an edit of the label
  still saves from a form that was open during the rename. (A field that copies
  the renamed one is the exception: `Validations.DefaultSource` judges the name
  it read on every save, and refuses it.) That is also the
  limit of the guard: it catches a value that already named the field, as the
  rename moved it. A form opened before the rename that names the field for the
  first time finds the value it read still stored, and saves.

  A miss raises `Ash.Error.Changes.StaleRecord`: read the row again. The filter
  is part of the `UPDATE`, so it takes no lock of its own. An attribute the
  caller did not load is not compared. Declare it after every change that sets
  one of the attributes, or that write is not compared.
  """
  use Ash.Resource.Change

  import Ash.Expr

  @impl true
  def change(changeset, opts, _context) do
    opts
    |> Keyword.fetch!(:attributes)
    |> Enum.filter(&Ash.Changeset.changing_attribute?(changeset, &1))
    |> Enum.reduce(changeset, fn attribute, changeset ->
      case Map.get(changeset.data, attribute) do
        %Ash.NotLoaded{} -> changeset
        nil -> Ash.Changeset.filter(changeset, expr(is_nil(^ref(attribute))))
        read -> Ash.Changeset.filter(changeset, expr(^ref(attribute) == ^read))
      end
    end)
  end
end
