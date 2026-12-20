defmodule KilnCMS.Readback.MarkerTest do
  use ExUnit.Case, async: true

  alias KilnCMS.Readback.Marker

  @id "3f0c8c1e-7b52-4c6b-9a43-0d0f5d1d2a77"

  defp meta(content), do: ~s(<meta name="kiln-revision" content="#{content}">)

  test "reads the marker it writes" do
    at = ~U[2026-12-19 17:17:27.123456Z]

    assert Marker.extract(meta(Marker.value(@id, at))) == [{@id, at}]
    assert Marker.extract(meta(Marker.value(@id, :withdrawn))) == [{@id, :withdrawn}]
  end

  test "reads a time with no microseconds, another offset or an upper-case id" do
    assert Marker.parse("#{@id}@2026-12-19T17:17:27Z") == {@id, ~U[2026-12-19 17:17:27Z]}
    assert {@id, at} = Marker.parse("#{@id}@2026-12-19T18:17:27+01:00")
    assert DateTime.compare(at, ~U[2026-12-19 17:17:27Z]) == :eq
    assert {@id, :withdrawn} = Marker.parse(" #{String.upcase(@id)}@withdrawn ")
  end

  test "a value it cannot read is malformed, and names its document when it can" do
    assert Marker.parse("") == {nil, :malformed}
    assert Marker.parse("2026-12-19T17:17:27Z") == {nil, :malformed}
    assert Marker.parse("not-an-id@2026-12-19T17:17:27Z") == {nil, :malformed}
    # A raw 16-byte binary is a UUID to `Ecto.UUID.cast/1`.
    assert Marker.parse("1234567890123456@withdrawn") == {nil, :malformed}
    assert Marker.parse("#{@id}@yesterday") == {@id, :malformed}
    assert Marker.parse("#{@id}@") == {@id, :malformed}
    assert Marker.parse("#{@id}@2026-12-19") == {@id, :malformed}
  end

  test "finds every marker, in order, and nothing that is not one" do
    other = "11111111-1111-4111-8111-111111111111"

    html = """
    <html><head>#{meta(@id <> "@withdrawn")}
    <meta name="description" content="#{@id}@withdrawn">
    <!-- #{meta(@id <> "@2026-12-19T17:17:27Z")} -->
    <meta name="kiln-revision">
    </head><body>#{meta(other <> "@withdrawn")}
    <p>&lt;meta name="kiln-revision" content="#{@id}@withdrawn"&gt;</p></body></html>
    """

    assert Marker.extract(html) == [{@id, :withdrawn}, {nil, :malformed}, {other, :withdrawn}]
  end

  test "a body that is not a page has no marker" do
    assert Marker.extract("") == []
    assert Marker.extract(~s({"id": "#{@id}"})) == []
    assert Marker.extract(<<0x1F, 0x8B, 0xFF, 0x00, 0xFE>>) == []
  end
end
