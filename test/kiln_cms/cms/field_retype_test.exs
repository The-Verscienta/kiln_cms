defmodule KilnCMS.CMS.FieldRetypeTest do
  @moduledoc """
  What one stored value becomes when its field's type changes (#3881): every
  type against every other, then each normalization on its own. The rewrite of
  the records is `field_retype_values_test.exs`.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldRetype
  alias KilnCMS.CMS.FieldTypes
  alias KilnCMS.FixturePlugin.FieldTypes.Exploding

  doctest KilnCMS.CMS.FieldRetype

  # One stored value of every type.
  @stored %{
    string: "Blue",
    text: "<p>Blue</p>",
    integer: 5,
    float: 5.0,
    boolean: true,
    date: "2026-03-01",
    datetime: "2026-03-01T10:30:00",
    url: "https://a.example/x",
    select: "blue",
    computed: "5",
    json: %{"a" => 1},
    email: "a@b.example",
    telephone: "+442079460958",
    color: "#ffffff",
    slug: "blue-sky",
    time: "09:30",
    key_value: [%{"key" => "a", "value" => "1"}],
    link: %{"url" => "https://a.example/"},
    range: %{"min" => 1, "max" => 5},
    address: %{"country" => "GB", "locality" => "London"},
    business_hours: %{"mon_opens" => "09:00", "mon_closes" => "17:00"},
    geolocation: %{"lat" => 51.5, "lng" => -0.1},
    datetime_range: %{
      "start" => "2026-03-01T10:00:00",
      "time_zone" => "Etc/UTC",
      "all_day" => false
    },
    recurrence: %{"rrule" => "FREQ=WEEKLY", "exdates" => []},
    media: %{"id" => "m1", "url" => "/m1.jpg"},
    reference: %{"id" => "r1", "title" => "Target"},
    user: "7d8b3a52-0f5f-4bb0-8a62-1f8f2f3f4a5b",
    group: %{"size" => "L"},
    flexible: [%{"_type" => "hero", "headline" => "Hi"}]
  }

  # What converts, by the type it had: `:keep` as it is, `{:put, value}`
  # another form of it, `{:rewrite, value}` one it can't be converted back
  # from. Every pair that is not here is a removed value.
  @converts %{
    string: %{text: :keep, url: :keep, select: {:rewrite, "blue"}, slug: {:rewrite, "blue"}},
    text: %{
      string: {:rewrite, "Blue"},
      url: {:rewrite, "Blue"},
      select: {:rewrite, "blue"},
      slug: {:rewrite, "blue"}
    },
    integer: %{string: {:put, "5"}, text: {:put, "5"}, url: {:put, "5"}, float: {:put, 5.0}},
    float: %{string: {:put, "5.0"}, text: {:put, "5.0"}, url: {:put, "5.0"}, integer: {:put, 5}},
    boolean: %{string: {:put, "true"}, text: {:put, "true"}, url: {:put, "true"}},
    date: %{
      string: :keep,
      text: :keep,
      url: :keep,
      slug: :keep,
      datetime: {:put, "2026-03-01T00:00:00"}
    },
    datetime: %{
      string: :keep,
      text: :keep,
      url: :keep,
      date: {:rewrite, "2026-03-01"},
      slug: {:rewrite, "2026-03-01t103000"},
      datetime_range:
        {:rewrite,
         %{"start" => "2026-03-01T10:30:00", "time_zone" => "Etc/UTC", "all_day" => false}}
    },
    url: %{string: :keep, text: :keep, slug: {:rewrite, "httpsaexamplex"}},
    select: %{string: :keep, text: :keep, url: :keep, slug: :keep},
    computed: %{
      string: :keep,
      text: :keep,
      url: :keep,
      slug: :keep,
      integer: {:put, 5},
      float: {:put, 5.0}
    },
    email: %{string: :keep, text: :keep, url: :keep, slug: {:rewrite, "abexample"}},
    telephone: %{
      string: :keep,
      text: :keep,
      url: :keep,
      slug: {:rewrite, "442079460958"},
      integer: {:rewrite, 442_079_460_958},
      float: {:rewrite, 442_079_460_958.0}
    },
    color: %{string: :keep, text: :keep, url: :keep, slug: {:rewrite, "ffffff"}},
    slug: %{string: :keep, text: :keep, url: :keep},
    time: %{string: :keep, text: :keep, url: :keep, slug: {:rewrite, "0930"}},
    key_value: %{json: :keep},
    link: %{
      json: :keep,
      key_value: {:rewrite, [%{"key" => "url", "value" => "https://a.example/"}]}
    },
    range: %{json: :keep},
    address: %{
      json: :keep,
      key_value:
        {:rewrite,
         [
           %{"key" => "country", "value" => "GB"},
           %{"key" => "locality", "value" => "London"}
         ]}
    },
    business_hours: %{
      json: :keep,
      key_value:
        {:rewrite,
         [
           %{"key" => "mon_closes", "value" => "17:00"},
           %{"key" => "mon_opens", "value" => "09:00"}
         ]}
    },
    geolocation: %{json: :keep},
    datetime_range: %{json: :keep},
    recurrence: %{json: :keep}
  }

  defp field(type, attrs \\ %{}) do
    Map.merge(
      %{
        name: "field",
        label: "Field",
        field_type: type,
        multiple: false,
        format: :rich,
        options: ["blue"],
        option_labels: %{"blue" => "Blue"},
        allow_custom: false,
        validation: %{}
      },
      attrs
    )
  end

  test "hours another type held as an object become business hours unchanged" do
    hours = %{"mon_opens" => "09:00", "mon_closes" => "17:00", "note" => "Ring"}
    assert convert(hours, :json, :business_hours) == {:keep, 0, 0}
  end

  defp list(type, attrs \\ %{}), do: field(type, Map.put(attrs, :multiple, true))

  # `{what to store, removed, rewritten}`.
  defp convert(value, from, to) do
    from = if is_atom(from), do: field(from), else: from
    to = if is_atom(to), do: field(to), else: to
    {:ok, outcome, tally} = FieldRetype.convert(value, from, to)
    {outcome, tally.removed, tally.rewritten}
  end

  describe "every type to every other" do
    @types Enum.uniq(FieldTypes.core() ++ Enum.map(FieldTypes.builtin(), & &1.name()))

    test "the table knows every type Kiln ships" do
      assert Enum.sort(Map.keys(@stored)) == Enum.sort(@types)
    end

    for from <- @types do
      test "from #{from}" do
        from = unquote(from)

        for to <- @types, to != from do
          expected =
            case get_in(@converts, [from, to]) do
              nil -> {:remove, 1, 0}
              :keep -> {:keep, 0, 0}
              {:put, value} -> {{:put, value}, 0, 0}
              {:rewrite, value} -> {{:put, value}, 0, 1}
            end

          assert {to, convert(@stored[from], from, to)} == {to, expected}
        end
      end
    end
  end

  describe "a blank value" do
    test "is left out, and nothing is lost with it" do
      for blank <- [nil, "", "  ", [], %{}],
          to <- [:boolean, :integer, :json, :media, :computed] do
        assert convert(blank, :string, to) == {:remove, 0, 0}
      end

      assert convert(["", nil], list(:string), list(:integer)) == {:remove, 0, 0}
    end

    test "is also a rich text with nothing in it" do
      for blank <- ["<p></p>", "<p><br></p>", ~s(<p class="x">&nbsp;</p>)],
          do: assert(convert(blank, :text, :string) == {:remove, 0, 0})

      # As plain text it is what somebody typed.
      assert convert("<p></p>", field(:text, %{format: :plain}), :string) == {:keep, 0, 0}
    end

    test "false and zero are values" do
      assert convert(false, :boolean, :string) == {{:put, "false"}, 0, 0}
      assert convert(0, :integer, :string) == {{:put, "0"}, 0, 0}
    end
  end

  describe "rich text" do
    test "loses its markup, and says so where every value converts" do
      assert convert("<p>5</p>", :text, :integer) == {{:put, 5}, 0, 1}

      assert convert(~s(<p>See <a href="/x">this</a> &amp; that</p>), :text, :string) ==
               {{:put, "See this & that"}, 0, 1}

      assert convert("one\ntwo", :text, :string) == {{:put, "one two"}, 0, 1}
    end

    test "with no markup in it is only text" do
      assert convert("five &amp; six", :text, :string) == {{:put, "five & six"}, 0, 0}
      assert convert("5", :text, :integer) == {{:put, 5}, 0, 0}
    end

    test "that is an image alone holds no text to keep" do
      assert convert(~s(<p><img src="/a.jpg"></p>), :text, :string) == {:remove, 1, 0}
      assert convert(~s(<p><img src="/a.jpg"></p>), :text, list(:string)) == {:remove, 1, 0}
    end

    test "holding JSON data is read as it is" do
      assert convert(~s({"a": "<b>"}), :text, :json) == {{:put, %{"a" => "<b>"}}, 0, 0}
      assert convert(~s(["a"]), :text, :string) == {:keep, 0, 0}
    end

    test "becomes a list of its paragraphs, rewritten once" do
      assert convert("<p>one</p><p>two</p>", :text, list(:string)) ==
               {{:put, ["one", "two"]}, 0, 1}

      assert convert("<p>5</p><p>five</p>", :text, list(:integer)) == {{:put, [5]}, 1, 1}
      assert convert("<p>five</p>", :text, list(:integer)) == {:remove, 1, 0}
    end

    test "converted rich text is sanitized like a saved one" do
      assert convert("<p>Hi<script>alert(1)</script></p>", :string, :text) ==
               {{:put, KilnCMS.CMS.TextFormat.sanitize("<p>Hi<script>alert(1)</script></p>")}, 0,
                1}

      {{:put, html}, 0, 1} = convert("<p>Hi<script>x</script></p>", :string, :text)
      refute html =~ "<script"
      assert convert("a & b", :string, :text) == {:keep, 0, 0}
      assert convert("a < b", :string, :text) == {{:put, "a &lt; b"}, 0, 1}
    end
  end

  describe "numbers" do
    test "written as numbers are, whatever the form, are not a loss" do
      assert convert("5", :string, :integer) == {{:put, 5}, 0, 0}
      assert convert(" 5 ", :string, :integer) == {{:put, 5}, 0, 0}
      assert convert("-7", :string, :integer) == {{:put, -7}, 0, 0}
      assert convert("5", :string, :float) == {{:put, 5.0}, 0, 0}
      assert convert("5.50", :string, :float) == {{:put, 5.5}, 0, 0}
      assert convert("0.00001", :string, :float) == {{:put, 0.00001}, 0, 0}
    end

    test "lose a leading zero, a plus sign and the digits a float can't hold" do
      assert convert("02134", :string, :integer) == {{:put, 2134}, 0, 1}
      assert convert("+15550100", :string, :integer) == {{:put, 15_550_100}, 0, 1}
      assert {{:put, _}, 0, 1} = convert("12345678901234567891", :string, :float)
      assert {{:put, _}, 0, 1} = convert(9_007_199_254_740_993, :integer, :float)
    end

    test "with a fraction are no whole number" do
      assert convert(5.5, :float, :integer) == {:remove, 1, 0}
      assert convert("five", :string, :integer) == {:remove, 1, 0}
    end
  end

  describe "dates" do
    test "a date-time loses its time of day, and text its offset" do
      assert convert("2026-03-01T10:30:00", :datetime, :date) == {{:put, "2026-03-01"}, 0, 1}

      for offset <- ["+02:00", "Z"] do
        assert convert("2026-03-01T10:30:00" <> offset, :string, :datetime) ==
                 {{:put, "2026-03-01T10:30:00"}, 0, 1}
      end
    end

    test "text that only leaves the seconds out loses nothing" do
      assert convert("2026-03-01T10:30", :string, :datetime) ==
               {{:put, "2026-03-01T10:30:00"}, 0, 0}

      assert convert("2026-03-01 10:30:00", :string, :datetime) ==
               {{:put, "2026-03-01T10:30:00"}, 0, 0}
    end

    test "text that is no date is removed" do
      assert convert("soon", :string, :date) == {:remove, 1, 0}
      assert convert("2026-02-30", :string, :date) == {:remove, 1, 0}
    end
  end

  describe "a select" do
    test "takes an option, or a term of its own where the vocabulary is open" do
      assert convert("blue", :string, :select) == {:keep, 0, 0}
      assert convert("red", :string, :select) == {:remove, 1, 0}

      open = list(:select, %{allow_custom: true})
      assert convert("red", :string, open) == {{:put, ["red"]}, 0, 0}
      assert convert(String.duplicate("x", 5_000), :string, open) == {:remove, 1, 0}
    end
  end

  describe "lists" do
    test "to a list keep the items that fit" do
      assert convert(["5", "five", "6"], list(:string), list(:integer)) ==
               {{:put, [5, 6]}, 1, 0}

      assert convert(["one", "two"], list(:string), list(:integer)) == {:remove, 2, 0}
      assert convert(["a", "b"], list(:string), list(:url)) == {:keep, 0, 0}
    end

    test "to a list of distinct values count the repeats they drop" do
      assert convert([5, 5, 6], list(:integer), list(:string)) == {{:put, ["5", "6"]}, 1, 0}
      assert convert(["5", "05"], list(:url), list(:integer)) == {{:put, [5, 5]}, 0, 1}
    end

    test "to one value keep the first item" do
      assert convert(["5", "6", "7"], list(:string), :integer) == {{:put, 5}, 2, 0}
      assert convert(["five", "6"], list(:string), :integer) == {:remove, 2, 0}
    end

    test "are made of the lines of a text" do
      assert convert("one\n\n two \nthree", field(:text, %{format: :plain}), list(:string)) ==
               {{:put, ["one", "two", "three"]}, 0, 0}

      assert convert("5\nfive", :string, list(:integer)) == {{:put, [5]}, 1, 0}
    end

    test "are not made of a JSON list in a text" do
      for json <- [~s(["a", "b"]), ~s([\n  "a",\n  "b"\n])] do
        assert convert(json, field(:text, %{format: :plain}), list(:string)) == {:remove, 1, 0}
        assert convert(json, :text, list(:string)) == {:remove, 1, 0}
      end
    end

    test "a list left under a single field reads as several values" do
      assert convert(["5", "6"], :string, :integer) == {{:put, 5}, 1, 0}
      # A JSON value that is an array is one value.
      assert convert(["5", "6"], :json, :integer) == {:remove, 1, 0}
    end

    test "of records count every record" do
      gallery = [%{"id" => "a"}, %{"id" => "b"}]
      assert convert(gallery, list(:media), :string) == {:remove, 2, 0}
      assert convert(["a", "b"], list(:string), list(:reference)) == {:remove, 2, 0}
    end
  end

  test "up to three rewritten values come back as examples, cut short" do
    assert {:ok, _put, %{rewritten: 4, examples: examples}} =
             FieldRetype.convert(["01", "02", "03", "04"], list(:string), list(:integer))

    assert examples == [
             %{from: "01", to: "1"},
             %{from: "02", to: "2"},
             %{from: "03", to: "3"}
           ]

    long = "<p>#{String.duplicate("x", 500)}</p>"

    assert {:ok, _put, %{examples: [%{from: from, to: to}]}} =
             FieldRetype.convert(long, field(:text), field(:string))

    assert String.length(from) == 80 and String.length(to) == 80
  end

  describe "a plugin type's cast" do
    defp casting(cast) do
      Process.put(Exploding.cast_key(), cast)
      FieldRetype.convert("secret words", field(:string), field(:exploding))
    end

    test "that raises, throws or exits is an error that names no value" do
      for {cast, what} <- [
            {fn value -> raise ArgumentError, "bad #{value}" end, "raised ArgumentError"},
            {fn value -> :erlang.binary_to_integer(value) end, "raised ArgumentError"},
            {fn value -> throw(value) end, "threw a value"},
            {fn value -> exit(value) end, "exited"},
            {fn value -> value end, "raised RuntimeError"},
            {fn value -> {:ok, {value}} end, "raised Protocol.UndefinedError"},
            {fn value -> {:ok, value <> <<255>>} end, "raised Jason.EncodeError"}
          ] do
        assert {:error, reason} = casting(cast)
        assert reason =~ "the field type exploding (#{inspect(Exploding)}) #{what}"
        refute reason =~ "secret"
      end
    end

    test "that refuses the value, or answers none, loses it" do
      for answer <- [{:error, "no"}, {:ok, nil}, {:ok, ""}] do
        assert {:ok, :remove, %{removed: 1}} = casting(fn _value -> answer end)
      end
    end

    test "is stored as it reads back" do
      assert {:ok, {:put, %{"at" => "2026-03-01"}}, %{rewritten: 1}} =
               casting(fn _value -> {:ok, %{at: ~D[2026-03-01]}} end)
    end

    test "answering a map for one item of a list is an error" do
      assert {:error, reason} =
               FieldRetype.convert(["{secret"], list(:string), list(:shapeshifter))

      assert reason =~ "shapeshifter"
      refute reason =~ "secret"
    end
  end
end
