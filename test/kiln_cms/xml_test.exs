defmodule KilnCMS.XmlTest do
  @moduledoc """
  Shared XML helpers — especially the xmerl name-budget guard (#1105).

  ## How "it did not intern the names" is asserted

  These tests used to compare `:erlang.system_info(:atom_count)` before and
  after the call and require the delta to stay under twenty. That counter is
  **VM-global**, so the delta was never the call's own interning: it included
  every atom every other process in the node created meanwhile, and an early
  test runs while the application is still finishing its boot. The number was
  therefore a function of unrelated timing — enlarging the Gettext catalogs was
  enough to take it from single digits to ~39, with the guard provably
  interning nothing (0 atoms, measured on the same call outside ExUnit). Warming
  the path first does not fix it either, because the noise is concurrent rather
  than first-call.

  So the assertion now states the guard's actual contract, which is sharper than
  a threshold and immune to whatever else the node is doing: **the names in the
  rejected document must not exist as atoms afterwards.**
  `String.to_existing_atom/1` answers that exactly, and it is what a leak would
  break — xmerl interns every element and attribute name it parses, so a guard
  that let the document through would make every one of these resolvable.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Destination.S3.Xml, as: S3Xml
  alias KilnCMS.CMS.Xliff.Document
  alias KilnCMS.Portability.WXR
  alias KilnCMS.WXRFixture
  alias KilnCMS.Xml

  # Prefix for the crafted names. Distinctive enough that nothing else in the
  # node could have interned them for its own reasons, which is what makes their
  # absence meaningful.
  @poison "kilnpoisonname"

  # `max + 1` uniquely-named empty tags — one over the budget, so the guard must
  # refuse before xmerl ever sees them.
  defp poison_tags do
    max = Xml.max_names()
    {max, for(i <- 1..(max + 1), into: "", do: "<#{@poison}#{i}/>")}
  end

  # The guard's whole purpose: these names went past the parser and must not have
  # been interned. Sampled at both ends and the middle rather than all of them —
  # xmerl interns as it walks, so a leak cannot show up at #1 and not at #1000.
  defp refute_interned!(max, prefix \\ @poison) do
    for i <- [1, div(max, 2), max + 1] do
      assert_raise ArgumentError, fn -> String.to_existing_atom("#{prefix}#{i}") end
    end
  end

  # Namespace URIs xmerl would intern, one per element: element and attribute
  # names stay at three (`root`, `a`, `xmlns`), so only the values can tip the
  # budget.
  @poison_ns "urn:kilnpoisonns:"

  defp poison_namespaces(count, attr \\ "xmlns") do
    for(i <- 1..count, into: "", do: ~s(<a #{attr}="#{@poison_ns}#{i}"/>))
  end

  # Names for the encoding tests, so a leak there cannot be confused with one
  # from the plain-name tests.
  @poison_enc "kilnpoisonenc"

  defp poison_enc_tags(count \\ Xml.max_names() + 1),
    do: for(i <- 1..count, into: "", do: "<#{@poison_enc}#{i}/>")

  defp encode(text, encoding), do: :unicode.characters_to_binary(text, :utf8, encoding)

  describe "check_name_budget/2" do
    test "accepts a normal document well under the ceiling" do
      xml = ~s(<?xml version="1.0"?><rss><channel><item><title>Hi</title></item></channel></rss>)
      assert :ok = Xml.check_name_budget(xml)
    end

    test "refuses a crafted document of unique tag names before xmerl runs" do
      # One more distinct name than the budget. Built as binaries only — the
      # scan itself must not intern them.
      {max, tags} = poison_tags()
      xml = "<?xml version=\"1.0\"?><root>#{tags}</root>"

      assert {:error, {:too_many_names, count, ^max}} = Xml.check_name_budget(xml)
      assert count == max + 1

      refute_interned!(max)
    end

    test "counts attribute names toward the same budget" do
      max = 5
      # root + four unique attrs already = 5; a sixth attr tipspast.
      xml = ~s(<root a1="1" a2="2" a3="3" a4="4" a5="5"/>)
      assert {:error, {:too_many_names, 6, 5}} = Xml.check_name_budget(xml, max)
    end

    test "ignores names inside comments and CDATA" do
      xml = """
      <root><!-- <poison1/><poison2 a="x"/> --><![CDATA[<poison3/>]]><ok/></root>
      """

      assert :ok = Xml.check_name_budget(xml, 10)
    end
  end

  describe "check_name_budget/2 counts other interned strings" do
    test "refuses many distinct default namespace values before xmerl runs" do
      max = Xml.max_names()
      xml = "<root>#{poison_namespaces(max + 1)}</root>"

      assert {:error, {:too_many_names, count, ^max}} = Xml.check_name_budget(xml)
      assert count == max + 1
      refute_interned!(max, @poison_ns)
    end

    test "counts prefixed namespace declarations too" do
      # `root`, `a`, `xmlns:p` + four URIs = 7.
      xml = "<root>#{poison_namespaces(4, "xmlns:p")}</root>"

      assert {:error, {:too_many_names, 7, 6}} = Xml.check_name_budget(xml, 6)
      assert :ok = Xml.check_name_budget(xml, 7)
    end

    test "counts a namespace declared with single quotes" do
      xml = ~s(<root xmlns='urn:a'><a xmlns='urn:b'/></root>)
      assert {:error, {:too_many_names, 5, 4}} = Xml.check_name_budget(xml, 4)
    end

    test "a repeated namespace value counts once" do
      repeated = for _ <- 1..200, into: "", do: ~s(<a xmlns="urn:same" xmlns:p="urn:same"/>)
      # `root`, `a`, `xmlns`, `xmlns:p`, `urn:same`.
      assert :ok = Xml.check_name_budget("<root>#{repeated}</root>", 5)

      assert {:error, {:too_many_names, 5, 4}} =
               Xml.check_name_budget("<root>#{repeated}</root>", 4)
    end

    test "an ordinary attribute's value is not counted" do
      values = for i <- 1..200, into: "", do: ~s(<a v="value#{i}"/>)
      assert :ok = Xml.check_name_budget("<root>#{values}</root>", 3)
    end

    test "counts processing-instruction targets, in the prolog and in content" do
      prolog = for i <- 1..3, into: "", do: "<?kilnpi#{i} data?>"
      content = for i <- 4..6, into: "", do: "<?kilnpi#{i} data?>"
      xml = "#{prolog}<root>#{content}</root>"

      # Six targets + `root`.
      assert :ok = Xml.check_name_budget(xml, 7)
      assert {:error, {:too_many_names, 7, 6}} = Xml.check_name_budget(xml, 6)
    end

    test "counts the XML declaration's encoding" do
      xml = ~s(<?xml version="1.0" encoding="UTF-8"?><root/>)
      # `xml`, `UTF-8`, `root`.
      assert {:error, {:too_many_names, 3, 2}} = Xml.check_name_budget(xml, 2)
    end

    test "counts names declared in a DOCTYPE internal subset" do
      decls = for i <- 1..10, into: "", do: "<!ELEMENT kilnel#{i} ANY>"
      xml = "<!DOCTYPE root [#{decls}]><root/>"

      assert {:error, {:too_many_names, _, 10}} = Xml.check_name_budget(xml, 10)
    end

    test "counts quoted literals in a DOCTYPE, where attribute defaults live" do
      # The names repeat (`ATTLIST`, `root`, `a`, `IDREF`); only the defaults differ.
      decls = for i <- 1..10, into: "", do: ~s(<!ATTLIST root a IDREF "kilndefault#{i}">)
      xml = "<!DOCTYPE root [#{decls}]><root/>"

      assert {:error, {:too_many_names, _, 10}} = Xml.check_name_budget(xml, 10)
    end

    test "a quote inside a DTD comment does not hide the declarations after it" do
      decls = for i <- 1..10, into: "", do: "<!NOTATION kilnnot#{i} SYSTEM 'x'>"
      xml = ~s(<!DOCTYPE root [<!-- " -->#{decls}]><root/>)

      assert {:error, {:too_many_names, _, 10}} = Xml.check_name_budget(xml, 10)
    end

    test "counts enumeration values, which may start with a digit" do
      values = Enum.map_join(1..10, "|", &"#{&1}v")
      xml = "<!DOCTYPE root [<!ATTLIST root a (#{values}) #IMPLIED>]><root/>"

      assert {:error, {:too_many_names, _, 10}} = Xml.check_name_budget(xml, 10)
    end

    test "counts names that start with a Latin-1 letter" do
      tags = for i <- 1..10, into: "", do: "<é#{i}/>"

      assert {:error, {:too_many_names, 11, 10}} =
               Xml.check_name_budget("<root>#{tags}</root>", 10)
    end
  end

  describe "check_name_budget/2 refuses encodings the scan cannot read" do
    test "a UTF-16LE byte-order mark" do
      xml = <<0xFF, 0xFE>> <> encode("<r>#{poison_enc_tags()}</r>", {:utf16, :little})

      assert {:error, {:malformed_xml, {:unsupported_encoding, "utf-16le"}}} =
               Xml.check_name_budget(xml)
    end

    test "a UTF-16BE byte-order mark" do
      xml = <<0xFE, 0xFF>> <> encode("<r>#{poison_enc_tags()}</r>", {:utf16, :big})

      assert {:error, {:malformed_xml, {:unsupported_encoding, "utf-16be"}}} =
               Xml.check_name_budget(xml)
    end

    test "UTF-16LE without a mark, which xmerl detects from `<?`" do
      xml = encode(~s(<?xml version="1.0"?><r>#{poison_enc_tags()}</r>), {:utf16, :little})
      assert {:error, {:malformed_xml, :nul_byte}} = Xml.check_name_budget(xml)
    end

    test "UCS-4BE without a mark" do
      xml = encode("<r>#{poison_enc_tags()}</r>", {:utf32, :big})
      assert {:error, {:malformed_xml, :nul_byte}} = Xml.check_name_budget(xml)
    end

    test "an ASCII declaration of UTF-16 in front of a UTF-16BE body" do
      xml =
        ~s(<?xml version="1.0" encoding="utf-16"?>) <>
          encode("<r>#{poison_enc_tags()}</r>", {:utf16, :big})

      assert {:error, {:malformed_xml, :nul_byte}} = Xml.check_name_budget(xml)
    end

    test "any NUL byte, even in an otherwise UTF-8 document" do
      assert {:error, {:malformed_xml, :nul_byte}} = Xml.check_name_budget(<<"<r>", 0, "</r>">>)
    end

    test "every declared encoding outside the single-byte allowlist" do
      for encoding <-
            ~w(utf-16 UTF-16 utf-16le UTF-16BE iso-10646-ucs-2 csunicode iso-10646-ucs-4 csucs4
               iso-10646-utf-1 utf-32 ebcdic kiln-made-up) do
        xml = ~s(<?xml version="1.0" encoding="#{encoding}"?><r/>)

        assert {:error, {:malformed_xml, {:unsupported_encoding, ^encoding}}} =
                 Xml.check_name_budget(xml),
               encoding
      end
    end

    test "the word encoding inside another pseudo-attribute is not the declaration" do
      xml = ~s(<?xml version="1.0" standalone="encoding" encoding='utf-16'?><r/>)

      assert {:error, {:malformed_xml, {:unsupported_encoding, "utf-16"}}} =
               Xml.check_name_budget(xml)
    end

    test "accepts UTF-8, US-ASCII and ISO-8859-1/-15 under any alias or case" do
      for encoding <-
            ~w(utf-8 UTF-8 us-ascii ASCII US cp367 iso-8859-1 ISO-8859-1 iso_8859-1:1987 Latin1
               l1 CP819 csISOLatin1 iso-8859-15 latin9) do
        xml = ~s(<?xml version="1.0" encoding="#{encoding}"?><r/>)
        assert :ok = Xml.check_name_budget(xml), encoding
      end
    end
  end

  describe "check_name_budget/2 counts entity references" do
    test "in text" do
      refs = for i <- 1..10, into: "", do: "&kilnent#{i};"
      # `root` + ten references.
      assert {:error, {:too_many_names, 11, 10}} =
               Xml.check_name_budget("<root>#{refs}</root>", 10)
    end

    test "in attribute values" do
      xml = ~s(<root a="&kilnent1;" b="x &kilnent2; y"/>)
      # `root`, `a`, `b` + two references.
      assert {:error, {:too_many_names, 5, 4}} = Xml.check_name_budget(xml, 4)
    end

    test "not character references, nor a repeated name twice" do
      xml = ~s(<root a="&#65;&#x42;">&amp;&#67;&amp;&lt;</root>)
      # `root`, `a`, `amp`, `lt`.
      assert :ok = Xml.check_name_budget(xml, 4)
      assert {:error, {:too_many_names, 4, 3}} = Xml.check_name_budget(xml, 3)
    end

    test "not inside CDATA or comments" do
      xml = "<root><![CDATA[&kilnent1; &kilnent2;]]><!-- &kilnent3; --></root>"
      assert :ok = Xml.check_name_budget(xml, 1)
    end
  end

  describe "real-shaped documents stay under the budget" do
    test "an XLIFF 2.0 export with Kiln's extension namespace" do
      xml =
        ~s(<?xml version="1.0" encoding="UTF-8"?>) <>
          ~s(<xliff xmlns="urn:oasis:names:tc:xliff:document:2.0") <>
          ~s( xmlns:kiln="urn:kiln-cms:xliff:1.0" version="2.0" srcLang="en" trgLang="fr">) <>
          ~s(<file id="f1"><unit id="u1" kiln:field="title"><segment>) <>
          ~s(<source>Hello <pc id="1" type="fmt" subType="xlf:b">bold</pc></source>) <>
          ~s(<target>Bonjour</target></segment></unit></file></xliff>)

      assert :ok = Xml.check_name_budget(xml)
      assert {:ok, %{source_locale: "en", target_locale: "fr"}} = Document.parse(xml)
    end

    test "an XLIFF 1.2 file as a vendor tool writes it" do
      xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <xliff version="1.2" xmlns="urn:oasis:names:tc:xliff:document:1.2"
        xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
        xsi:schemaLocation="urn:oasis:names:tc:xliff:document:1.2 xliff-core-1.2-strict.xsd">
        <file original="entry" source-language="en" target-language="fr" datatype="plaintext">
          <header><tool tool-id="t" tool-name="Tool"/></header>
          <body><trans-unit id="u1"><source>Hello</source><target>Bonjour</target></trans-unit></body>
        </file>
      </xliff>
      """

      assert :ok = Xml.check_name_budget(xml)
      assert {:ok, _parsed} = Document.parse(xml)
    end

    test "a WXR export with the wp, content, excerpt, dc and wfw namespaces" do
      xml = WXRFixture.wxr()
      assert :ok = Xml.check_name_budget(xml)
      assert {:ok, %{records: [_ | _]}} = WXR.parse(xml)
    end

    test "a UTF-8 file with a byte-order mark" do
      xml = <<0xEF, 0xBB, 0xBF>> <> WXRFixture.wxr()
      assert :ok = Xml.check_name_budget(xml)
      assert {:ok, %{records: [_ | _]}} = WXR.parse(xml)
    end

    test "an ISO-8859-1 file with Latin-1 text" do
      xml =
        ~s(<?xml version="1.0" encoding="ISO-8859-1"?>) <>
          ~s(<xliff xmlns="urn:oasis:names:tc:xliff:document:2.0" version="2.0" srcLang="en" trgLang="fr">) <>
          ~s(<file id="f1"><unit id="u1"><segment><source>Cafe</source>) <>
          <<"<target>Caf", 0xE9, "</target>">> <>
          ~s(</segment></unit></file></xliff>)

      assert :ok = Xml.check_name_budget(xml)
      assert {:ok, %{target_locale: "fr"}} = Document.parse(xml)
    end

    test "S3 ListObjectsV2, ListParts and error bodies" do
      list =
        ~s(<?xml version="1.0" encoding="UTF-8"?>) <>
          ~s(<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
          ~s(<Name>bucket</Name><Prefix>kiln/</Prefix><KeyCount>1</KeyCount><MaxKeys>1000</MaxKeys>) <>
          ~s(<IsTruncated>true</IsTruncated><NextContinuationToken>tok</NextContinuationToken>) <>
          ~s(<Contents><Key>kiln/a.tar</Key><LastModified>2026-11-01T00:00:00.000Z</LastModified>) <>
          ~s(<ETag>"e"</ETag><ChecksumAlgorithm>CRC32</ChecksumAlgorithm><Size>12</Size>) <>
          ~s(<Owner><ID>o</ID><DisplayName>d</DisplayName></Owner>) <>
          ~s(<StorageClass>STANDARD</StorageClass></Contents></ListBucketResult>)

      parts =
        ~s(<?xml version="1.0" encoding="UTF-8"?>) <>
          ~s(<ListPartsResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">) <>
          ~s(<Bucket>b</Bucket><Key>k</Key><UploadId>u</UploadId>) <>
          ~s(<PartNumberMarker>0</PartNumberMarker><NextPartNumberMarker>1</NextPartNumberMarker>) <>
          ~s(<MaxParts>1000</MaxParts><IsTruncated>false</IsTruncated>) <>
          ~s(<Part><PartNumber>1</PartNumber><LastModified>2026-11-01T00:00:00.000Z</LastModified>) <>
          ~s(<ETag>"e1"</ETag><Size>5242880</Size></Part></ListPartsResult>)

      error =
        ~s(<?xml version="1.0" encoding="UTF-8"?>) <>
          ~s(<Error><Code>NoSuchBucket</Code><Message>gone</Message>) <>
          ~s(<BucketName>b</BucketName><RequestId>r</RequestId><HostId>h</HostId></Error>)

      assert {:ok, [%{key: "kiln/a.tar", size: 12}], "tok"} = S3Xml.list_objects(list)
      assert {:ok, [%{number: 1, etag: "e1"}], nil} = S3Xml.list_parts(parts)
      assert "NoSuchBucket" = S3Xml.error_code(error)
    end
  end

  describe "callers refuse before parsing (#1105)" do
    test "Xliff.Document.parse/1" do
      {max, tags} = poison_tags()
      xml = ~s(<?xml version="1.0"?><xliff>#{tags}</xliff>)

      assert {:error, {:too_many_names, _, ^max}} = Document.parse(xml)
      refute_interned!(max)
    end

    test "WXR.parse/1" do
      {max, tags} = poison_tags()
      xml = ~s(<?xml version="1.0"?><rss><channel>#{tags}</channel></rss>)

      assert {:error, {:too_many_names, _, ^max}} = WXR.parse(xml)
      refute_interned!(max)
    end
  end

  # Before the namespace values were counted, each of these parsed (the names
  # are only `a` and `xmlns`) and interned every URI.
  describe "callers refuse a many-namespace document before parsing" do
    test "Xliff.Document.parse/1" do
      max = Xml.max_names()
      xml = ~s(<?xml version="1.0"?><xliff>#{poison_namespaces(max + 1)}</xliff>)

      assert {:error, {:too_many_names, _, ^max}} = Document.parse(xml)
      refute_interned!(max, @poison_ns)
    end

    test "WXR.parse/1" do
      max = Xml.max_names()
      xml = ~s(<?xml version="1.0"?><rss><channel>#{poison_namespaces(max + 1)}</channel></rss>)

      assert {:error, {:too_many_names, _, ^max}} = WXR.parse(xml)
      refute_interned!(max, @poison_ns)
    end

    test "Backups.Destination.S3.Xml" do
      # The S3 reader's own ceiling is far below the default.
      count = 64 + 1

      xml =
        ~s(<?xml version="1.0"?><ListBucketResult>#{poison_namespaces(count)}</ListBucketResult>)

      assert {:error, :malformed} = S3Xml.list_objects(xml)
      assert nil == S3Xml.error_code(xml)
      refute_interned!(count - 1, @poison_ns)
    end
  end

  # Before the encoding refusals, each of these parsed: xmerl transcoded the
  # UTF-16 and interned every name the byte scan could not see.
  describe "callers refuse a UTF-16 document before parsing" do
    defp utf16_poison(root) do
      max = Xml.max_names()

      body =
        encode(
          ~s(<?xml version="1.0"?><#{root}>#{poison_enc_tags()}</#{root}>),
          {:utf16, :little}
        )

      {max, <<0xFF, 0xFE>> <> body}
    end

    test "Xliff.Document.parse/1" do
      {max, xml} = utf16_poison("xliff")

      assert {:error, {:malformed_xml, {:unsupported_encoding, "utf-16le"}}} =
               Document.parse(xml)

      refute_interned!(max, @poison_enc)
    end

    test "WXR.parse/1" do
      {max, xml} = utf16_poison("rss")
      assert {:error, {:malformed_xml, {:unsupported_encoding, "utf-16le"}}} = WXR.parse(xml)
      refute_interned!(max, @poison_enc)
    end

    test "Backups.Destination.S3.Xml" do
      # BOM-less: the NUL refusal, not the mark, is what stops it.
      xml = encode("<ListBucketResult>#{poison_enc_tags(65)}</ListBucketResult>", {:utf16, :big})

      assert {:error, :malformed} = S3Xml.list_objects(xml)
      assert nil == S3Xml.root(xml)
      refute_interned!(64, @poison_enc)
    end
  end
end
