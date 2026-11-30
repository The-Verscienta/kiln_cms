defmodule Kiln.Advisory.Checks.ImageAltTest do
  @moduledoc """
  The missing-alt advisory judges what the publish gate judges: every image,
  gallery items included, except one whose library item is marked decorative.
  """
  use ExUnit.Case, async: true

  alias Kiln.Advisory.Body
  alias Kiln.Advisory.Checks.ImageAlt
  alias Kiln.Advisory.Context
  alias Kiln.Advisory.Walk

  @decorative "0198c1de-0000-7000-8000-000000000001"
  @informative "0198c1de-0000-7000-8000-000000000002"

  defp check(blocks, facts \\ %{}),
    do: ImageAlt.check(Context.new(%{}, Walk.compute(blocks), facts: facts))

  defp image(media_id, alt \\ ""),
    do: %{"_type" => "image", "url" => "/a.jpg", "alt" => alt, "media_id" => media_id}

  defp gallery(images), do: %{"_type" => "gallery", "images" => images}

  defp decorative(ids), do: %{decorative_media_ids: MapSet.new(ids)}

  test "no images is :n_a, all described is :ok" do
    assert check([]) == :n_a
    assert check([gallery([])]) == :n_a
    assert check([image(nil, "Described")]) == :ok
    assert check([gallery([image(nil, "Described")])]) == :ok
  end

  test "every undescribed gallery image counts, and the block is named once" do
    finding = check([gallery([image(nil), image(nil), image(nil, "Described")]), image(nil)])

    assert finding.severity == :error
    assert finding.args == %{count: 3, indexes: [0, 1]}
  end

  test "a decorative image is excused, in a gallery and in columns too" do
    blocks = [
      image(@decorative),
      gallery([image(@decorative)]),
      %{"_type" => "columns", "columns" => [%{"blocks" => [gallery([image(@decorative)])]}]}
    ]

    assert check(blocks, decorative([@decorative])) == :ok
  end

  test "only the decorative images are excused" do
    blocks = [
      image(@decorative),
      image(@informative),
      image(nil),
      gallery([image(@decorative), image(@informative)])
    ]

    finding = check(blocks, decorative([@decorative]))
    assert finding.args == %{count: 3, indexes: [1, 2, 3]}
  end

  # A caller that did no lookup, or whose lookup failed, leaves the fact out.
  # Nothing is then known to be decorative, so nothing is excused.
  test "without the fact, every blank alt is reported" do
    for facts <- [%{}, %{decorative_media_ids: nil}, %{decorative_media_ids: :error}] do
      assert check([image(@decorative)], facts).args == %{count: 1, indexes: [0]}
    end
  end

  # `undescribed_images` is newer than `images_missing_alt`, so a body built by
  # hand may carry only the older field.
  test "a body without the per-image detail still reports" do
    context =
      Context.new(%{}, %Body{image_count: 1, images_missing_alt: [4]},
        facts: decorative([@decorative])
      )

    assert ImageAlt.check(context).args == %{count: 1, indexes: [4]}
  end
end
