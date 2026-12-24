defmodule KilnCMS.OfficeFixtures do
  @moduledoc """
  Small Office files built in the test: only the parts that say what a file is.
  `package/2` takes any part, so a test can add a macro or a wrong type.
  """

  @main %{
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml",
    ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
    ".pptx" =>
      "application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"
  }

  @doc "A file of the format `ext`, with `extra` parts (`{name, bytes}`)."
  @spec office(String.t(), [{String.t(), binary()}]) :: binary()
  def office(ext, extra \\ []) do
    zip([
      {"[Content_Types].xml", content_types(@main[ext])},
      {"_rels/.rels", "<Relationships/>"},
      {main_part(ext), "<document>hello</document>"} | extra
    ])
  end

  @doc "`[Content_Types].xml` with a main part of `type`, and `more` inside it."
  @spec content_types(String.t(), String.t()) :: String.t()
  def content_types(type, more \\ "") do
    ~s(<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n) <>
      ~s(<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">) <>
      ~s(<Default Extension="xml" ContentType="application/xml"/>) <>
      ~s(<Override PartName="/word/document.xml" ContentType="#{type}"/>#{more}</Types>)
  end

  @doc "The type of the main part of an `ext` file."
  @spec main_type(String.t()) :: String.t()
  def main_type(ext), do: @main[ext]

  @doc "A zip archive of `parts`."
  @spec zip([{String.t(), binary()}]) :: binary()
  def zip(parts) do
    files = for {name, bytes} <- parts, do: {String.to_charlist(name), bytes}
    {:ok, {_name, bytes}} = :zip.create(~c"file.zip", files, [:memory])
    bytes
  end

  @doc """
  An archive written by hand, for what `zip/1` can't write. Each part is a map
  with `name` and `data` (as stored), and optionally `method` (0), `size`,
  `local_method`, `local_size`, `flags`, `after_data` and `packed`, which say
  something other than the truth.
  """
  @spec raw_zip([map()]) :: binary()
  def raw_zip(parts) do
    {body, directory} =
      Enum.reduce(parts, {"", ""}, fn part, {body, directory} ->
        method = Map.get(part, :method, 0)
        packed = Map.get(part, :packed, byte_size(part.data))
        size = Map.get(part, :size, packed)
        flags = Map.get(part, :flags, 0)
        local_size = Map.get(part, :local_size, packed)

        local =
          <<"PK", 3, 4, 20::little-16, flags::little-16,
            Map.get(part, :local_method, method)::little-16, 0::32, 0::32, local_size::little-32,
            Map.get(part, :local_size, size)::little-32, byte_size(part.name)::little-16, 0::16,
            part.name::binary, part.data::binary, Map.get(part, :after_data, "")::binary>>

        entry =
          <<"PK", 1, 2, 20::little-16, 20::little-16, flags::little-16, method::little-16, 0::32,
            0::32, packed::little-32, size::little-32, byte_size(part.name)::little-16, 0::16,
            0::16, 0::16, 0::16, 0::32, byte_size(body)::little-32, part.name::binary>>

        {body <> local, directory <> entry}
      end)

    count = length(parts)

    <<body::binary, directory::binary, "PK", 5, 6, 0::32, count::little-16, count::little-16,
      byte_size(directory)::little-32, byte_size(body)::little-32, 0::16>>
  end

  defp main_part(".docx"), do: "word/document.xml"
  defp main_part(".xlsx"), do: "xl/workbook.xml"
  defp main_part(".pptx"), do: "ppt/presentation.xml"
end
