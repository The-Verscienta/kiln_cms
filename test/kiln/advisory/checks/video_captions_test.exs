defmodule Kiln.Advisory.Checks.VideoCaptionsTest do
  @moduledoc """
  Videos with a source and no captions track.

  Through `Walk.compute/1`, not a hand-built `%Body{}`, so a test can't pass
  with the detection deleted.
  """
  use ExUnit.Case, async: true

  alias Kiln.Advisory.Body
  alias Kiln.Advisory.Checks.VideoCaptions
  alias Kiln.Advisory.Context
  alias Kiln.Advisory.Finding
  alias Kiln.Advisory.Registry
  alias Kiln.Advisory.Walk
  alias KilnCMSWeb.AccessibilityComponents

  defp video(attrs), do: Map.merge(%{"_type" => "video"}, attrs)

  defp check(blocks), do: VideoCaptions.check(%Context{body: Walk.compute(blocks)})

  describe "check/1" do
    test "has nothing to judge without a playable video" do
      assert VideoCaptions.check(%Context{body: %Body{}}) == :n_a
      assert check([]) == :n_a
      assert check([video(%{}), video(%{"media_id" => " ", "url" => ""})]) == :n_a
    end

    # The block renders no player for a refused URL, so it's a placeholder too.
    test "treats a URL the block refuses to render as no source" do
      assert check([video(%{"url" => "javascript:alert(1)"})]) == :n_a
    end

    test "passes when every playable video has a track" do
      assert check([
               video(%{"media_id" => "vid", "captions_media_id" => "vtt"}),
               video(%{"url" => "https://example.com/a.mp4", "captions_media_id" => "vtt"}),
               video(%{})
             ]) == :ok
    end

    test "warns about a library video and a pasted URL alike" do
      blocks = [
        video(%{"media_id" => "vid"}),
        video(%{"media_id" => "ok", "captions_media_id" => "vtt"}),
        video(%{"url" => "https://example.com/a.mp4", "captions_media_id" => "  "})
      ]

      assert %Finding{
               severity: :warning,
               code: :videos_missing_captions,
               field: :body,
               args: %{count: 2, indexes: [0, 2]}
             } = check(blocks)
    end

    # `caption` is the visible line under the player, and a label or language
    # without a track renders nothing.
    test "a caption line or a captions label is not a track" do
      blocks = [
        video(%{
          "media_id" => "vid",
          "caption" => "Loading the kiln",
          "captions_label" => "English",
          "captions_lang" => "en"
        })
      ]

      assert %Finding{args: %{count: 1}} = check(blocks)
    end

    test "counts every video in a columns block but names that block once" do
      columns = %{
        "_type" => "columns",
        "columns" => [
          %{"blocks" => [video(%{"media_id" => "a"})]},
          %{"blocks" => [video(%{"media_id" => "b"}), video(%{})]}
        ]
      }

      assert %Finding{args: %{count: 2, indexes: [1]}} =
               check([%{"_type" => "divider"}, columns])
    end

    test "does not judge audio or third-party embeds" do
      assert check([
               %{"_type" => "audio", "media_id" => "aud"},
               %{"_type" => "embed", "url" => "https://www.youtube.com/watch?v=dQw4w9WgXcQ"}
             ]) == :n_a
    end
  end

  test "is registered, and reports into the accessibility panel only" do
    assert VideoCaptions in Registry.checks()

    outcomes =
      Registry.run(%Context{body: Walk.compute([video(%{"media_id" => "vid"})])})

    codes = fn lens ->
      outcomes |> Registry.by_lens(lens) |> Registry.findings() |> Enum.map(& &1.code)
    end

    assert :videos_missing_captions in codes.(:accessibility)
    refute :videos_missing_captions in codes.(:seo)
    refute :videos_missing_captions in codes.(:compliance)
  end

  describe "the message" do
    test "allows for a silent video and for a transcript, in both plural forms" do
      one = message([video(%{"media_id" => "a"})])
      two = message([video(%{"media_id" => "a"}), video(%{"media_id" => "b"})])

      assert one =~ "1 video has no captions"
      assert two =~ "2 videos have no captions"

      for message <- [one, two] do
        assert message =~ "no sound"
        assert message =~ "transcript"
      end
    end

    defp message(blocks), do: blocks |> check() |> AccessibilityComponents.finding_message(false)
  end
end
