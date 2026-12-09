defmodule KilnCMS.StorableTextTest do
  use ExUnit.Case, async: true

  alias KilnCMS.StorableText

  doctest KilnCMS.StorableText

  describe "storable?/1" do
    test "tab, CR, LF and other text are storable" do
      assert StorableText.storable?("one\n\ttwo\r\nthree")
      assert StorableText.storable?("café ✓")
      assert StorableText.storable?("")
    end

    test "U+0000 or invalid UTF-8 anywhere in a list or map is not" do
      refute StorableText.storable?(["ok", "a\u0000"])
      refute StorableText.storable?(%{"k\u0000" => "v"})
      refute StorableText.storable?(%{"k" => [<<0xC3>>]})
      assert StorableText.storable?(%{"k" => ["ok", 1, true, nil]})
    end

    test "an Ash.CiString is checked as its string" do
      assert StorableText.storable?(Ash.CiString.new("A@example.com"))
      refute StorableText.storable?(Ash.CiString.new("a\u0000@example.com"))
    end

    test "non-string terms are storable" do
      assert StorableText.storable?(42)
      assert StorableText.storable?(nil)
      assert StorableText.storable?(~D[2026-12-08])
    end
  end

  describe "strip/1" do
    test "keeps tab, CR and LF" do
      assert StorableText.strip("a\tb\r\nc") == "a\tb\r\nc"
    end

    test "its result is always storable" do
      for value <- [<<0, 0xFF, 0>>, <<"a", 0xE2, 0x82>>, "plain"] do
        assert value |> StorableText.strip() |> StorableText.storable?()
      end
    end
  end
end
