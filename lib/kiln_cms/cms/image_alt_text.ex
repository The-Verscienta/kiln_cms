defmodule KilnCMS.CMS.ImageAltText do
  @moduledoc """
  Which images a block shows, whether each has alt text, and which library
  items are marked decorative.

  Shared by the two things that judge alt text, so they cannot disagree about
  what counts:

    * `KilnCMS.CMS.Validations.MediaAltText`, the opt-in publish gate (#403),
      which looks the decorative items up and refuses;
    * the content editor's advisory. `Kiln.Advisory.Walk` collects the images,
      `KilnCMSWeb.ContentEditor.Preview` does the lookup, and
      `Kiln.Advisory.Checks.ImageAlt`, which must stay pure, compares them.

  Neither `images/1` nor `missing?/1` reads anything; only
  `decorative_media_ids/3` queries.
  """

  require Ash.Query

  alias KilnCMS.Blocks.Gallery
  alias KilnCMS.CMS

  @typedoc """
  One image as a block shows it. `media_id` is the block's free-text pointer at
  a library item, so it may name nothing; `nil` when the block has none.
  """
  @type image :: %{alt: term(), media_id: String.t() | nil, url: term()}

  @doc """
  The images one typed block shows itself. A container such as `columns` shows
  none of its own: the caller walks its children.

  A gallery is one block holding N images, so it yields one entry per item.
  Any other block shows an image if it has an `alt` field at all, the same test
  the renderers make, rather than a hardcoded list of block types that a plugin
  block would fall off.
  """
  @spec images(struct()) :: [image()]
  def images(%Gallery{} = block) do
    for image <- Gallery.images(block) do
      %{alt: image["alt"], media_id: media_id(image["media_id"]), url: image["url"]}
    end
  end

  def images(%{alt: alt} = block) do
    [%{alt: alt, media_id: media_id(Map.get(block, :media_id)), url: Map.get(block, :url)}]
  end

  def images(_block), do: []

  @doc "Whether the image has no alt text. Whitespace is not alt text."
  @spec missing?(image()) :: boolean()
  def missing?(%{alt: nil}), do: true
  def missing?(%{alt: alt}) when is_binary(alt), do: String.trim(alt) == ""
  def missing?(_image), do: false

  @doc """
  Which of `media_ids` are library items of `org_id` marked `decorative`, as
  `actor` may read them. One query however many ids, and none for no ids.

  `{:error, error}` when the read fails. A refused read is an error too
  (`authorize_with: :error`), not a shorter list, so a caller never takes
  "could not read it" for an answer. No caller may treat an error as proof that
  an image is decorative.

  Another site's item, a trashed one, and an id that is not a uuid are not in
  the set, so they excuse nothing.
  """
  @spec decorative_media_ids([String.t() | nil], Ash.UUID.t(), term()) ::
          {:ok, MapSet.t(String.t())} | {:error, Ash.Error.t()}
  def decorative_media_ids(media_ids, org_id, actor) do
    media_ids
    # Real uuids only. `media_id` is free text on the block, and `id` is a uuid
    # column: Ash rejects a non-uuid at query build, so an imported junk value
    # would turn "this image has no alt text" into an unactionable error. A
    # junk id resolves to no media item anyway.
    |> Enum.filter(&match?({:ok, _uuid}, Ecto.UUID.cast(&1)))
    |> Enum.uniq()
    |> case do
      [] -> {:ok, MapSet.new()}
      ids -> read_decorative(ids, org_id, actor)
    end
  end

  defp read_decorative(ids, org_id, actor) do
    query =
      CMS.MediaItem
      |> Ash.Query.filter(id in ^ids and decorative == true)
      |> Ash.Query.select([:id])

    with {:ok, items} <-
           CMS.list_media_items(
             query: query,
             actor: actor,
             authorize_with: :error,
             tenant: org_id
           ) do
      {:ok, MapSet.new(items, & &1.id)}
    end
  end

  defp media_id(id) when is_binary(id) and id != "", do: id
  defp media_id(_other), do: nil
end
