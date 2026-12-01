defmodule KilnCMS.CMS.Validations.MediaAltText do
  @moduledoc """
  Blocks publishing a document that shows an image with no alt text (#403).

  `alt` has always been optional, which means it is missing on exactly the
  images nobody thought about. A screen-reader user meets those as "image", or
  as a filename read aloud one character at a time.

  ## It checks the alt that actually renders

  The `alt` attribute in the delivered HTML comes from the **block's** own `alt`
  field — the image block's own renderer emits `esc(block.alt || "")`, and
  `KilnCMSWeb.BlockComponents` renders `@block[:alt] || ""`. The library item's
  `MediaItem.alt` is the editor's default when inserting an image; it is not
  what ships.

  So this walks the block tree, not the media library. Checking `MediaItem.alt`
  instead would get it wrong in both directions: refusing a page whose image
  block carries a perfectly good description because the library row is blank,
  and publishing a page that renders `alt=""` because some library row it points
  at happens to be filled in.

  A block with no resolvable media item is checked the same way — an image
  pasted in by URL renders an `alt` attribute like any other.

  ## Decorative is an answer, not an omission

  A divider, a texture, an image that only repeats the sentence beside it —
  those correctly have *no* alt text, which HTML spells `alt=""`.
  `MediaItem.decorative` records that as a decision, so a blank block alt is
  accepted when the block points at a media item marked decorative. Without
  somewhere to say it, "deliberately silent" is indistinguishable from "nobody
  got round to it", which is the whole difficulty with linting alt text.

  What counts as an image and which items are decorative come from
  `KilnCMS.CMS.ImageAltText`, shared with the content editor's alt-text
  advisory. A gallery's items are checked one by one there (#482).

  ## Enforced at publish, config-gated, off by default

      config :kiln_cms, :media, require_alt_text: true

  Publish rather than upload: what matters is whether the *published page* is
  readable, and a required field on upload blocks a bulk import, has nothing to
  say about decorative images, and makes every item already in the library
  retroactively invalid. Off, this is a no-op, so an existing library keeps
  publishing. On, the error names every offender at once rather than making an
  editor rediscover the next one on each retry.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Blocks.Columns
  alias KilnCMS.CMS.ImageAltText
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.CMS.Validations.Lookup

  @impl true
  def validate(changeset, opts, _context) do
    if required?() do
      check(changeset, opts[:only_new] == true)
    else
      :ok
    end
  rescue
    # Fail closed (#1659): the decorative lookup was refused. Not "nothing is
    # decorative" (which would merely over-refuse) and certainly not a pass —
    # the write is refused, and says why.
    _forbidden in Ash.Error.Forbidden ->
      {:error, field: :state, message: "cannot go live: alt text could not be checked"}
  end

  # `only_new?` is the difference between the publish gate and the edit gate
  # (#722). At publish, every undescribed image the page is about to show is an
  # offender. On an in-place edit of an already-published page, only the ones
  # this write NEWLY leaves undescribed are — so a page that already shipped an
  # alt-less image (published before the gate was switched on) stays editable,
  # an unchanged-blocks resubmit (which the editor does on every save) is a
  # no-op, and only adding or swapping in an undescribed image is refused.
  # Diffing offenders rather than the raw blocks also sidesteps block-union
  # `equal?` instability across a load-and-resubmit round-trip.
  defp check(changeset, only_new?) do
    new = offenders_in(Ash.Changeset.get_attribute(changeset, :blocks), changeset.data.org_id)

    existing =
      if only_new?, do: offenders_in(changeset.data.blocks, changeset.data.org_id), else: []

    case new -- existing do
      [] ->
        :ok

      labels ->
        {
          :error,
          # "go live" rather than "publish": this now also guards edits to and
          # restores of an already-published page (#722), not just the publish
          # itself.
          field: :state,
          message:
            "cannot go live: #{Enum.join(labels, ", ")} " <>
              "#{if length(labels) == 1, do: "has", else: "have"} no alt text. " <>
              "Add a description, or mark the image decorative."
        }
    end
  end

  # The undescribed, non-decorative images a `blocks` value would render, as
  # sorted labels — the offender identity the edit gate diffs on.
  defp offenders_in(blocks_value, org_id) do
    candidates =
      blocks_value
      |> TypedBlocks.to_typed()
      |> flatten()
      |> Enum.flat_map(&ImageAltText.images/1)
      |> Enum.filter(&ImageAltText.missing?/1)

    decorative = decorative_ids(candidates, org_id)

    candidates
    |> Enum.reject(&(&1.media_id in decorative))
    |> Enum.map(&label/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp flatten(blocks) do
    Enum.flat_map(List.wrap(blocks), fn
      %Columns{} = block -> block |> Columns.child_blocks_flat() |> flatten()
      block -> [block]
    end)
  end

  # Read as the system actor (#1659), not the caller: this gate also runs for
  # `:publish_scheduled`, whose caller is the AshOban scheduler with no actor,
  # and a non-editor reader would have audience-gated and quarantined items
  # filtered out of its answer. `CMS.MediaItem` admits the system actor to the
  # plain `read` only. A refused read raises (rescued in `validate/3`) instead
  # of reading as "none of these is decorative".
  defp decorative_ids(candidates, org_id) do
    case candidates
         |> Enum.map(& &1.media_id)
         |> ImageAltText.decorative_media_ids(org_id, Lookup.system()) do
      {:ok, ids} -> ids
      {:error, error} -> raise error
    end
  end

  # Named by whatever the editor will recognise: the image's URL is on the block
  # and needs no lookup, and it is what they see in the editor.
  defp label(%{url: url}) when is_binary(url) and url != "", do: url
  defp label(_image), do: "an image block"

  defp required? do
    :kiln_cms |> Application.get_env(:media, []) |> Keyword.get(:require_alt_text, false)
  end
end
