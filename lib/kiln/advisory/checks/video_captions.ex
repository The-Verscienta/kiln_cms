defmodule Kiln.Advisory.Checks.VideoCaptions do
  @moduledoc """
  Video blocks with something to play and no captions track.

  A `:warning`, not an `:error` like `Kiln.Advisory.Checks.ImageAlt`: every
  image needs an alt decision, but a video with no sound needs no captions,
  and the page may carry a transcript. Kiln can see neither, so the message
  names both and leaves the call to the author.

  Accessibility panel only.

  Only `KilnCMS.Blocks.Video` is judged. The audio block has no transcript
  field and an embed's captions live with its provider, so a finding on
  either would be a guess.
  """
  use Kiln.Advisory

  alias Kiln.Advisory.Context

  @impl Kiln.Advisory
  def lenses, do: [:accessibility]

  @impl Kiln.Advisory
  def check(%Context{body: %{video_count: 0}}), do: :n_a
  def check(%Context{body: %{videos_missing_captions: []}}), do: :ok

  # `count` is how many videos; `indexes` is where to jump, de-duplicated
  # because one columns block can hold several.
  def check(%Context{body: %{videos_missing_captions: indexes}}) do
    finding(:warning, :videos_missing_captions, :body, %{
      count: length(indexes),
      indexes: Enum.uniq(indexes)
    })
  end
end
