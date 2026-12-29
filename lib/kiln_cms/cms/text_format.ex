defmodule KilnCMS.CMS.TextFormat do
  @moduledoc """
  What a **rich** `:text` custom field (`FieldDefinition.format == :rich`, the
  default) does with its value: the content editor edits it with TipTap, and
  `Changes.ApplyCustomFields` sanitizes it on write to the rich-text block's
  allow-list (`KilnCMS.HTMLSanitizer.RichText`).

  ## What is stored

    * **Text with no `<`** is stored as it is: nothing a sanitizer removes can
      be in it, and running it through one would still re-encode its `&` and
      quotes.
    * **JSON data**, a list or an object stored as text, the shape importers
      used before `:group` and multiple `:select` existed
      (docs/field-conversion.md), is not prose. Sanitizing would entity-encode
      its quotes, and TipTap would wrap it in a paragraph; either breaks every
      reader of it. The editor shows such a value in the plain textarea instead
      (`json_data?/1`). Only its `<` are written as `\\u003c`, JSON's own
      spelling of the same character: it decodes to the same data, and holds no
      markup when a page prints it as it is.
    * **Markup that `strict?/1` accepts** is kept **byte for byte**. The
      sanitizer also normalizes what it keeps (`&mdash;` becomes `—`, quotes and
      attribute order change), and an editor's save of some other field must not
      rewrite an importer's HTML that was safe all along.
    * **Everything else** is stored as the sanitizer writes it.

  ## Why the original is not kept by comparing trees

  A browser and the sanitizer's parser read malformed markup differently: the
  parser drops what follows a stray `</` or a `/` in a tag, and a browser does
  not. So "the sanitizer changed nothing" says nothing about what a browser
  finds in the original. `strict?/1` reads the text itself, and accepts only
  what every parser reads the same way.
  """

  alias KilnCMS.HTMLSanitizer
  alias KilnCMS.HTMLSanitizer.RichText

  @void ~w(br hr)
  # Elements whose end tag HTML lets a writer leave out.
  @optional_end ~w(p li tr td th thead tbody)

  # The named references read here, as every parser reads them.
  @named %{
    "&amp;" => "&",
    "&quot;" => "\"",
    "&lt;" => "<",
    "&gt;" => ">",
    "&nbsp;" => "\u00A0"
  }

  @doc """
  The value a rich `:text` field stores for `text`.

      iex> KilnCMS.CMS.TextFormat.sanitize("<p>Tea &mdash; hot</p>")
      "<p>Tea &mdash; hot</p>"
      iex> KilnCMS.CMS.TextFormat.sanitize("<p onclick='x()'>Tea</p>")
      "<p>Tea</p>"
      iex> KilnCMS.CMS.TextFormat.sanitize(~S(["a < b"]))
      ~S(["a \\u003c b"])
  """
  @spec sanitize(String.t()) :: String.t()
  def sanitize(text) when is_binary(text) do
    cond do
      not String.contains?(text, "<") -> text
      json_data?(text) -> String.replace(text, "<", "\\u003c")
      strict?(text) -> text
      true -> text |> keep_characters() |> HTMLSanitizer.sanitize_rich_text() |> settled()
    end
  end

  # What the sanitizer wrote passes the same check once its attributes are tidy.
  # Should it ever not, its text is stored with no markup at all.
  defp settled(sanitized) do
    tidy = if strict?(sanitized), do: sanitized, else: tidy(sanitized)
    if strict?(tidy), do: tidy, else: String.replace(tidy, "<", "&lt;")
  end

  # The sanitizer keeps a line break or tab inside an address, which a browser
  # drops, and an attribute written twice, of which a browser reads the first.
  # Any other attribute the check refuses is left out, and its element stays.
  defp tidy(sanitized) do
    Regex.replace(
      ~r/<([a-z][a-z0-9]*)((?:\s+[a-z-]+="[^"]*")+)(\s*\/?)>/,
      sanitized,
      fn _tag, name, attributes, slash ->
        kept =
          ~r/([a-z-]+)="([^"]*)"/
          |> Regex.scan(attributes, capture: :all_but_first)
          |> Enum.uniq_by(&hd/1)
          |> Enum.map(fn [attribute, value] ->
            {attribute, String.replace(value, ~r/[\t\r\n]/, "")}
          end)
          |> Enum.filter(&attribute?(name, &1))
          |> Enum.map_join(fn {attribute, value} -> ~s( #{attribute}="#{value}") end)

        "<#{name}#{kept}#{slash}>"
      end
    )
  end

  # The sanitizer's parser turns a reference to a character from U+00A0 to
  # U+00FF (`&copy;`, `&eacute;`, `&#233;`) into U+FFFD. Written as the
  # character itself, it is kept.
  defp keep_characters(text) do
    Regex.replace(~r/&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]*);/, text, fn
      reference, name ->
        case :mochiweb_charref.charref(String.to_charlist(name)) do
          code when code in 0xA0..0xFF -> <<code::utf8>>
          _other -> reference
        end
    end)
  end

  @doc """
  Whether every `<` in `text` starts a well-formed tag the rich-text allow-list
  keeps as it is, with only attributes it keeps as they are, and the tags are
  properly nested. A paragraph, a list item and a table's parts may leave out
  their end tag, as HTML lets them.
  """
  @spec strict?(String.t()) :: boolean()
  def strict?(text) when is_binary(text) do
    [_text | tags] = :binary.split(text, "<", [:global])

    tags
    |> Enum.reduce_while([], fn tag, open ->
      case read(tag, open) do
        {:ok, open} -> {:cont, open}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      :error -> false
      open -> Enum.all?(open, &(&1 in @optional_end))
    end
  end

  defp read("/" <> _rest = tag, open) do
    case Regex.run(~r/\A\/([A-Za-z][A-Za-z0-9]*)[ \t\r\n]*>/, tag) do
      [_match, name] -> close(String.downcase(name, :ascii), open)
      nil -> :error
    end
  end

  defp read(tag, open) do
    with [_match, name, attributes, slash] <-
           Regex.run(
             ~r/\A([A-Za-z][A-Za-z0-9]*)((?:[ \t\r\n]+[A-Za-z][A-Za-z-]*=(?:"[^"<>]*"|'[^'<>]*'|[A-Za-z0-9_-]+))*)[ \t\r\n]*(\/?)>/,
             tag
           ),
         name = String.downcase(name, :ascii),
         true <- allowed?(name),
         true <- attributes?(name, attributes) do
      cond do
        name in @void -> {:ok, open}
        slash == "/" -> :error
        true -> {:ok, [name | open]}
      end
    else
      _not_strict -> :error
    end
  end

  # The end of the innermost element open, or of one around elements that may
  # leave their own end out.
  defp close(name, [name | open]), do: {:ok, open}
  defp close(name, [inner | open]) when inner in @optional_end, do: close(name, open)
  defp close(_name, _open), do: :error

  # The allow-list itself answers, so there is no second one to keep in step.
  defp allowed?(name), do: match?({^name, _attributes, _children}, RichText.scrub({name, [], []}))

  defp attributes?(_tag, ""), do: true

  defp attributes?(tag, text) do
    attributes =
      for [_match, name | values] <-
            Regex.scan(~r/([A-Za-z][A-Za-z-]*)=(?:"([^"]*)"|'([^']*)'|([A-Za-z0-9_-]+))/, text),
          do: {String.downcase(name, :ascii), Enum.join(values)}

    names = Enum.map(attributes, &elem(&1, 0))
    Enum.uniq(names) == names and Enum.all?(attributes, &attribute?(tag, &1))
  end

  defp attribute?(tag, {name, value}) do
    with {:ok, value} <- decoded(value),
         false <- value =~ ~r/[\x00-\x1F\x7F]/ do
      RichText.scrub_attribute(tag, {name, value}) == {name, value}
    else
      _unread -> false
    end
  end

  # A reference is numeric, or named and ended by `;`. A name without the `;` is
  # either literal (`?a=1&b=2`) or a harmless character.
  defp decoded(value) do
    if ~r/&(?:#|[A-Za-z][A-Za-z0-9]*;)/
       |> Regex.scan(value)
       |> Enum.all?(fn [reference] -> is_map_key(@named, reference) end),
       do: {:ok, String.replace(value, Map.keys(@named), &Map.fetch!(@named, &1))},
       else: :error
  end

  @doc """
  Whether `value` is a JSON list or object stored as text — data, not prose,
  so neither TipTap nor the sanitizer may touch it.
  """
  @spec json_data?(term()) :: boolean()
  def json_data?(value) when is_binary(value) do
    case String.trim_leading(value) do
      <<c, _::binary>> when c in [?[, ?{] ->
        match?({:ok, decoded} when is_list(decoded) or is_map(decoded), Jason.decode(value))

      _other ->
        false
    end
  end

  def json_data?(_value), do: false

  @doc """
  `value` for a reader that strips markup itself: JSON data with the `<` that
  `sanitize/1` wrote as `\\u003c` back in place, anything else as it is.
  """
  @spec readable(String.t()) :: String.t()
  def readable(value) when is_binary(value) do
    if String.contains?(value, "\\u003c") and json_data?(value),
      do: Regex.replace(~r/(?<!\\)((?:\\\\)*)\\u003c/, value, "\\1<"),
      else: value
  end
end
