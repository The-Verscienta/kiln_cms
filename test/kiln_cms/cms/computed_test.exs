defmodule KilnCMS.CMS.ComputedTest do
  @moduledoc """
  The computed-field expression language (#429) on its own: parsing, the
  function allowlist, and evaluation. No database — this is the part that has
  to be total and sandboxed, so it's tested as a pure function.
  """
  use ExUnit.Case, async: true

  doctest KilnCMS.CMS.Computed, only: [rename_reference: 3], import: false

  alias KilnCMS.CMS.Computed

  defp context(overrides \\ %{}) do
    document =
      Map.merge(
        %{
          "title" => "Hello World",
          "slug" => "hello-world",
          "body" => "one two three four five",
          "excerpt" => nil
        },
        Map.get(overrides, :document, %{})
      )

    %{document: document, fields: Map.get(overrides, :fields, %{}), today: overrides[:today]}
  end

  defp eval(source, overrides \\ %{}), do: Computed.evaluate(source, context(overrides))

  describe "rename_reference/3" do
    test "renames references, and nothing that only looks like one" do
      source = ~s|town {{ field.town }} {{ concat(town, "town", 'town', town2, my_town) }} town|

      assert Computed.rename_reference(source, "town", "city") ==
               ~s|town {{ field.city }} {{ concat(city, "town", 'town', town2, my_town) }} town|
    end

    test "keeps a function of the same name, however it is spaced" do
      assert Computed.rename_reference("{{ count(count, count (count)) }}", "count", "total") ==
               "{{ count(total, count (total)) }}"
    end

    test "a bare document scalar is not the custom field of its name" do
      assert Computed.rename_reference("{{ excerpt }} {{ field.excerpt }}", "excerpt", "blurb") ==
               "{{ excerpt }} {{ field.blurb }}"

      assert Computed.rename_reference("{{ blurb }}", "blurb", "excerpt") ==
               "{{ field.excerpt }}"
    end

    test "leaves a template that does not parse as it is" do
      for source <- ["{{ town", "{{ nope(town) }}", "town", ""] do
        assert Computed.rename_reference(source, "town", "city") == source
      end
    end
  end

  describe "parsing" do
    test "a template must contain an expression" do
      assert {:error, message} = Computed.parse("just some words")
      assert message =~ "at least one"
    end

    test "blank and oversized templates are rejected" do
      assert {:error, "can't be blank"} = Computed.parse("   ")
      assert {:error, "can't be blank"} = Computed.parse(nil)

      assert {:error, "is too long"} =
               Computed.parse("{{ title }}" <> String.duplicate("x", 2000))
    end

    test "an unknown function is a parse error, not a silent blank" do
      assert {:error, message} = Computed.parse("{{ slugfy(title) }}")
      assert message =~ "unknown function slugfy/1"
    end

    test "arity is checked against the allowlist" do
      assert {:error, message} = Computed.parse("{{ round(1, 2, 3) }}")
      assert message =~ "takes 1 or 2 argument(s), got 3"

      assert {:error, message} = Computed.parse("{{ sum() }}")
      assert message =~ "at least one argument"
    end

    test "malformed syntax is reported rather than raised" do
      assert {:error, message} = Computed.parse("{{ word_count(body }}")
      assert message =~ "closing parenthesis"

      assert {:error, message} = Computed.parse("{{ 'unclosed }}")
      assert message =~ "unterminated string"

      assert {:error, _} = Computed.parse("{{ ! }}")
    end

    test "an unterminated {{ is rejected, not silently treated as an expression" do
      assert {:error, message} = Computed.parse("{{ title")
      assert message =~ "never closed"

      # The tail of a well-formed expression plus a stray opener must not be
      # parsed as a second expression and silently dropped.
      assert {:error, _} = Computed.parse("{{ title }}{{ oops")
    end

    test "surrounding whitespace does not demote a lone expression" do
      ctx = context()

      assert Computed.evaluate("{{ word_count(body) }}", ctx) === 5
      assert Computed.evaluate("  {{ word_count(body) }}  ", ctx) === 5
      assert Computed.evaluate("{{ word_count(body) }}\n", ctx) === 5
    end

    test "a literal that overflows a float parses and evaluates without raising" do
      huge = String.duplicate("9", 320) <> ".5"

      assert {:ok, _} = Computed.parse("{{ round(#{huge}, 2) }}")
      assert is_number(Computed.evaluate("{{ round(#{huge}, 2) }}", context()))
    end

    test "every advertised function parses AND evaluates" do
      # Parsing only consults the `@functions` allowlist, so a name listed there
      # with no matching `call/2` clause would parse fine and then raise at
      # runtime — swallowed by `evaluate/2`'s rescue into a silently blank field
      # on every record. Evaluate each one so the allowlist can't outrun the
      # implementation.
      ctx = context(%{fields: %{"n" => 2, "d" => "2026-01-01"}, today: ~D[2026-10-17]})

      for name <- Computed.functions() do
        # Both a text-shaped and a number-shaped call, since the allowlist mixes
        # string functions with arithmetic ones.
        sources = [
          "{{ #{name}(title) }}",
          "{{ #{name}(title, n) }}",
          "{{ #{name}(title, title, title) }}",
          "{{ #{name}(n) }}",
          "{{ #{name}(n, n) }}",
          "{{ #{name}(n, n, n) }}",
          # And date-shaped, for the date functions.
          "{{ #{name}(d) }}",
          "{{ #{name}(d, d) }}",
          # And nullary, for `today()`.
          "{{ #{name}() }}"
        ]

        assert Enum.any?(sources, fn source ->
                 match?({:ok, _}, Computed.parse(source)) and
                   Computed.evaluate(source, ctx) != nil
               end),
               "#{name} did not both parse and evaluate at any arity from 0 to 3"
      end
    end
  end

  describe "references" do
    test "bare names resolve document scalars first, then custom fields" do
      assert eval("{{ title }}") == "Hello World"
      assert eval("{{ author }}", %{fields: %{"author" => "Ada"}}) == "Ada"
    end

    test "a document scalar wins a name collision; field. reaches past it" do
      overrides = %{fields: %{"title" => "The custom one"}}

      assert eval("{{ title }}", overrides) == "Hello World"
      assert eval("{{ field.title }}", overrides) == "The custom one"
    end

    test "an unknown reference is blank, not an error" do
      # Definitions come and go independently of the formulas naming them, so a
      # stale reference must never block a save.
      assert eval("{{ nonsense }}") == nil
      # Text around a blank is a label for a value that isn't there, so the
      # whole template is blank — but one present value keeps it.
      assert eval("before {{ nonsense }} after") == nil
      assert eval("{{ title }} {{ nonsense }} after") == "Hello World  after"
    end
  end

  describe "computed fields feeding each other" do
    defp computed(name, compute), do: %{name: name, compute: compute}

    test "references lists the custom fields a formula reads, not document scalars" do
      assert Computed.references("{{ concat(title, price, field.slug, price) }} {{ tax }}") ==
               ["price", "slug", "tax"]

      assert Computed.references("{{ reading_time(body) }}") == []
      assert Computed.references("{{ broken(") == []
    end

    test "order puts a field after the fields it reads, else keeps the given order" do
      defs = [
        computed("total", "{{ sum(subtotal, tax) }}"),
        computed("tax", "{{ product(subtotal, 0.2) }}"),
        computed("subtotal", "{{ price }}"),
        computed("words", "{{ word_count(body) }}")
      ]

      assert defs |> Computed.order() |> Enum.map(& &1.name) ==
               ["subtotal", "tax", "total", "words"]
    end

    test "fields on a cycle, and any reading one, go last in their given order" do
      defs = [
        computed("a", "{{ b }}"),
        computed("reads_a", "{{ a }}"),
        computed("b", "{{ a }}"),
        computed("free", "{{ title }}")
      ]

      assert defs |> Computed.order() |> Enum.map(& &1.name) == ["free", "a", "reads_a", "b"]
    end

    test "cycle names the loop, including a field that reads itself" do
      assert Computed.cycle([computed("a", "{{ b }}"), computed("b", "{{ a }}")]) == [
               "a",
               "b",
               "a"
             ]

      assert Computed.cycle([computed("a", "{{ upcase(a) }}")]) == ["a", "a"]
      assert Computed.cycle([computed("a", "{{ b }}"), computed("b", "{{ title }}")]) == nil

      # Only a loop through the named field counts.
      defs = [computed("x", "{{ y }}"), computed("y", "{{ x }}"), computed("z", "{{ x }}")]
      assert Computed.cycle(defs, "z") == nil
      assert Computed.cycle(defs, "y") == ["y", "x", "y"]
    end

    test "readers are the fields that read one, directly or through another" do
      defs = [computed("b", "{{ a }}"), computed("c", "{{ b }}"), computed("d", "{{ title }}")]

      assert Computed.readers(defs, "a") == ["b", "c"]
      assert Computed.readers(defs, "d") == []
    end

    test "derive evaluates in dependency order, three deep" do
      defs = [
        computed("shout", "{{ upcase(label) }}!"),
        computed("label", "{{ slug_part }} ({{ word_count(body) }})"),
        computed("slug_part", "{{ slugify(title) }}")
      ]

      assert Computed.derive(defs, context(), %{}) == %{
               "slug_part" => "hello-world",
               "label" => "hello-world (5)",
               "shout" => "HELLO-WORLD (5)!"
             }
    end

    test "derive leaves a blank result out, and a cycle derives without raising" do
      assert Computed.derive([computed("gone", "{{ nothing }}")], context(), %{}) == %{}

      assert Computed.derive(
               [computed("a", "{{ concat('x', b) }}"), computed("b", "{{ concat('y', a) }}")],
               context(),
               %{}
             ) ==
               %{"a" => "x", "b" => "yx"}
    end
  end

  describe "evaluation" do
    test "a lone expression keeps its native type; interpolation stringifies" do
      assert eval("{{ word_count(body) }}") == 5
      assert eval("{{ word_count(body) }} words") == "5 words"
    end

    test "reading time rounds up and respects a custom rate" do
      body = String.duplicate("word ", 450)

      # The default rate is `:reading_time_wpm` (230), shared with the
      # `reading_time_minutes` calculation since #492 — this used to be a local
      # 200 that ignored the config, so the same document got two answers
      # depending on which surface asked.
      assert eval("{{ reading_time(body) }}", %{document: %{"body" => body}}) == 2
      assert eval("{{ reading_time(body, 100) }}", %{document: %{"body" => body}}) == 5
      assert eval("{{ reading_time(body) }}", %{document: %{"body" => ""}}) == 0
    end

    test "numeric functions ignore non-numeric arguments" do
      fields = %{"price" => 10.5, "tax" => "2.25", "shipping" => nil}

      assert eval("{{ sum(price, tax, shipping) }}", %{fields: fields}) == 12.75
      assert eval("{{ round(sum(price, tax), 1) }}", %{fields: fields}) == 12.8
      assert eval("{{ product(2, 3, 4) }}") == 24
      assert eval("{{ subtract(10, 4) }}") == 6
    end

    test "divide by zero and non-numeric arithmetic yield blank, not a crash" do
      assert eval("{{ divide(1, 0) }}") == nil
      assert eval("{{ subtract(title, 1) }}") == nil
      assert eval("{{ sum(title) }}") == nil
    end

    test "string functions" do
      assert eval("{{ slugify(title) }}") == "hello-world"
      assert eval("{{ upcase(title) }}") == "HELLO WORLD"
      assert eval("{{ truncate(title, 5) }}") == "Hello…"
      assert eval("{{ concat('SKU-', upcase(slug)) }}") == "SKU-HELLO-WORLD"
      assert eval("{{ join(' / ', title, missing, slug) }}") == "Hello World / hello-world"
    end

    test "default/2 falls back on a blank value" do
      assert eval("{{ default(excerpt, title) }}") == "Hello World"
      assert eval("{{ default(title, 'unused') }}") == "Hello World"
    end

    test "an all-blank result is nil rather than an empty string" do
      assert eval("{{ nonsense }}") == nil
      assert eval("  {{ nonsense }}  ") == nil
    end

    test "a non-scalar value interpolates as blank rather than leaking a term" do
      # A geolocation value is a map; a formula naming it must not splice an
      # inspected Elixir term into delivered content.
      assert eval("[{{ place }}]", %{fields: %{"place" => %{"lat" => 1.0, "lng" => 2.0}}}) ==
               "[]"
    end

    test "an unparseable template evaluates to nil" do
      assert Computed.evaluate("{{ slugfy(title) }}", context()) == nil
    end
  end

  describe "conditions, comparisons and dates" do
    test "if picks a branch by truthiness, blank when there's no otherwise" do
      ctx = %{fields: %{"on" => true, "off" => false, "zero" => 0, "word" => "false", "n" => 5}}

      assert eval(~s|{{ if(on, "yes", "no") }}|, ctx) == "yes"
      assert eval(~s|{{ if(off, "yes", "no") }}|, ctx) == "no"
      assert eval(~s|{{ if(zero, "yes", "no") }}|, ctx) == "no"
      assert eval(~s|{{ if(word, "yes", "no") }}|, ctx) == "no"
      assert eval(~s|{{ if(missing, "yes", "no") }}|, ctx) == "no"
      assert eval(~s|{{ if(n, "yes") }}|, ctx) == "yes"
      assert eval(~s|{{ if(off, "yes") }}|, ctx) == nil
    end

    test "comparisons are numeric when both sides are numbers, else case-folded text" do
      ctx = %{fields: %{"price" => "10", "tier" => "Gold"}}

      assert eval("{{ greater_than(price, 9) }}", ctx) == true
      assert eval(~s|{{ less_than(price, "9") }}|, ctx) == false
      assert eval(~s|{{ equals(tier, "gold") }}|, ctx) == true
      assert eval(~s|{{ equals(missing, "gold") }}|, ctx) == false
      assert eval(~s|{{ contains(title, "WORLD") }}|) == true
      assert eval(~s|{{ contains(title, "") }}|) == false
    end

    test "a blank is neither more nor less than anything" do
      ctx = %{fields: %{"price" => "", "zero" => 0}}

      assert eval("{{ less_than(price, -5) }}", ctx) == false
      assert eval("{{ greater_than(price, -5) }}", ctx) == false
      assert eval("{{ less_than(missing, 100) }}", ctx) == false
      assert eval("{{ less_than(zero, 100) }}", ctx) == true
    end

    test "lists and maps are empty only when they hold nothing" do
      ctx = %{fields: %{"tags" => ["a"], "none" => [], "geo" => %{"lat" => 1}, "nomap" => %{}}}

      assert eval("{{ is_empty(tags) }}", ctx) == false
      assert eval("{{ is_empty(geo) }}", ctx) == false
      assert eval("{{ is_empty(none) }}", ctx) == true
      assert eval("{{ is_empty(nomap) }}", ctx) == true
      assert eval(~s|{{ if(none, "y", "n") }}|, ctx) == "n"
      assert eval(~s|{{ if(nomap, "y", "n") }}|, ctx) == "n"
      assert eval(~s|{{ if(tags, "y", "n") }}|, ctx) == "y"
      assert eval(~s|{{ default(tags, "x") }}|, ctx) == ["a"]
    end

    test "product has no answer without every factor" do
      ctx = %{fields: %{"price" => 20, "qty" => "3"}}

      assert eval("{{ product(price, qty) }}", ctx) == 60
      assert eval("{{ product(price, missing) }}", ctx) == nil
      assert eval("{{ round(product(divide(price, 0), 100)) }}%", ctx) == nil
    end

    test "replace refuses an output past the cap before building it" do
      body = String.duplicate("w ", 20_000)
      ctx = %{document: %{"body" => body}}

      assert eval(~s|{{ replace(body, " ", body) }}|, ctx) == nil

      assert eval(~s|{{ replace(body, "w", "x") }}|, ctx) == String.replace(body, "w", "x")
    end

    test "and, or, not and is_empty" do
      ctx = %{fields: %{"a" => "x", "b" => ""}}

      assert eval("{{ and(a, title) }}", ctx) == true
      assert eval("{{ and(a, b) }}", ctx) == false
      assert eval("{{ or(b, a) }}", ctx) == true
      assert eval("{{ not(b) }}", ctx) == true
      assert eval("{{ is_empty(b) }}", ctx) == true
      assert eval("{{ is_empty(a) }}", ctx) == false
    end

    test "replace" do
      assert eval(~s|{{ replace(title, "World", "Kiln") }}|) == "Hello Kiln"
      assert eval(~s|{{ replace(title, "", "x") }}|) == "Hello World"
    end

    test "dates read ISO dates and datetimes, and blank anything else" do
      ctx = %{fields: %{"from" => "2026-02-27", "to" => "2026-03-02T09:30:00", "junk" => "soon"}}

      assert eval("{{ days_between(from, to) }}", ctx) == 3
      assert eval("{{ days_between(to, from) }}", ctx) == -3
      assert eval("{{ days_between(from, junk) }}", ctx) == nil
      assert eval("{{ year(to) }}", ctx) == 2026
      assert eval(~s|{{ format_date(from, "%B %-d, %Y") }}|, ctx) == "February 27, 2026"
      assert eval(~s|{{ format_date(from, "") }}|, ctx) == "2026-02-27"
      assert eval(~s|{{ format_date(junk, "%Y") }}|, ctx) == nil
    end

    # The pattern is the author's. `Calendar.strftime/2` refuses a padding
    # width over 1024 (Elixir 1.20), so a pattern cannot ask for gigabytes of
    # padding; this pins that the refusal is what a formula sees, at once.
    #
    # The refusal is the proof: it is raised while the pattern is read, before
    # any padding is built, so the formula ends `{:raised, ...}` with nothing
    # padded. The clock is only a backstop for an Elixir that pads instead of
    # refusing (ten billion digits would not finish in ten seconds); a 1 s
    # budget measured the host, failing at 1.89 s under a loaded suite.
    test "a format_date pattern cannot request unbounded padding" do
      ctx = %{fields: %{"from" => "2026-02-27"}}
      source = ~s|{{ format_date(from, "%09999999999d") }}|

      {micros, result} = :timer.tc(fn -> Computed.evaluate_checked(source, context(ctx)) end)

      assert {:error, {:raised, message}} = result
      assert message =~ "width must be at most"
      assert micros < 10_000_000

      # And `evaluate/2`, which every write goes through, blanks it.
      assert eval(source, ctx) == nil
    end
  end

  describe "today() and the dates it's compared with" do
    test "today() is the context's pinned date, never a clock" do
      assert eval("{{ today() }}", %{today: ~D[2026-10-17]}) == "2026-10-17"
      assert eval("{{ today() }}", %{today: ~D[1999-12-31]}) == "1999-12-31"
    end

    test "without a pinned date, today() is blank rather than now" do
      assert eval("{{ today() }}") == nil

      assert eval("{{ days_between(today(), due) }} days", %{fields: %{"due" => "2026-10-20"}}) ==
               nil
    end

    test "days until, days since and expired read the pinned date" do
      ctx = %{today: ~D[2026-10-17], fields: %{"due" => "2026-10-20", "ends" => "2026-10-01"}}

      assert eval("{{ days_between(today(), due) }}", ctx) == 3
      assert eval("{{ days_between(today(), ends) }}", ctx) == -16
      # ISO dates order as text, so "expired?" is a plain comparison.
      assert eval("{{ less_than(ends, today()) }}", ctx) == true
      assert eval("{{ less_than(due, today()) }}", ctx) == false
    end

    test "the same formula moves when — and only when — the pinned date does" do
      formula = "{{ days_between(today(), due) }}"
      fields = %{"due" => "2026-10-20"}

      assert eval(formula, %{today: ~D[2026-10-17], fields: fields}) == 3
      assert eval(formula, %{today: ~D[2026-10-17], fields: fields}) == 3
      assert eval(formula, %{today: ~D[2026-10-18], fields: fields}) == 2
    end

    test "today() takes no arguments" do
      assert {:error, message} = Computed.parse("{{ today(1) }}")
      assert message =~ "today() takes 0 argument(s), got 1"
    end

    test "years_between counts whole years, completing on the anniversary" do
      ctx = %{fields: %{"born" => "1990-10-17", "leap" => "2000-02-29"}}
      years = &eval("{{ years_between(born, on) }}", %{fields: Map.put(ctx.fields, "on", &1)})

      assert years.("2026-10-16") == 35
      assert years.("2026-10-17") == 36
      assert years.("2026-10-17T23:00:00Z") == 36
      assert years.("1980-10-17") == -10
      assert years.("soon") == nil

      leap = &eval("{{ years_between(leap, on) }}", %{fields: Map.put(ctx.fields, "on", &1)})
      assert leap.("2001-02-28") == 0
      assert leap.("2001-03-01") == 1
      assert leap.("2004-02-29") == 4
    end
  end

  describe "time-dependent formulas" do
    test "a formula that calls today() anywhere is time-dependent" do
      assert Computed.time_dependent?("{{ today() }}")
      assert Computed.time_dependent?("Due in {{ days_between(today(), due) }} days")
      assert Computed.time_dependent?(~s|{{ if(less_than(ends, today()), "Expired", "") }}|)
      assert {:ok, template} = Computed.parse("{{ years_between(born, today()) }}")
      assert Computed.time_dependent?(template)
    end

    test "a field or literal merely named today is not" do
      refute Computed.time_dependent?("{{ today }}")
      refute Computed.time_dependent?("{{ field.today }}")
      refute Computed.time_dependent?(~s|{{ concat("today()", title) }}|)
      refute Computed.time_dependent?("today() {{ title }}")
      refute Computed.time_dependent?("{{ days_between(start, finish) }}")
    end

    test "a formula that doesn't parse, or none at all, is not" do
      refute Computed.time_dependent?("{{ today(")
      refute Computed.time_dependent?(nil)
    end
  end

  describe "the catalog" do
    test "lists exactly the callable functions, with their real arities" do
      catalog = Computed.catalog()

      assert Enum.map(catalog, & &1.name) |> Enum.sort() == Computed.functions()

      for %{name: name, signature: signature, summary: summary, arities: arities} <- catalog do
        assert String.starts_with?(signature, name <> "("), "#{name}'s signature is #{signature}"
        assert summary != ""

        arity = if arities == :variadic, do: 2, else: Enum.max(arities)
        args = List.duplicate("title", arity) |> Enum.join(", ")
        assert {:ok, _} = Computed.parse("{{ #{name}(#{args}) }}")
      end
    end
  end

  describe "lists (#2682)" do
    defp lists do
      %{
        fields: %{
          "scores" => [3, 4.5, "2"],
          "tags" => ["mint", "", "sage"],
          "dates" => ["2026-03-08", "2026-01-15", "2026-12-01"],
          "times" => ["2026-03-08T10:00:00", "2026-03-08", "2026-03-08T09:30:00"],
          "stale" => 7,
          "mixed" => [5, %{"stale" => "object"}, nil, "x"],
          "gallery" => [%{"id" => "a", "url" => "/a.jpg"}],
          "bonus" => 10
        }
      }
    end

    test "sum, avg, min and max spread a list's items" do
      assert eval("{{ sum(scores) }}", lists()) == 9.5
      assert eval("{{ sum(scores, bonus) }}", lists()) == 19.5
      assert eval("{{ avg(scores) }}", lists()) == 9.5 / 3
      assert eval("{{ min(scores) }}", lists()) == 2
      assert eval("{{ max(scores, bonus) }}", lists()) == 10
      assert eval("{{ avg(tags) }}", lists()) == nil
    end

    test "min and max apply a date-time's offset" do
      ctx = %{fields: %{"at" => ["2026-03-08T23:00:00-05:00", "2026-03-09T01:00:00Z"]}}
      assert eval("{{ max(at) }}", ctx) == "2026-03-08T23:00:00-05:00"
      assert eval("{{ min(at) }}", ctx) == "2026-03-09T01:00:00Z"
    end

    test "count counts the non-blank items" do
      assert eval("{{ count(tags) }}", lists()) == 2
      assert eval("{{ count(scores, bonus, missing) }}", lists()) == 4
      assert eval("{{ count(gallery) }}", lists()) == 1
      assert eval("{{ count(missing) }}", lists()) == 0
    end

    test "min and max use dates when there are no numbers" do
      assert eval("{{ min(dates) }}", lists()) == "2026-01-15"
      assert eval("{{ max(dates) }}", lists()) == "2026-12-01"
      # A date is its day's start; a date-time keeps its time.
      assert eval("{{ min(times) }}", lists()) == "2026-03-08"
      assert eval("{{ max(times) }}", lists()) == "2026-03-08T10:00:00"
      # Numbers win when there are any.
      assert eval("{{ max(dates, bonus) }}", lists()) == 10
      assert eval("{{ format_date(max(dates), \"%Y\") }}", lists()) == "2026"
    end

    test "interpolation and the text functions join a list with \", \"" do
      assert eval("{{ tags }} tea", lists()) == "mint, sage tea"
      assert eval("{{ upcase(tags) }}", lists()) == "MINT, SAGE"
      assert eval("{{ contains(tags, \"sage\") }}", lists()) == true
      assert eval("{{ join(\" / \", tags, bonus) }}", lists()) == "mint / sage / 10"
      assert eval("{{ concat(tags, \"!\") }}", lists()) == "mint, sage!"
      assert eval("{{ scores }} pts", lists()) == "3, 4.5, 2 pts"
      # A list of objects has no text, as before.
      assert eval("{{ gallery }} x", lists()) == "x"
      # A list holding nothing is absent: the label alone is no value.
      assert eval("{{ none }} tea", %{fields: %{"none" => [""]}}) == nil
    end

    test "a stale bare value reads as a one-item list, a stale object as nothing" do
      assert eval("{{ sum(stale) }}", lists()) == 7
      assert eval("{{ count(stale) }}", lists()) == 1
      assert eval("{{ sum(mixed) }}", lists()) == 5
      assert eval("{{ count(mixed) }}", lists()) == 3
      assert eval("{{ mixed }}", lists()) == [5, %{"stale" => "object"}, nil, "x"]
      assert eval("{{ mixed }} !", lists()) == "5, x !"
    end

    test "a whole-template list is still the list itself" do
      assert eval("{{ tags }}", lists()) == ["mint", "", "sage"]
      assert Computed.to_text(["mint", "", "sage"]) == "mint, sage"
    end
  end
end
