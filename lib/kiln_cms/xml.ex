defmodule KilnCMS.Xml do
  @moduledoc """
  XML text escaping, and the shared pre-parse guards that every `xmerl` caller
  must run.

  Three serializers hand-rolled escaping: the Atom/RSS feeds, the sitemap, and
  the XLIFF exporter (#502). They had already drifted — the sitemap's copy
  escaped three characters where the feed's escaped five and stripped control
  bytes — which is the failure mode a duplicated escaper always has: the copy
  nobody looked at is the one that emits a document no parser will open.

  Two escape functions, because the two contexts are genuinely different:

    * `escape/1` — element text. `&`, `<`, `>`, `"` and `'` become entities;
      characters XML 1.0 cannot represent at all are dropped, because one stray
      control byte makes the whole document unparseable and losing the byte is
      the smaller failure. A carriage return becomes `&#13;`: XML 1.0 §2.11
      normalizes a literal CR to LF *before* the parser sees it, so a serializer
      that writes one raw does not round-trip.

    * `escape_attribute/1` — attribute values, which get a second normalization
      pass (§3.3.3) that turns every literal tab, newline and carriage return
      into a space. Those three travel as character references instead.

  ## Name budget (#1105)

  `:xmerl_scan` interns every distinct element and attribute name with
  `list_to_atom/1`. Atoms are never reclaimed, and exhausting the table aborts
  the whole BEAM — not an exception this process can catch. A byte cap only
  changes how many uploads it takes. `check_name_budget/2` counts distinct
  names with an offset-advancing binary scan (no match list over a 64 MB
  input) and refuses past a threshold before SweetXml/xmerl ever see the
  bytes.

  Names are not the only text xmerl interns, so the same budget counts every
  other document-controlled string that reaches `list_to_atom/1` under the
  options our callers use (`dtd: :none`):

    * namespace declaration values (`xmlns="…"`, `xmlns:p="…"`), which become
      the namespace URI atoms;
    * processing-instruction targets (`<?target …?>`), anywhere in the
      document, and the XML declaration's `encoding` value;
    * every name token and quoted literal inside a `<!…>` declaration —
      `DOCTYPE` and its internal subset (`ELEMENT`, `ATTLIST`, `NOTATION`
      names, enumeration values, defaults). Over-counted on purpose: the
      keywords count too, and none of our callers' documents carries a DTD.

    * entity references (`&name;`) in text and attribute values: with
      `dtd: :none` an undefined one stops xmerl, but only after interning it.

  Name characters outside ASCII count as name characters: xmerl interns any
  name whose characters are all Latin-1, so `<é1/>` is a name like `<e1/>`.

  ## Encodings

  The scan reads bytes as ASCII-compatible text, but xmerl transcodes first:
  it autodetects UTF-16 and UCS-4 (with or without a byte-order mark) and
  honors a declared `encoding`. In UTF-16 every `<` sits next to a `0x00`, so
  the scan would see no names at all while xmerl interned every one. The guard
  therefore refuses, before scanning:

    * a UTF-16 byte-order mark (`FE FF` / `FF FE`);
    * any `0x00` byte — never legal in XML 1.0, and present in every UTF-16
      and UCS-4 document whatever its byte order;
    * a declared `encoding` other than UTF-8, US-ASCII or ISO-8859-1/-15 (and
      the aliases xmerl accepts for them), compared case-insensitively in
      ASCII as xmerl does.

  Those refusals are `{:error, {:malformed_xml, reason}}`, the shape every
  caller already gives a document xmerl cannot read.
  """

  # Characters XML 1.0 cannot represent. `\\t`, `\\n` and `\\r` are deliberately
  # not in the class — they are legal, and are escaped rather than dropped.
  @illegal ~r/[\x{0000}-\x{0008}\x{000B}\x{000C}\x{000E}-\x{001F}\x{FFFE}\x{FFFF}]/u

  # The encodings whose bytes the scan reads correctly: ASCII-compatible and one
  # byte per `<`. Each alias is one `xmerl_ucs:to_unicode/2` accepts for it.
  @single_byte_encodings ~w(
    utf-8
    us-ascii ascii us ansi_x3.4-1968 ansi_x3.4-1986 iso-ir-6 iso_646.irv:1991
    iso646-us ibm367 cp367 csascii
    iso-8859-1 iso_8859-1 iso_8859-1:1987 iso-ir-100 latin1 l1 ibm819 cp819
    csisolatin1
    iso-8859-15 iso_8859-15 latin9
  )

  # Legitimate XLIFF (~20) and WXR (~40) vocabularies are tiny; headroom covers
  # vendor / plugin extensions without letting a crafted document mint tens of
  # thousands of permanent atoms.
  @default_max_names 512

  @doc "Default distinct-name ceiling for `check_name_budget/2`."
  @spec max_names() :: pos_integer()
  def max_names, do: @default_max_names

  @doc "Escape a value for XML element text."
  @spec escape(term()) :: String.t()
  def escape(value), do: value |> entities() |> String.replace("\r", "&#13;")

  @doc "Escape a value for an XML attribute value (adds tab/newline/CR refs)."
  @spec escape_attribute(term()) :: String.t()
  def escape_attribute(value) do
    value
    |> entities()
    |> String.replace("\r", "&#13;")
    |> String.replace("\n", "&#10;")
    |> String.replace("\t", "&#9;")
  end

  @doc """
  Refuse XML that would intern more than `max` distinct element/attribute
  names under xmerl (#1105).

  Returns `:ok`, `{:error, {:too_many_names, observed, max}}`, or
  `{:error, {:malformed_xml, reason}}` for input in an encoding the scan cannot
  read (see "Encodings" above). Must run **before** `SweetXml.parse` /
  `:xmerl_scan`.
  """
  @spec check_name_budget(binary(), pos_integer()) ::
          :ok
          | {:error, {:too_many_names, pos_integer(), pos_integer()}}
          | {:error, {:malformed_xml, :nul_byte | {:unsupported_encoding, String.t()}}}
  def check_name_budget(xml, max \\ @default_max_names)
      when is_binary(xml) and is_integer(max) and max > 0 do
    with :ok <- check_bytes(xml),
         {:ok, _names} <- scan_names(xml, 0, %{}, max) do
      :ok
    else
      {:error, count} when is_integer(count) -> {:error, {:too_many_names, count, max}}
      {:error, reason} -> {:error, {:malformed_xml, reason}}
    end
  end

  defp check_bytes(<<0xFE, 0xFF, _rest::binary>>),
    do: {:error, {:unsupported_encoding, "utf-16be"}}

  defp check_bytes(<<0xFF, 0xFE, _rest::binary>>),
    do: {:error, {:unsupported_encoding, "utf-16le"}}

  defp check_bytes(xml) do
    case :binary.match(xml, <<0>>) do
      :nomatch -> :ok
      _found -> {:error, :nul_byte}
    end
  end

  # `"` and `'` are escaped alongside the three that matter in element text so
  # that one function is safe in both contexts — a serializer must not depend on
  # a validation elsewhere staying shaped as it is.
  defp entities(value) do
    value
    |> to_string()
    |> String.replace(@illegal, "")
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  defp scan_names(xml, offset, names, _max) when byte_size(xml) <= offset, do: {:ok, names}

  defp scan_names(xml, offset, names, max) do
    size = byte_size(xml)

    case :binary.match(xml, "<", scope: {offset, size - offset}) do
      :nomatch ->
        put_references(xml, offset, size, names, max)

      {lt, 1} ->
        with {:ok, names} <- put_references(xml, offset, lt, names, max) do
          continue_after_lt(xml, lt + 1, names, max, size)
        end
    end
  end

  # `&name;` between `from` and `stop` (text, or a whole attribute value).
  # Character references (`&#…;`) intern nothing and are skipped.
  defp put_references(_xml, from, stop, names, _max) when from >= stop, do: {:ok, names}

  defp put_references(xml, from, stop, names, max) do
    case :binary.match(xml, "&", scope: {from, stop - from}) do
      :nomatch ->
        {:ok, names}

      {amp, 1} ->
        put_reference(read_name(xml, amp + 1), xml, stop, names, max)
    end
  end

  defp put_reference({nil, next}, xml, stop, names, max),
    do: put_references(xml, next, stop, names, max)

  defp put_reference({name, next}, xml, stop, names, max) do
    with {:ok, names} <- put_name(names, name, max) do
      put_references(xml, next, stop, names, max)
    end
  end

  defp continue_after_lt(_xml, rest_off, names, _max, size) when rest_off >= size,
    do: {:ok, names}

  defp continue_after_lt(xml, rest_off, names, max, _size) do
    case :binary.at(xml, rest_off) do
      ?! -> continue(read_bang(xml, rest_off + 1, names, max), xml, max)
      ?? -> continue(read_pi(xml, rest_off + 1, names, max), xml, max)
      _ -> continue(read_tag(xml, rest_off, names, max), xml, max)
    end
  end

  defp continue({:ok, names, next}, xml, max), do: scan_names(xml, next, names, max)
  defp continue({:error, _} = err, _xml, _max), do: err

  # Comments `<!-- … -->` and CDATA `<![CDATA[ … ]]>` are skipped: xmerl
  # interns nothing in them. Every other `<!…>` — DOCTYPE above all — is read
  # token by token.
  defp read_bang(xml, offset, names, max) do
    size = byte_size(xml)

    cond do
      comment_start?(xml, offset, size) ->
        {:ok, names, match_or_eof(xml, "-->", offset + 2, size)}

      cdata_start?(xml, offset, size) ->
        {:ok, names, match_or_eof(xml, "]]>", offset + 7, size)}

      true ->
        read_declaration(xml, offset, names, max, 0)
    end
  end

  # A DOCTYPE and its internal subset: xmerl interns the root name, every
  # ELEMENT / ATTLIST / NOTATION name, enumeration values, and ID / IDREF /
  # ENTITY defaults. Rather than follow the DTD grammar, count every name-char
  # run and every quoted literal until the `>` that closes the declaration
  # outside `[…]`. Comments and PIs inside the subset are handled as they are
  # outside it, so a quote in a comment cannot swallow the declarations after
  # it.
  defp read_declaration(xml, offset, names, _max, _depth) when offset >= byte_size(xml),
    do: {:ok, names, byte_size(xml)}

  defp read_declaration(xml, offset, names, max, depth) do
    case :binary.at(xml, offset) do
      ?> when depth == 0 ->
        {:ok, names, offset + 1}

      ?[ ->
        read_declaration(xml, offset + 1, names, max, depth + 1)

      ?] ->
        read_declaration(xml, offset + 1, names, max, if(depth > 0, do: depth - 1, else: 0))

      ?< ->
        read_subset_markup(xml, offset + 1, names, max, depth)

      quote when quote in [?", ?'] ->
        {literal, next} = read_quoted(xml, offset)
        declaration_token(put_name(names, literal, max), xml, next, max, depth)

      c ->
        if name_char?(c) do
          stop = name_end(xml, offset + 1, byte_size(xml))
          token = binary_part(xml, offset, stop - offset)
          declaration_token(put_name(names, token, max), xml, stop, max, depth)
        else
          read_declaration(xml, offset + 1, names, max, depth)
        end
    end
  end

  defp declaration_token({:ok, names}, xml, next, max, depth),
    do: read_declaration(xml, next, names, max, depth)

  defp declaration_token({:error, _} = err, _xml, _next, _max, _depth), do: err

  defp read_subset_markup(xml, offset, names, max, depth) do
    size = byte_size(xml)

    cond do
      offset + 3 <= size and binary_part(xml, offset, 3) == "!--" ->
        read_declaration(xml, match_or_eof(xml, "-->", offset + 3, size), names, max, depth)

      offset < size and :binary.at(xml, offset) == ?? ->
        case read_pi(xml, offset + 1, names, max) do
          {:ok, names, next} -> read_declaration(xml, next, names, max, depth)
          {:error, _} = err -> err
        end

      true ->
        read_declaration(xml, offset, names, max, depth)
    end
  end

  # `<?target …?>`: xmerl interns the target. The XML declaration's target is
  # the reserved `xml`, but its `encoding` value is interned as the charset.
  defp read_pi(xml, offset, names, max) do
    stop = match_or_eof(xml, "?>", offset, byte_size(xml))

    case read_name(xml, offset) do
      {nil, _} ->
        {:ok, names, stop}

      {target, after_target} ->
        with {:ok, names} <- put_name(names, target, max),
             {:ok, names} <- put_encoding(names, target, xml, after_target, stop, max) do
          {:ok, names, stop}
        end
    end
  end

  defp put_encoding(names, "xml", xml, from, stop, max) do
    case declared_encoding(xml, from, stop) do
      nil ->
        {:ok, names}

      value ->
        if String.downcase(value, :ascii) in @single_byte_encodings,
          do: put_name(names, value, max),
          else: {:error, {:unsupported_encoding, value}}
    end
  end

  defp put_encoding(names, _target, _xml, _from, _stop, _max), do: {:ok, names}

  # Walks the declaration's `name="value"` pairs as xmerl does, so the word
  # `encoding` inside another pair's value is not mistaken for the pair. A
  # pair that doesn't parse ends the walk: xmerl refuses the declaration there.
  defp declared_encoding(xml, offset, stop) do
    case read_name(xml, skip_ws(xml, offset)) do
      {name, after_name} when is_binary(name) and after_name < stop ->
        case {name, read_attribute_value(xml, skip_ws(xml, after_name))} do
          {"encoding", {value, _next}} -> value
          {_other, {nil, _next}} -> nil
          {_other, {_value, next}} -> declared_encoding(xml, next, stop)
        end

      _ ->
        nil
    end
  end

  defp comment_start?(xml, offset, size),
    do: offset + 2 <= size and binary_part(xml, offset, 2) == "--"

  defp cdata_start?(xml, offset, size),
    do: offset + 7 <= size and binary_part(xml, offset, 7) == "[CDATA["

  defp match_or_eof(xml, needle, from, size) do
    case :binary.match(xml, needle, scope: {from, size - from}) do
      {at, len} -> at + len
      :nomatch -> size
    end
  end

  defp read_tag(xml, offset, names, max) do
    size = byte_size(xml)
    # Closing tags share the same name table as opening ones.
    name_off = if offset < size and :binary.at(xml, offset) == ?/, do: offset + 1, else: offset

    case read_name(xml, name_off) do
      {nil, next} ->
        {:ok, names, next}

      {name, after_name} ->
        with {:ok, names} <- put_name(names, name, max) do
          read_attributes(xml, after_name, names, max)
        end
    end
  end

  defp read_attributes(xml, offset, names, max) do
    size = byte_size(xml)
    offset = skip_ws(xml, offset)

    cond do
      offset >= size ->
        {:ok, names, offset}

      :binary.at(xml, offset) in [?>, ?/] ->
        {:ok, names, match_or_eof(xml, ">", offset, size)}

      true ->
        read_next_attribute(xml, offset, names, max)
    end
  end

  defp read_next_attribute(xml, offset, names, max) do
    case read_name(xml, offset) do
      {nil, next} when next == offset ->
        # Not a name and not a tag end — skip one byte so a malformed tag
        # cannot spin the scanner.
        read_attributes(xml, offset + 1, names, max)

      {nil, next} ->
        {:ok, names, next}

      {attr, after_attr} ->
        {value, after_value} = read_attribute_value(xml, skip_ws(xml, after_attr))

        with {:ok, names} <- put_name(names, attr, max),
             {:ok, names} <- put_namespace(names, attr, value, max),
             {:ok, names} <- put_value_references(names, value, max) do
          read_attributes(xml, after_value, names, max)
        end
    end
  end

  # xmerl interns a namespace declaration's value as the namespace URI
  # (`xmerl_scan:check_namespace/4`), whether or not the parse is namespace
  # conformant. The raw value is counted: entity and character references are
  # expanded before interning, which can only make two raw values one atom.
  defp put_namespace(names, "xmlns", value, max) when is_binary(value),
    do: put_name(names, value, max)

  defp put_namespace(names, "xmlns:" <> _prefix, value, max) when is_binary(value),
    do: put_name(names, value, max)

  defp put_namespace(names, _attr, _value, _max), do: {:ok, names}

  defp put_value_references(names, value, max) when is_binary(value),
    do: put_references(value, 0, byte_size(value), names, max)

  defp put_value_references(names, nil, _max), do: {:ok, names}

  # `offset` is where `=` should be. Returns the value (`nil` when there is no
  # `= value`) and the offset after it.
  defp read_attribute_value(xml, offset) do
    size = byte_size(xml)

    if offset < size and :binary.at(xml, offset) == ?= do
      read_value_after_equals(xml, skip_ws(xml, offset + 1), size)
    else
      {nil, offset}
    end
  end

  defp read_value_after_equals(xml, offset, size) do
    if offset < size and :binary.at(xml, offset) in [?", ?'] do
      read_quoted(xml, offset)
    else
      # Unquoted value — advance to whitespace or tag end.
      stop = skip_unquoted(xml, offset)
      {binary_part(xml, offset, stop - offset), stop}
    end
  end

  # `offset` is at the opening quote. An unterminated literal runs to the end.
  defp read_quoted(xml, offset) do
    size = byte_size(xml)
    quote = :binary.at(xml, offset)

    case :binary.match(xml, <<quote>>, scope: {offset + 1, size - offset - 1}) do
      {close, 1} -> {binary_part(xml, offset + 1, close - offset - 1), close + 1}
      :nomatch -> {binary_part(xml, offset + 1, size - offset - 1), size}
    end
  end

  defp skip_unquoted(xml, offset) do
    size = byte_size(xml)

    Enum.reduce_while(offset..(size - 1)//1, offset, fn i, _acc ->
      case :binary.at(xml, i) do
        c when c in [?\s, ?\t, ?\n, ?\r, ?>, ?/] -> {:halt, i}
        _ -> {:cont, i + 1}
      end
    end)
  end

  defp skip_ws(xml, offset) do
    size = byte_size(xml)

    Enum.reduce_while(offset..(size - 1)//1, offset, fn i, _acc ->
      case :binary.at(xml, i) do
        c when c in [?\s, ?\t, ?\n, ?\r] -> {:cont, i + 1}
        _ -> {:halt, i}
      end
    end)
  end

  # XML Name: start with letter / `_` / `:`, continue with those plus digits / `-` / `.`.
  # Kept deliberately loose — the budget, not the grammar, is the defence. Any
  # byte of a multi-byte UTF-8 character is a name character: xmerl interns a
  # name made of Latin-1 letters (`<é1/>`) exactly as it does an ASCII one.
  defp read_name(xml, offset) do
    size = byte_size(xml)

    if offset >= size do
      {nil, offset}
    else
      case :binary.at(xml, offset) do
        c when c in [?_, ?:] or (c >= ?A and c <= ?Z) or (c >= ?a and c <= ?z) or c >= 0x80 ->
          stop = name_end(xml, offset + 1, size)
          {binary_part(xml, offset, stop - offset), stop}

        _ ->
          {nil, offset}
      end
    end
  end

  defp name_end(_xml, i, size) when i >= size, do: size

  defp name_end(xml, i, size) do
    if name_char?(:binary.at(xml, i)), do: name_end(xml, i + 1, size), else: i
  end

  defp name_char?(c)
       when c in [?_, ?:, ?-, ?.] or (c >= ?A and c <= ?Z) or (c >= ?a and c <= ?z) or
              (c >= ?0 and c <= ?9) or c >= 0x80,
       do: true

  defp name_char?(_c), do: false

  # The distinct-name set is a plain map, not a `MapSet`, and that is a dialyzer
  # constraint rather than a style choice (#599 family). On Elixir 1.20+ a
  # MapSet's internal is the opaque `:sets.set/1`; opacity survives a *contract*
  # but not a success typing, so the untyped `put_name/3` here infers the
  # unrolled `{:set, …} | %{_ => []}` union for its return. Feeding that back
  # into the `scan_names/4` accumulator on the next iteration then trips
  # `call_without_opaque` under OTP 29 (invisible to OTP 27's dialyzer). The
  # build-once-at-the-end shape used elsewhere cannot apply: the budget has to
  # be enforced *during* the scan, before a crafted document is fully read.
  # `map_size/1` is O(1) like `MapSet.size/1`, and `:sets` v2 stores exactly
  # this shape underneath, so behaviour and cost are unchanged.
  defp put_name(names, name, max) do
    names = Map.put(names, name, [])
    count = map_size(names)

    if count > max do
      {:error, count}
    else
      {:ok, names}
    end
  end
end
