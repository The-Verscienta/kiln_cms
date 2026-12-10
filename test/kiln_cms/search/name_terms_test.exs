defmodule KilnCMS.Search.NameTermsTest do
  @moduledoc """
  Names written spaced or joined (proposal A5): `KilnCMS.Search.NameTerms`
  rewrites the query against the site's name terms, and the compound leg of
  `KilnCMS.Search.hybrid/3` matches the rewrites against titles and flagged
  name fields — `huangqi` finds Huang Qi, `xiao yao san` finds Xiaoyaosan.
  """
  # async: false — the hybrid tests read the global `KilnCMS.Search` app env.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Search
  alias KilnCMS.Search.NameTerms

  defp dict(words), do: MapSet.new(words)

  describe "variants/2" do
    test "joins adjacent words into a name term, two or three at a time" do
      assert NameTerms.variants("He Gu", dict(~w(hegu))) == [{"hegu", "hegu"}]

      assert NameTerms.variants("xiao yao san pills", dict(~w(xiaoyaosan))) ==
               [{"xiaoyaosan pills", "xiaoyaosan"}]

      assert NameTerms.variants("SP 9", dict(~w(sp9))) == [{"sp9", "sp9"}]
    end

    test "splits a word into two or three name terms" do
      assert NameTerms.variants("huangqi", dict(~w(huang qi))) == [{"huang qi", "huang qi"}]

      assert NameTerms.variants("is xiaoyaosan safe", dict(~w(xiao yao san))) ==
               [{"is xiao yao san safe", "xiao yao san"}]

      assert NameTerms.variants("hegu", dict(~w(he gu))) == [{"he gu", "he gu"}]
    end

    test "a one-character part must be a number" do
      assert NameTerms.variants("SP9", dict(~w(sp 9))) == [{"sp 9", "sp 9"}]
      assert NameTerms.variants("spa", dict(~w(sp a))) == []
    end

    test "accents and case are folded the way the dictionary is" do
      assert NameTerms.variants("Huángqí", dict(~w(huang qi))) == [{"huang qi", "huang qi"}]
    end

    test "nothing to join or split is no variants" do
      assert NameTerms.variants("huang qi tea", dict(~w(huang qi tea))) == []
      assert NameTerms.variants("huangqi", dict(~w(huang))) == []
      assert NameTerms.variants("huangqi", MapSet.new()) == []
      assert NameTerms.variants("", dict(~w(huang qi))) == []
    end
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "nt-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "nt-#{System.unique_integer([:positive])}"

  defp publish(admin, attrs) do
    page = CMS.create_page!(Map.put(attrs, :slug, slug()), actor: admin)
    CMS.publish_page!(page, %{}, actor: admin)
  end

  defp name_field(admin, name) do
    CMS.create_field_definition!(
      %{content_type: :page, name: name, label: name, field_type: :string, names_record: true},
      actor: admin
    )
  end

  describe "dictionary/1" do
    test "holds the words of published titles and flagged names, folded" do
      admin = admin()
      name_field(admin, "pinyin")
      publish(admin, %{title: "Astragalus Root", custom_fields: %{"pinyin" => "Huáng Qí"}})

      terms = NameTerms.dictionary(nil)
      assert MapSet.subset?(dict(~w(astragalus root huang qi)), terms)
    end

    test "no split is made from text that is not a name" do
      admin = admin()

      # The words are on the site — in a field nobody flagged as a name, and
      # in the title of a draft — but in no published name.
      CMS.create_field_definition!(
        %{content_type: :page, name: "notes", label: "Notes", field_type: :string},
        actor: admin
      )

      publish(admin, %{title: "Milk Vetch", custom_fields: %{"notes" => "zhong wen"}})
      CMS.create_page!(%{title: "Bai Zhu", slug: slug()}, actor: admin)

      terms = NameTerms.dictionary(nil)
      refute MapSet.member?(terms, "zhong")
      refute MapSet.member?(terms, "bai")
      assert NameTerms.variants("zhongwen", terms) == []
      assert NameTerms.variants("baizhu", terms) == []
      assert NameTerms.variants("milkvetch", terms) == [{"milk vetch", "milk vetch"}]
    end
  end

  describe "the compound leg in hybrid/3" do
    # Verscienta's evidence: `huangqi` reached Huang Qi at rank 30, and
    # `xiaoyaosan` and `He Gu` not at all. The catalogue carries near
    # neighbours sharing a word with each target, so a top-3 is earned.
    @neighbours [
      "Huang Lian",
      "Huang Bai",
      "Dang Gui",
      "Xiao Chai Hu Tang",
      "Xiao Jian Zhong Tang",
      "He Shou Wu",
      "Gu Sui Bu",
      "SP 6",
      "ST 36"
    ]

    defp catalogue(admin, names) do
      for title <- @neighbours, do: publish(admin, %{title: title})
      targets = Map.new(names, fn name -> {name, publish(admin, %{title: name})} end)
      KilnCMS.DataCase.drain_oban()
      targets
    end

    defp top3(query) do
      Search.hybrid(:page, query, actor: nil) |> Enum.take(3) |> Enum.map(& &1.id)
    end

    test "a joined query finds the name written spaced" do
      targets = catalogue(admin(), ["Huang Qi", "Xiao Yao San", "He Gu", "SP 9"])

      for {query, name} <- [
            {"huangqi", "Huang Qi"},
            {"xiaoyaosan", "Xiao Yao San"},
            {"hegu", "He Gu"},
            {"SP9", "SP 9"}
          ] do
        assert targets[name].id in top3(query), "#{query} should find #{name} in the top 3"
      end

      [hit] = Search.hybrid(:page, "huangqi", actor: nil) |> Enum.take(1)
      assert :compound in Search.hit_legs(hit)

      # Explain reports it like the title leg: a rank, and no raw score.
      [explained] = Search.hybrid(:page, "huangqi", actor: nil, explain: true) |> Enum.take(1)
      assert %{rank: 1, score: nil, measure: nil} = Search.hit_explain(explained).legs[:compound]
    end

    test "the global sweep makes the rewrites once and every section uses them" do
      targets = catalogue(admin(), ["Xiao Yao San"])

      %{pages: [hit | _]} = Search.global("xiaoyaosan", sections: [:pages])
      assert hit.id == targets["Xiao Yao San"].id
      assert :compound in Search.hit_legs(hit)
    end

    test "a spaced query finds the name written joined" do
      targets = catalogue(admin(), ["Huangqi", "Xiaoyaosan", "Hegu", "SP9"])

      for {query, name} <- [
            {"huang qi", "Huangqi"},
            {"xiao yao san", "Xiaoyaosan"},
            {"He Gu", "Hegu"},
            {"SP 9", "SP9"}
          ] do
        assert targets[name].id in top3(query), "#{query} should find #{name} in the top 3"
      end
    end

    test "a flagged name field is matched written the other way too" do
      admin = admin()
      name_field(admin, "pinyin")

      herb =
        publish(admin, %{title: "Astragalus", custom_fields: %{"pinyin" => "Huang Qi"}})

      catalogue(admin, [])

      [hit | _] = Search.hybrid(:page, "huangqi", actor: nil)
      assert hit.id == herb.id
      assert :compound in Search.hit_legs(hit)
    end

    test "a split names only a record holding the whole of it" do
      admin = admin()
      # "Car" and "Pet" are both name terms, so `carpet` splits — but only
      # a name containing "car pet" confirms the split.
      car = publish(admin, %{title: "Car"})
      publish(admin, %{title: "Pet"})
      car_pet = publish(admin, %{title: "Car Pet"})
      KilnCMS.DataCase.drain_oban()

      hits = Search.hybrid(:page, "carpet", actor: nil)
      compound = for hit <- hits, :compound in Search.hit_legs(hit), do: hit.id
      assert compound == [car_pet.id]
      refute car.id in compound
    end

    test "a query with nothing to rewrite runs no compound leg" do
      catalogue(admin(), ["Huang Qi"])

      refute Enum.any?(
               Search.hybrid(:page, "huang qi", actor: nil),
               &(:compound in Search.hit_legs(&1))
             )
    end
  end

  # The compound leg's prefilters (#3760): a row is read only if its title,
  # or its stored names (`name_lexemes`), hold every lexeme of some span —
  # not merely one lexeme of one, which on a pinyin catalog is every row
  # with a `qi` in it.
  describe "the compound leg's span prefilter" do
    defp compound_ids(query) do
      for hit <- Search.hybrid(:page, query, actor: nil),
          :compound in Search.hit_legs(hit),
          do: hit.id
    end

    # The leg itself, with rewrites given rather than made from the site's
    # dictionary: what a span of stop words does is a question about the
    # read, not about which rewrites `variants/2` would make. authorize?:
    # false — the leg is internal to fusion (no code interface; `hybrid/3`
    # reads it the same way) and the subject here is its filter, not its
    # read policy, which every row below would pass as published.
    defp compound_read(variants, spans) do
      KilnCMS.CMS.Page
      |> Ash.Query.for_read(:search_compound, %{variants: variants, spans: spans, locale: "en"})
      |> Ash.read!(authorize?: false, tenant: KilnCMS.Accounts.default_org_id())
      |> Enum.map(& &1.id)
    end

    # Stands in for a row whose names were stored before a field was flagged
    # or under the dedup below: its `name_lexemes` hold `names` and no more.
    defp store_names(page, names) do
      KilnCMS.Repo.query!("UPDATE pages SET search_weighted[1] = $2 WHERE id = $1", [
        Ecto.UUID.dump!(page.id),
        names
      ])
    end

    # Like the title test below, this pins results the phrase match already
    # decides; the `store_names` test after it is the one the guard decides.
    test "a name holding the whole span is found among names sharing one syllable of it" do
      admin = admin()
      name_field(admin, "pinyin")

      herb = publish(admin, %{title: "Astragalus", custom_fields: %{"pinyin" => "Huang Qi"}})

      for {title, pinyin} <- [
            {"Ginseng", "Ren Shen"},
            {"Tonic", "Bu Qi"},
            {"Coptis", "Huang Lian"}
          ],
          do: publish(admin, %{title: title, custom_fields: %{"pinyin" => pinyin}})

      publish(admin, %{title: "Qi Gong"})
      KilnCMS.DataCase.drain_oban()

      assert compound_ids("huangqi") == [herb.id]
    end

    test "a row whose stored names share only one lexeme of a span is not read" do
      admin = admin()
      name_field(admin, "pinyin")

      herb = publish(admin, %{title: "Astragalus", custom_fields: %{"pinyin" => "Huang Qi"}})
      stale = publish(admin, %{title: "Tonic", custom_fields: %{"pinyin" => "Huang Qi"}})
      KilnCMS.DataCase.drain_oban()

      # Its field still says Huang Qi, so the match alone would name it; its
      # stored names say only `qi`, which the old overlap let through.
      store_names(stale, "Tonic Qi")

      assert compound_read(["huang qi"], ["huang qi"]) == [herb.id]
    end

    # The accepted narrowing: `SetSearchText` keeps one copy of a text, so a
    # name field that is also `searchable`, equal to the SEO title, is stored
    # under the summary, not among the names. The row's other names share
    # `qi` with the span, which passed the old overlap; they do not hold
    # `huang`, so the guard turns the row away. Every other leg still reads
    # the SEO title.
    test "a searchable name equal to the SEO title is not among the stored names, and is not matched" do
      admin = admin()

      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "pinyin",
          label: "pinyin",
          field_type: :string,
          names_record: true,
          searchable: true
        },
        actor: admin
      )

      page =
        publish(admin, %{
          title: "Qi Tonic",
          seo_title: "Huang Qi",
          custom_fields: %{"pinyin" => "Huang Qi"}
        })

      KilnCMS.DataCase.drain_oban()

      %{rows: [[lexemes]]} =
        KilnCMS.Repo.query!("SELECT name_lexemes FROM pages WHERE id = $1", [
          Ecto.UUID.dump!(page.id)
        ])

      assert "qi" in lexemes
      refute "huang" in lexemes

      refute page.id in compound_read(["huang qi"], ["huang qi"])
    end

    test "a row without stored names skips the guard and takes the full match" do
      admin = admin()
      name_field(admin, "pinyin")

      herb = publish(admin, %{title: "Astragalus", custom_fields: %{"pinyin" => "Huang Qi"}})
      KilnCMS.DataCase.drain_oban()

      KilnCMS.Repo.query!("UPDATE pages SET search_weighted = NULL WHERE id = $1", [
        Ecto.UUID.dump!(herb.id)
      ])

      assert compound_read(["huang qi"], ["huang qi"]) == [herb.id]
    end

    # `name_lexemes` carries the names' runs of Han beside their lexemes;
    # neither gets in the way of the containment, and a span of Han is
    # contained like any other.
    test "a record with Han among its names is found, by a pinyin span and by a Han one" do
      admin = admin()
      name_field(admin, "pinyin")
      name_field(admin, "hanzi")

      herb =
        publish(admin, %{
          title: "Astragalus",
          custom_fields: %{"pinyin" => "Huang Qi", "hanzi" => "黄芪"}
        })

      formula =
        publish(admin, %{title: "Coptis Formula", custom_fields: %{"pinyin" => "黄连 解毒"}})

      KilnCMS.DataCase.drain_oban()

      assert compound_read(["huang qi"], ["huang qi"]) == [herb.id]
      assert compound_read(["黄连 解毒"], ["黄连 解毒"]) == [formula.id]
    end

    # The phrase `EXISTS` already turns these neighbors away, so this pins the
    # results, not the title half's containment recheck: that one only saves
    # work, and no result changes without it.
    test "a title holding the span is found, one sharing a syllable of it is not" do
      admin = admin()
      herb = publish(admin, %{title: "Huang Qi"})
      publish(admin, %{title: "Qi Gong"})
      publish(admin, %{title: "Huang Lian"})
      KilnCMS.DataCase.drain_oban()

      assert compound_read(["huang qi"], ["huang qi"]) == [herb.id]
    end

    test "spans of stop words alone match nothing and do not fail the read" do
      admin = admin()
      name_field(admin, "pinyin")
      publish(admin, %{title: "The Way", custom_fields: %{"pinyin" => "The Way"}})
      KilnCMS.DataCase.drain_oban()

      assert compound_read(["the with", "of"], ["the with", "of"]) == []

      # One span of stop words beside a real one drops out; the real one
      # still names its record.
      herb = publish(admin, %{title: "Huang Qi"})
      KilnCMS.DataCase.drain_oban()
      assert compound_read(["the with", "huang qi"], ["the with", "huang qi"]) == [herb.id]
    end
  end

  describe "the name guards run before the per-name match (#3760)" do
    # Postgres evaluates `a AND b` as written, so the guard has to come first
    # in the SQL to spare the `EXISTS` that unpacks `custom_fields` once per
    # flagged field. With two flagged fields the match is an `or`, the shape
    # Ash reordered: the guard landed after every `EXISTS` and never ran.
    test "in the alias leg and the compound leg, with two flagged fields" do
      admin = admin()
      name_field(admin, "pinyin")
      name_field(admin, "latin")
      tenant = KilnCMS.Accounts.default_org_id()

      for {action, args} <- [
            {:search_alias, %{query: "huang qi", locale: "en"}},
            {:search_compound, %{variants: ["huang qi"], spans: ["huang qi"], locale: "en"}}
          ] do
        # authorize?: false — as `compound_read/2` above: the legs are
        # internal to fusion, and the subject is the SQL's shape.
        sql =
          capture_sql(fn ->
            KilnCMS.CMS.Page
            |> Ash.Query.for_read(action, args)
            |> Ash.read!(authorize?: false, tenant: tenant)
          end)

        {guard, _} = :binary.match(sql, "name_lexemes IS NULL")
        {unpack, _} = :binary.match(sql, "jsonb_array_elements_text")
        assert guard < unpack, "#{action}: the name guard follows the per-name match"
      end
    end

    defp capture_sql(fun) do
      test = self()
      handler = "nt-sql-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() == test and meta[:source] == "pages", do: send(test, {:sql, meta[:query]})
        end,
        nil
      )

      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

      assert_received {:sql, sql}
      sql
    end
  end
end
