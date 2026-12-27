defmodule KilnCMS.Forms.Files.OfficePackage do
  @moduledoc """
  Whether a zip archive a visitor sent is a `.docx`, `.xlsx` or `.pptx` that is
  safe to keep: no macros, nothing encrypted, and an archive that reads the same
  to every program (part of #2263).

  Stricter than `KilnCMS.DocumentProcessor`, which an editor's upload goes
  through and which accepts macro-enabled files. Written in Elixir on the raw
  bytes, because this runs before the malware scan, and `:zip` shows no entry's
  flags and can't inflate one part with a limit.

  ## Which format, and macros

  `[Content_Types].xml` declares the type of the main part, and that is what an
  Office program goes by: it runs macros only in a file whose main part is of a
  macro-enabled type. So the file must declare the plain main type of exactly one
  format, wherever its main part is (Word for the web calls it
  `word/document2.xml`). A `.docm` renamed `.docx` doesn't. Beside that, any part
  or type that has to do with macros refuses the file: `vbaProject.bin` and
  `vbaData.xml` in any folder and any case, and a declared type that names
  `macroEnabled`, `vbaProject`, `vbaData` or a macro sheet, an embedded document's
  included.

  The types are searched as text, so the part must be text that can hide
  nothing: UTF-8 and declared as nothing else, with no declaration, comment, CDATA section or character
  reference. No Office program writes any of those in it.

  ## The archive

  One directory, that ends right where the end record begins, and entries that
  fill the file before it with nothing in between; the same name, method and sizes
  in both headers of an entry; plain relative names, no two
  entries whose names differ only in case; stored or deflated. Zip64 records are
  read, as some spreadsheet libraries always write them. Another program could
  read anything else another way than this did.
  """

  @main_types %{
    "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml" => ".docx",
    "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml" => ".xlsx",
    "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml" =>
      ".pptx"
  }

  @content_types "[content_types].xml"
  # Real ones are a few KB; a workbook with thousands of parts, a few hundred.
  @max_content_types_bytes 1_000_000
  @max_entries 10_000
  # What the entries say they unpack to, all together. Nothing here unpacks
  # them, but whoever opens the file does.
  @max_unpacked_bytes 500_000_000

  @macro_parts ~w(vbaproject.bin vbadata.xml)
  @macro_types ~w(macroenabled vbaproject vbadata macrosheet)

  @type reason :: :macros | :encrypted | :unsupported_type

  @doc "The extension of the package `bytes`, or why it is refused."
  @spec check(binary()) :: {:ok, String.t()} | {:error, reason()}
  def check(bytes) when is_binary(bytes) do
    with {:ok, entries} <- entries(bytes),
         :ok <- no_macro_parts(entries),
         {:ok, xml} <- content_types(bytes, entries),
         :ok <- plain_text(xml) do
      main_type(String.downcase(xml))
    end
  end

  # ── The archive's directory ────────────────────────────────────────────────

  # End record: signature, disk numbers, entry counts, directory size and
  # offset, comment.
  @end_size 22

  defp entries(bytes) do
    with {:ok, directory, count, limit} <- directory(bytes),
         {:ok, entries} <- walk(directory, bytes, limit, []),
         true <- length(entries) == count and count in 1..@max_entries,
         names = Enum.map(entries, & &1.name),
         true <- length(Enum.uniq(names)) == count,
         true <- entries |> Enum.map(& &1.size) |> Enum.sum() <= @max_unpacked_bytes,
         true <- no_gaps?(Enum.sort_by(entries, & &1.offset), 0, limit) do
      {:ok, entries}
    else
      {:error, :encrypted} -> {:error, :encrypted}
      _malformed -> {:error, :unsupported_type}
    end
  end

  # No comment, so the record is the file's last 22 bytes and there is no
  # second place to look for one.
  defp directory(bytes) when byte_size(bytes) > @end_size do
    at = byte_size(bytes) - @end_size

    with <<"PK", 5, 6, 0::32, count::little-16, count::little-16, size::little-32,
           offset::little-32, 0::16>> <- binary_part(bytes, at, @end_size),
         {:ok, count, size, offset, at} <- zip64_end(bytes, at, {count, size, offset}),
         true <- offset + size == at do
      {:ok, binary_part(bytes, offset, size), count, offset}
    else
      _other -> :error
    end
  end

  defp directory(_bytes), do: :error

  # The zip64 end record (56 bytes) and the 20 bytes that point at it, between
  # the directory and the end record. A value the end record gives as well must
  # be the same; one it leaves to this record is all ones there.
  defp zip64_end(bytes, at, {count, size, offset}) when at > 76 do
    record_at = at - 76

    case binary_part(bytes, record_at, 76) do
      <<"PK", 6, 6, 44::little-64, _versions::32, 0::64, count64::little-64, count64::little-64,
        size64::little-64, offset64::little-64, "PK", 6, 7, 0::32, ^record_at::little-64,
        1::little-32>>
      when count in [count64, 0xFFFF] and size in [size64, 0xFFFFFFFF] and
             offset in [offset64, 0xFFFFFFFF] ->
        {:ok, count64, size64, offset64, record_at}

      _no_zip64 ->
        {:ok, count, size, offset, at}
    end
  end

  defp zip64_end(_bytes, at, {count, size, offset}), do: {:ok, count, size, offset, at}

  defp walk(<<>>, _bytes, _limit, entries), do: {:ok, entries}

  defp walk(
         <<"PK", 1, 2, _versions::32, flags::little-16, method::little-16, _time::32, _crc::32,
           packed::little-32, size::little-32, name_size::little-16, extra_size::little-16,
           comment_size::little-16, 0::16, _internal::16, _external::32, offset::little-32,
           name::binary-size(name_size), extra::binary-size(extra_size),
           _comment::binary-size(comment_size), rest::binary>>,
         bytes,
         limit,
         entries
       ) do
    with :ok <- readable(flags, method),
         {:ok, [size, packed, offset]} <- zip64_sizes([size, packed, offset], extra),
         true <- plain_name?(name),
         true <- method == 8 or packed == size,
         {:ok, at, streamed?} <- local_entry(bytes, offset, {name, method, size, packed}),
         true <- at + packed <= limit do
      entry = %{
        name: fold(name),
        method: method,
        offset: offset,
        at: at,
        packed: packed,
        size: size,
        streamed?: streamed?
      }

      walk(rest, bytes, limit, [entry | entries])
    else
      {:error, :encrypted} -> {:error, :encrypted}
      _malformed -> :error
    end
  end

  defp walk(_malformed, _bytes, _limit, _entries), do: :error

  # The values the directory leaves to the entry's zip64 field are all ones,
  # and that field holds them in this order.
  defp zip64_sizes(values, extra) do
    if 0xFFFFFFFF in values do
      with {:ok, field} <- extra_field(extra, 1), do: fill(values, field, [])
    else
      {:ok, values}
    end
  end

  defp fill([], _field, done), do: {:ok, Enum.reverse(done)}

  defp fill([0xFFFFFFFF | values], <<value::little-64, field::binary>>, done),
    do: fill(values, field, [value | done])

  defp fill([0xFFFFFFFF | _values], _short, _done), do: :error
  defp fill([value | values], field, done), do: fill(values, field, [value | done])

  defp extra_field(<<id::little-16, size::little-16, field::binary-size(size), _::binary>>, id),
    do: {:ok, field}

  defp extra_field(<<_id::16, size::little-16, _field::binary-size(size), rest::binary>>, id),
    do: extra_field(rest, id)

  defp extra_field(_none, _id), do: :error

  # The entry's own header, which some programs trust over the directory: it
  # has to say the same. With bit 3 the sizes come after the data, and this
  # header may leave them out.
  defp local_entry(bytes, offset, {name, method, size, packed})
       when offset + 30 <= byte_size(bytes) do
    with <<"PK", 3, 4, _version::16, flags::little-16, ^method::little-16, _time::32, _crc::32,
           local_packed::little-32, local_size::little-32, name_size::little-16,
           extra_size::little-16>> <- binary_part(bytes, offset, 30),
         :ok <- readable(flags, method),
         streamed? = Bitwise.band(flags, 8) != 0,
         at = offset + 30 + name_size + extra_size,
         true <- name_size == byte_size(name) and at <= byte_size(bytes),
         ^name <- binary_part(bytes, offset + 30, name_size),
         extra = binary_part(bytes, offset + 30 + name_size, extra_size),
         true <- same_sizes?(streamed?, [local_size, local_packed], [size, packed], extra) do
      {:ok, at, streamed?}
    else
      {:error, :encrypted} -> {:error, :encrypted}
      _malformed -> :error
    end
  end

  defp local_entry(_bytes, _offset, _entry), do: :error

  defp same_sizes?(true, local, sizes, _extra) do
    local
    |> Enum.zip(sizes)
    |> Enum.all?(fn {local, size} -> local in [0, size, 0xFFFFFFFF] end)
  end

  defp same_sizes?(false, local, sizes, extra), do: zip64_sizes(local, extra) == {:ok, sizes}

  # From the first byte to the directory. After a streamed entry's data come its
  # checksum and sizes, 4 or 8 bytes each, with or without a signature.
  defp no_gaps?([], at, limit), do: at == limit

  defp no_gaps?([%{offset: at} = entry | rest], at, limit) do
    data_end = entry.at + entry.packed
    next = with [%{offset: offset} | _more] <- rest, do: offset
    next = if next == [], do: limit, else: next
    after_data = next - data_end

    if after_data in if(entry.streamed?, do: [12, 16, 20, 24], else: [0]),
      do: no_gaps?(rest, next, limit),
      else: false
  end

  defp no_gaps?(_gap_or_overlap, _at, _limit), do: false

  # Bits 0, 6 and 13 say encrypted, strongly encrypted, and with the directory
  # masked. Methods 0 and 8 are stored and deflated.
  defp readable(flags, _method) when Bitwise.band(flags, 0x2041) != 0, do: {:error, :encrypted}
  defp readable(_flags, method) when method in [0, 8], do: :ok
  defp readable(_flags, _method), do: :error

  # Part names compare without case. A backslash is a folder to Windows.
  # Only ASCII letters: a name needn't be UTF-8.
  defp fold(name), do: name |> String.downcase(:ascii) |> String.replace("\\", "/")

  # Relative, and with no part some programs would drop. A folder ends in "/".
  defp plain_name?(name) do
    segments = name |> fold() |> String.trim_trailing("/") |> String.split("/")
    not String.contains?(name, <<0>>) and Enum.all?(segments, &(&1 not in ["", ".", ".."]))
  end

  # ── Macros ─────────────────────────────────────────────────────────────────

  defp no_macro_parts(entries) do
    if Enum.any?(entries, &((&1.name |> String.split("/") |> List.last()) in @macro_parts)),
      do: {:error, :macros},
      else: :ok
  end

  defp content_types(bytes, entries) do
    with %{} = entry <- Enum.find(entries, &(&1.name == @content_types)),
         {:ok, xml} <- unpack(entry.method, binary_part(bytes, entry.at, entry.packed)),
         true <- byte_size(xml) == entry.size do
      {:ok, xml}
    else
      _missing_or_unreadable -> {:error, :unsupported_type}
    end
  end

  defp unpack(0, data) when byte_size(data) <= @max_content_types_bytes, do: {:ok, data}
  defp unpack(0, _data), do: :error

  defp unpack(8, data) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, -15)

      with {:ok, xml} <- inflate(z, :zlib.safeInflate(z, data), [], 0) do
        # Raises unless the data went on to its own end.
        :zlib.inflateEnd(z)
        {:ok, xml}
      end
    rescue
      # Not deflate data.
      _error in ErlangError -> :error
    after
      :zlib.close(z)
    end
  end

  # A few KB at a time, and no further than the limit, whatever size the
  # archive declares.
  defp inflate(z, {status, output}, acc, size) do
    size = size + IO.iodata_length(output)

    cond do
      size > @max_content_types_bytes -> :error
      status == :finished -> {:ok, IO.iodata_to_binary([acc, output])}
      true -> inflate(z, :zlib.safeInflate(z, []), [acc, output], size)
    end
  end

  defp plain_text(xml) do
    if String.valid?(xml) and not String.contains?(xml, ["<!", "&#", <<0>>]) and
         not (xml =~ ~r/<\?xml[^>]*encoding\s*=\s*["'](?!utf-8["'])/i),
       do: :ok,
       else: {:error, :unsupported_type}
  end

  defp main_type(xml) do
    declared =
      for {type, ext} <- @main_types,
          String.contains?(xml, [~s("#{type}"), ~s('#{type}')]),
          do: ext

    case {String.contains?(xml, @macro_types), declared} do
      {true, _declared} -> {:error, :macros}
      {false, [ext]} -> {:ok, ext}
      {false, _none_or_several} -> {:error, :unsupported_type}
    end
  end
end
