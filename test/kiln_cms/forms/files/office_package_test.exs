defmodule KilnCMS.Forms.Files.OfficePackageTest do
  @moduledoc """
  Which Office files a form may take (part of #2263): the ordinary output of
  Office programs is let through, and a macro or an encrypted file isn't,
  whatever it is called and wherever the macro is.
  """
  use ExUnit.Case, async: true

  import KilnCMS.OfficeFixtures

  alias KilnCMS.Forms.Files.OfficePackage

  defp types_part(xml), do: %{name: "[Content_Types].xml", data: xml}

  defp docx_types(more), do: content_types(main_type(".docx"), more)
  defp with_types(xml), do: zip([{"[Content_Types].xml", xml}, {"word/document.xml", "<d/>"}])

  # Sets `flag` in every local (`PK\x03\x04`) and directory (`PK\x01\x02`) header.
  defp flagged(bytes, flag) do
    bytes
    |> replace_flags(<<"PK", 3, 4>>, 6, flag)
    |> replace_flags(<<"PK", 1, 2>>, 8, flag)
  end

  defp replace_flags(bytes, signature, offset, flag) do
    bytes
    |> :binary.matches(signature)
    |> Enum.reduce(bytes, fn {at, 4}, bytes ->
      <<head::binary-size(^at + ^offset), flags::little-16, rest::binary>> = bytes
      <<head::binary, Bitwise.bor(flags, flag)::little-16, rest::binary>>
    end)
  end

  describe "accepts" do
    test "a file of each format" do
      for ext <- ~w(.docx .xlsx .pptx), do: assert(OfficePackage.check(office(ext)) == {:ok, ext})
    end

    test "a main part under another name, as Word for the web writes" do
      types =
        ~s(<Types><Override PartName="/word/document2.xml" ContentType="#{main_type(".docx")}"/></Types>)

      assert OfficePackage.check(
               zip([{"[Content_Types].xml", types}, {"word/document2.xml", "<d/>"}])
             ) == {:ok, ".docx"}
    end

    test "a byte order mark, folder entries and an embedded workbook" do
      more =
        ~s(<Default Extension="xlsx" ContentType="application/vnd.openxmlformats-) <>
          ~s(officedocument.spreadsheetml.sheet"/>)

      bytes =
        zip([
          {"[Content_Types].xml", "\uFEFF" <> docx_types(more)},
          {"word/", ""},
          {"word/document.xml", "<d/>"},
          {"word/embeddings/book.xlsx", office(".xlsx")}
        ])

      assert OfficePackage.check(bytes) == {:ok, ".docx"}
    end

    test "entries whose sizes follow the data, as a program that streams writes them" do
      for after_data <- [12, 16, 20, 24] do
        part = %{
          name: "[Content_Types].xml",
          data: docx_types(""),
          flags: 8,
          local_size: 0,
          after_data: :binary.copy("x", after_data)
        }

        assert OfficePackage.check(raw_zip([part])) == {:ok, ".docx"}
      end
    end

    test "a hand-written archive, the control for those refused below" do
      assert OfficePackage.check(raw_zip([types_part(docx_types(""))])) == {:ok, ".docx"}
    end
  end

  describe "refuses macros" do
    test "in a macro-enabled file with a plain name" do
      for type <- [
            "application/vnd.ms-word.document.macroEnabled.main+xml",
            "application/vnd.ms-excel.sheet.macroEnabled.main+xml",
            "application/vnd.ms-word.template.macroEnabledTemplate.main+xml"
          ],
          do: assert(OfficePackage.check(with_types(content_types(type))) == {:error, :macros})
    end

    test "in a part of any name's case and folder" do
      for name <-
            ~w(word/vbaProject.bin VBAPROJECT.BIN xl/a/b/vbaproject.bin word/vbaData.xml) ++
              ["word\\vbaProject.bin"] do
        assert OfficePackage.check(office(".docx", [{name, "x"}])) == {:error, :macros}
      end

      # A folder whose name isn't UTF-8.
      parts = [types_part(docx_types("")), %{name: <<0xFF, "/vbaProject.bin">>, data: "x"}]
      assert OfficePackage.check(raw_zip(parts)) == {:error, :macros}
    end

    test "declared for a part of another name, or an embedded file" do
      for type <- [
            "application/vnd.ms-office.vbaProject",
            "application/vnd.ms-excel.sheet.macroEnabled.12",
            "application/vnd.ms-excel.macrosheet+xml"
          ] do
        more = ~s(<Default Extension="bin" ContentType="#{type}"/>)
        assert OfficePackage.check(with_types(docx_types(more))) == {:error, :macros}
      end
    end
  end

  test "refuses an encrypted entry" do
    for flag <- [0x0001, 0x0040, 0x2000],
        do: assert(OfficePackage.check(flagged(office(".docx"), flag)) == {:error, :encrypted})
  end

  describe "refuses as unsupported" do
    test "a zip that is no Office file, or says it is two" do
      both = ~s(<Override PartName="/x" ContentType="#{main_type(".xlsx")}"/>)

      for bytes <- [
            zip([{"readme.txt", "hi"}]),
            with_types("<Types/>"),
            with_types(docx_types(both)),
            "PK" <> <<3, 4>> <> "not a zip",
            ""
          ],
          do: assert(OfficePackage.check(bytes) == {:error, :unsupported_type})
    end

    test "a type list that could hide something" do
      docx = main_type(".docx")

      for xml <- [
            docx_types("<!-- x -->"),
            "<!DOCTYPE a>" <> docx_types(""),
            docx_types(~s(<Default Extension="bin" ContentType="&#118;baProject"/>)),
            String.replace(docx_types(""), "UTF-8", "UTF-7"),
            :unicode.characters_to_binary(content_types(docx), :utf8, {:utf16, :little})
          ],
          do: assert(OfficePackage.check(with_types(xml)) == {:error, :unsupported_type})
    end

    test "two parts whose names differ only in case" do
      bytes = office(".docx", [{"[content_types].XML", "<Types/>"}])
      assert OfficePackage.check(bytes) == {:error, :unsupported_type}
    end

    test "bytes after the archive, or an entry the two headers disagree on" do
      assert OfficePackage.check(office(".docx") <> "more") == {:error, :unsupported_type}

      # The first local header, not the directory's.
      renamed = String.replace(office(".docx"), "_rels/.rels", "word/x.xml_", global: false)
      assert OfficePackage.check(renamed) == {:error, :unsupported_type}
    end

    test "a type list another program could read otherwise" do
      plain = docx_types("")
      macros = content_types("application/vnd.ms-word.document.macroEnabled.main+xml")
      types = types_part(plain)

      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :default, :deflated, -15, 8, :default)
      first = IO.iodata_to_binary(:zlib.deflate(z, plain, :sync))
      rest = IO.iodata_to_binary(:zlib.deflate(z, macros, :finish))
      :zlib.close(z)

      cut = %{types | data: first <> rest}
      cut = Map.merge(cut, %{method: 8, packed: byte_size(first), size: byte_size(plain)})

      for parts <- [
            # Only the first block of the data, by the directory.
            [cut],
            [Map.put(cut, :flags, 8)],
            # The data ends there, and the stream doesn't.
            [%{cut | data: first}],
            # Stored, and longer than it is.
            [Map.merge(types, %{data: plain <> macros, packed: byte_size(plain)})],
            [Map.put(types, :size, byte_size(plain) + 5)],
            [Map.put(types, :local_method, 8)],
            [Map.put(types, :local_size, 7)],
            # Bytes no entry owns.
            [Map.put(types, :after_data, "hidden")],
            [Map.merge(types, %{flags: 8, after_data: "hidden"})]
          ],
          do: assert(OfficePackage.check(raw_zip(parts)) == {:error, :unsupported_type})

      for name <- [
            "[Content_Types].xml\0x",
            "/[Content_Types].xml",
            "./[Content_Types].xml",
            "a//b"
          ] do
        parts = [types, %{name: name, data: macros}]
        assert OfficePackage.check(raw_zip(parts)) == {:error, :unsupported_type}
      end
    end

    test "an archive that says it unpacks to more than anyone wants" do
      bytes = office(".docx")
      [{at, 4} | _rest] = :binary.matches(bytes, <<"PK", 1, 2>>)
      <<head::binary-size(^at + 24), _size::32, rest::binary>> = bytes

      assert OfficePackage.check(<<head::binary, 600_000_000::little-32, rest::binary>>) ==
               {:error, :unsupported_type}
    end

    test "a type list that inflates past its limit" do
      bytes = with_types(docx_types(String.duplicate(" ", 1_100_000)))
      assert OfficePackage.check(bytes) == {:error, :unsupported_type}
    end
  end
end
