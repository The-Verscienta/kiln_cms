defmodule KilnCMS.CMS.Changes.AddGeneratedPoster do
  @moduledoc """
  Adds the `:poster` argument to a video's `variants`, only while the row may
  have one (#3295).

  A poster is a public file. The conditions are part of the `UPDATE`, not a
  read before it: the item is public, out of quarantine, still the file the
  frame was taken from, and has no poster yet. Otherwise nothing is written
  and the result is a `StaleRecord`, which tells the caller to delete the
  frame it stored.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    item = changeset.data
    poster = Ash.Changeset.get_argument(changeset, :poster)
    label = KilnCMS.AVProcessor.poster_label()

    changeset
    |> Ash.Changeset.force_change_attribute(
      :variants,
      Map.put(item.variants || %{}, label, poster)
    )
    |> Ash.Changeset.filter(
      Ash.Expr.expr(
        audience == :public and quarantined == false and storage_key == ^item.storage_key and
          fragment("(?->>?) IS NULL", variants, ^label)
      )
    )
  end
end
