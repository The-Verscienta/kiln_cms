defmodule KilnCMS.Blocks.Text do
  @moduledoc """
  Reading a block's optional plain-text field (a title, a heading) defensively.

  A stored block is cast, so its string fields hold strings. The content
  editor's unsaved draft is not: `KilnCMS.CMS.TypedBlocks.to_typed/1` builds
  structs from the form params as they arrived, so a hand-crafted event or a
  client that sends JSON values can put a map, a list or a number where a
  title belongs (#3557). The serializers that render a draft (`search_text/1`,
  `to_markdown/1`, the `:web` render) read such a field through `optional/1`
  instead of interpolating it, the same rule `KilnCMS.Blocks.NewsletterSignup`
  applies to its heading.
  """

  @doc """
  `value` as trimmed text, or `nil` when there is none.

  A blank string and anything that is not text (a map, a list, a boolean) is
  `nil`, so the caller renders no title. A number is its text, which is what a
  client that sent `2026` as a title meant.

      iex> KilnCMS.Blocks.Text.optional("  FAQ ")
      "FAQ"
      iex> KilnCMS.Blocks.Text.optional(" ")
      nil
      iex> KilnCMS.Blocks.Text.optional(2026)
      "2026"
      iex> KilnCMS.Blocks.Text.optional(%{"en" => "FAQ"})
      nil
  """
  @spec optional(term()) :: String.t() | nil
  def optional(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      text -> text
    end
  end

  def optional(value) when is_number(value), do: to_string(value)
  def optional(_value), do: nil
end
