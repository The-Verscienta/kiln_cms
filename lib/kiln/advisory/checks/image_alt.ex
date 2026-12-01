defmodule Kiln.Advisory.Checks.ImageAlt do
  @moduledoc """
  Images with no alt text.

  An `:error` rather than a warning: alt text is the one advisory here with
  legal weight, and an image without it is simply unreadable to a screen-reader
  user. The finding carries the offending blocks' positions so the editor can
  offer jump links.

  ## Decorative images

  A blank alt is right on a decorative image, and `decorative` is set on the
  library item, not the block. Looking it up is a query, so the caller does it
  (`KilnCMS.CMS.ImageAltText.decorative_media_ids/3`) and passes the ids as the
  `:decorative_media_ids` fact, a `MapSet`. An undescribed image whose
  `media_id` is in it is not reported, as the publish gate
  (`KilnCMS.CMS.Validations.MediaAltText`) would not refuse it.

  **Without the fact, nothing is excused.** A caller that did no lookup, or
  whose lookup failed or was refused, leaves it out, and every blank alt is
  reported. That is not the `:n_a` most facts get when absent. The blank alt is
  in the body for this check to see; the fact can only excuse it. `:n_a` would
  hide images with no library item behind them, which no lookup could excuse,
  and a failed read would pass for proof that an image is decorative. The worst
  case here is advice about an image that did not need it, and nothing is
  blocked.

  Neutral namespace on purpose — this is #495's check as much as #476's, and
  `KilnCMS.Media` (#403) enforces alt at the library level. Detecting is
  deliberately all it does: Kiln does not generate alt text, because a
  hallucinated description passes an automated audit while lying to the person
  relying on it.
  """
  use Kiln.Advisory

  alias Kiln.Advisory.Context

  @impl Kiln.Advisory
  def check(%Context{body: %{image_count: 0}}), do: :n_a
  def check(%Context{body: %{images_missing_alt: []}}), do: :ok

  def check(%Context{body: body} = context) do
    # Taken out of `images_missing_alt` rather than counted from
    # `undescribed_images`, so a body built without the newer field still
    # reports everything.
    case body.images_missing_alt -- excused(body, context) do
      [] ->
        :ok

      missing ->
        finding(:error, :images_missing_alt, :images, %{
          count: length(missing),
          # One gallery can hold many of them, and is one place to jump to.
          indexes: Enum.uniq(missing)
        })
    end
  end

  defp excused(body, context) do
    case Context.fact(context, :decorative_media_ids) do
      %MapSet{} = decorative ->
        for image <- body.undescribed_images, image.media_id in decorative, do: image.index

      _absent ->
        []
    end
  end
end
