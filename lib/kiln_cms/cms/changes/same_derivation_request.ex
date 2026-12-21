defmodule KilnCMS.CMS.Changes.SameDerivationRequest do
  @moduledoc """
  Limits a media pipeline write to a row that still holds the derivation
  request and the file the caller read (#3295).

  A worker reads the item, then spends seconds or minutes downloading and
  encoding. Meanwhile an editor can rotate the image, move its focal point or
  gate the video, each of which asks for derivation again; or a second job for
  the same request can finish first. The comparison is part of the `UPDATE`
  itself, so whichever happened, the late write matches nothing and is a
  `StaleRecord`: it neither clears the newer request nor puts output of the
  old file over the new one's.

  Variants are public files, so a write that sets them also needs the row to
  be public and out of quarantine at that moment. And it needs the variants
  the caller read: two runs of an item with no request pending (a job from
  before the columns existed) agree on everything else, and the second would
  replace the first's files without either deleting them.
  """
  use Ash.Resource.Change

  require Ash.Expr

  @impl true
  def change(changeset, _opts, _context) do
    %{derive_pending_since: requested_at, storage_key: key} = changeset.data

    changeset
    |> Ash.Changeset.filter(same_request(requested_at))
    |> Ash.Changeset.filter(same_file(key))
    |> replaced_variants(changeset.data.variants)
  end

  defp same_request(nil), do: Ash.Expr.expr(is_nil(derive_pending_since))
  defp same_request(%DateTime{} = at), do: Ash.Expr.expr(derive_pending_since == ^at)

  defp same_file(nil), do: Ash.Expr.expr(is_nil(storage_key))
  defp same_file(key) when is_binary(key), do: Ash.Expr.expr(storage_key == ^key)

  defp replaced_variants(changeset, read) do
    if Ash.Changeset.changing_attribute?(changeset, :variants),
      do:
        Ash.Changeset.filter(
          changeset,
          Ash.Expr.expr(
            audience == :public and quarantined == false and
              is_not_distinct_from(variants, ^read)
          )
        ),
      else: changeset
  end
end
