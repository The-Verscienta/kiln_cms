defmodule KilnCMS.Search.NameFieldScopeTest do
  @moduledoc """
  A field flagged `names_record` names the records of the type that flags it,
  on the site that flags it, and no others. Dynamic types share one table
  (`KilnCMS.CMS.Entry`), so a name one type flags must not make a same-named
  field of another type matchable: that field may be private. Pinned across
  the alias and compound legs of `KilnCMS.Search.hybrid/3`, the term gate
  (`KilnCMS.Search.TermEvidence`) and the name terms
  (`KilnCMS.Search.NameTerms`).
  """
  # async: false — flagged fields and name terms are cached per org in a global
  # cache, and one test sets the global `KilnCMS.Search` app env.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Entry
  alias KilnCMS.Search
  alias KilnCMS.Search.NameTerms
  alias KilnCMS.Search.TermEvidence

  @gate %{min_share: 0.6, min_share_named: 0.5, one_typo_length: 2, two_typo_length: 8}

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "nfs-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp type(admin, opts \\ []) do
    CMS.create_type_definition!(
      %{name: "nfs#{uniq()}", label: "Type"},
      [actor: admin] ++ opts
    )
  end

  defp field(admin, type, attrs, opts \\ []) do
    %{type_definition_id: type.id, name: "code", label: "Code", field_type: :string}
    |> Map.merge(attrs)
    |> CMS.create_field_definition!([actor: admin] ++ opts)
  end

  defp publish(admin, type, title, custom_fields, opts \\ []) do
    entry =
      %{
        title: title,
        slug: "nfs-#{uniq()}",
        type_definition_id: type.id,
        custom_fields: custom_fields
      }
      |> CMS.create_entry!([actor: admin] ++ opts)
      |> CMS.publish_entry!([actor: admin] ++ opts)

    KilnCMS.DataCase.drain_oban()
    entry
  end

  # The legs that found `entry` for `query`, as an anonymous reader.
  defp legs(entry, query, opts \\ []) do
    Entry
    |> Search.hybrid(query, [actor: nil] ++ opts)
    |> Enum.find(&(&1.id == entry.id))
    |> case do
      nil -> nil
      hit -> Enum.sort(Search.hit_legs(hit))
    end
  end

  # authorize?: false — the legs are internal to fusion and have no code
  # interface; the subject is their filter, with no rewrite or prefilter of
  # `Search.hybrid/3` in front of it.
  defp leg_read(action, args, tenant \\ KilnCMS.Accounts.default_org_id()) do
    Entry
    |> Ash.Query.for_read(action, Map.put(args, :locale, "en"), tenant: tenant)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end

  defp alias_read(query), do: leg_read(:search_alias, %{query: query})
  defp compound_read(span), do: leg_read(:search_compound, %{variants: [span], spans: [span]})

  # Where `entry` stands in the results for `query`, and at what score.
  defp standing(entry, query) do
    hits = Search.hybrid(Entry, query, actor: nil)
    index = Enum.find_index(hits, &(&1.id == entry.id))
    {index, index && Search.hit_score(Enum.at(hits, index)), length(hits)}
  end

  defp assess(query, opts \\ []) do
    TermEvidence.assess(Entry, query, "en", [actor: nil] ++ opts, @gate)
  end

  # One type flags `code` as a name; another keeps a private `code`.
  defp two_types(admin, opts \\ []) do
    flagging = type(admin, opts)
    field(admin, flagging, %{names_record: true}, opts)
    keeping = type(admin, opts)
    field(admin, keeping, %{private: true}, opts)
    {flagging, keeping}
  end

  describe "a private field whose name another type flags" do
    setup %{admin: admin} do
      {flagging, keeping} = two_types(admin)
      ada = publish(admin, keeping, "Ada Lovelace", %{"code" => "Secretword"})
      %{flagging: flagging, keeping: keeping, ada: ada}
    end

    test "is matched by no leg: a right guess reads like a wrong one", %{ada: ada} do
      wrong = legs(ada, "ada wrongword")
      assert is_list(wrong)
      assert legs(ada, "ada secretword") == wrong
      refute :alias in wrong

      # Written spaced, the guess would reach the compound leg as a rewrite.
      assert legs(ada, "ada secret word") == legs(ada, "ada wrong word")
      assert legs(ada, "secretword") == nil
      assert legs(ada, "secret word") == nil
    end

    test "ranks the same for a right guess as for a wrong one",
         %{admin: admin, flagging: flagging, keeping: keeping, ada: ada} do
      # Other records the guess's first word finds, of both types, so the
      # row has a position to move from.
      publish(admin, flagging, "Ada Byron", %{"code" => "Analyst"})
      publish(admin, keeping, "Ada King", %{})

      {index, score, count} = standing(ada, "ada wrongword")
      assert is_integer(index) and is_float(score)
      assert count == 3
      assert standing(ada, "ada secretword") == {index, score, count}

      # Written spaced, the term gate turns both away alike.
      assert standing(ada, "ada secret word") == standing(ada, "ada wrong word")
    end

    test "is not matched by the alias or compound leg's own filter",
         %{admin: admin, flagging: flagging, ada: ada} do
      widget = publish(admin, flagging, "Widget", %{"code" => "Secretword"})

      # No stored names on either row, so the prefilter passes both and the
      # match alone decides.
      KilnCMS.Repo.query!("UPDATE entries SET search_weighted = NULL WHERE id = ANY($1)", [
        Enum.map([ada.id, widget.id], &Ecto.UUID.dump!/1)
      ])

      assert alias_read("ada secretword") == [widget.id]
      assert compound_read("secretword") == [widget.id]
    end

    test "is no evidence for the term gate, exact or near" do
      wrong = assess("ada wrongword")
      assert wrong.evidenced == MapSet.new(["ada"])

      for guess <- ["secretword", "secretwork", "secretwo"] do
        judged = assess("ada #{guess}")
        assert judged.evidenced == MapSet.new(["ada"])
        assert judged.names == MapSet.new(["ada"])
        assert judged.corrections == %{}
        assert %{judged | terms: wrong.terms} == wrong
      end
    end

    test "gives the site no name term" do
      dictionary = NameTerms.dictionary(nil)
      assert MapSet.member?(dictionary, "ada lovelace")
      refute MapSet.member?(dictionary, "secretword")
    end

    test "leaves the flagging type's own names matching", %{admin: admin, flagging: flagging} do
      widget = publish(admin, flagging, "Widget", %{"code" => "Zephyr Code"})

      assert :alias in legs(widget, "zephyr code")
      assert :compound in legs(widget, "zephyrcode")
      assert MapSet.member?(NameTerms.dictionary(nil), "zephyr code")

      judged = assess("zephyr")
      assert judged.names == MapSet.new(["zephyr"])

      near = assess("zephir")
      assert near.evidenced == MapSet.new(["zephir"])
      assert near.corrections == %{"zephir" => "zephyr"}
    end
  end

  describe "on another site" do
    setup do
      other =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "other",
          slug: "nfs-#{uniq()}",
          status: :active
        })

      %{other: other}
    end

    test "the site's own flagged names match", %{admin: admin, other: other} do
      # The default site flags `code`; this one flags `sku`.
      field(admin, type(admin), %{names_record: true})
      catalog = type(admin, tenant: other)
      field(admin, catalog, %{name: "sku", names_record: true}, tenant: other)
      lamp = publish(admin, catalog, "Lamp", %{"sku" => "Quill Name"}, tenant: other)

      assert :alias in legs(lamp, "quill name", tenant: other)
      assert :compound in legs(lamp, "quillname", tenant: other)
      assert assess("quill", tenant: other).names == MapSet.new(["quill"])
    end

    test "the semantic route's exemption for a named record reads the site's own names",
         %{admin: admin, other: other} do
      original = Application.get_env(:kiln_cms, KilnCMS.Search, [])
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Search, original) end)

      # A floor nothing passes but a record the query names.
      Application.put_env(
        :kiln_cms,
        KilnCMS.Search,
        Keyword.merge(original, KilnCMS.StubEmbedder.search_env() ++ [semantic_max_distance: 0.0])
      )

      field(admin, type(admin), %{names_record: true})
      catalog = type(admin, tenant: other)
      field(admin, catalog, %{name: "sku", names_record: true}, tenant: other)
      # Flagged on this site too, by the catalog type only.
      field(admin, catalog, %{names_record: true}, tenant: other)
      lamp = publish(admin, catalog, "Lamp", %{"sku" => "Quill Name"}, tenant: other)

      keeping = type(admin, tenant: other)
      field(admin, keeping, %{private: true}, tenant: other)
      publish(admin, keeping, "Ada Lovelace", %{"code" => "Secretword"}, tenant: other)

      named = fn query ->
        query
        |> CMS.semantic_search_published_entries!(%{locale: "en"}, actor: nil, tenant: other)
        |> Enum.map(& &1.id)
      end

      # The query holds the flagged name and not the title.
      assert named.("the quill name") == [lamp.id]
      # Shares a word with the private row's title, so the name prefilter
      # passes the row, and does not hold the title: only the field's value
      # could name it.
      assert named.("ada the secretword") == []
    end

    test "a name the default site flags does not match a private field here",
         %{admin: admin, other: other} do
      field(admin, type(admin), %{names_record: true})
      keeping = type(admin, tenant: other)
      field(admin, keeping, %{private: true}, tenant: other)
      ada = publish(admin, keeping, "Ada Lovelace", %{"code" => "Secretword"}, tenant: other)

      wrong = legs(ada, "ada wrongword", tenant: other)
      assert is_list(wrong)
      assert legs(ada, "ada secretword", tenant: other) == wrong
      assert legs(ada, "secretword", tenant: other) == nil
      assert assess("ada secretword", tenant: other).evidenced == MapSet.new(["ada"])
      refute MapSet.member?(NameTerms.dictionary(other), "secretword")
    end
  end
end
