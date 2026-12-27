defmodule KilnCMS.Search.NameMatchTest do
  @moduledoc """
  The alias and compound legs' match on a record's flagged name fields
  (`KilnCMS.CMS.Content.alias_filter/1`, `compound_filter/1`): one pass over
  `custom_fields` for every flagged field (#3760). Pinned here: which stored
  values name a record, and that no other field, site or unpublished record
  answers.
  """
  # async: false — flagged and private fields are cached per org in a global cache.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Search
  alias KilnCMS.Test.QueryCounting

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "nm-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    for name <- ["pinyin", "latin"], do: field(admin, %{name: name, names_record: true})
    %{admin: admin}
  end

  defp field(admin, attrs, opts \\ []) do
    %{content_type: :page, label: attrs.name, field_type: :string}
    |> Map.merge(attrs)
    |> CMS.create_field_definition!([actor: admin] ++ opts)
  end

  defp create(admin, attrs, opts \\ []) do
    %{title: "Herb", slug: "nm-#{System.unique_integer([:positive])}"}
    |> Map.merge(attrs)
    |> CMS.create_page!([actor: admin] ++ opts)
  end

  defp publish(admin, attrs, opts \\ []) do
    page = admin |> create(attrs, opts) |> CMS.publish_page!(%{}, [actor: admin] ++ opts)
    KilnCMS.DataCase.drain_oban()
    page
  end

  # `custom_fields` as given, whatever the write path would have made of it,
  # and no stored names, so the prefilter passes the row and the match alone
  # decides.
  defp store_raw(page, json) do
    KilnCMS.Repo.query!(
      "UPDATE pages SET custom_fields = $2::text::jsonb, search_weighted = NULL WHERE id = $1",
      [Ecto.UUID.dump!(page.id), json]
    )

    page
  end

  # authorize?: false — the legs are internal to fusion and have no code
  # interface; the subject is their filter. The policy tests below go through
  # `Search.hybrid/3`.
  defp alias_read(query, tenant \\ KilnCMS.Accounts.default_org_id()),
    do: read(:search_alias, %{query: query, locale: "en"}, tenant)

  defp compound_read(span, tenant \\ KilnCMS.Accounts.default_org_id()),
    do: read(:search_compound, %{variants: [span], spans: [span], locale: "en"}, tenant)

  defp read(action, args, tenant \\ KilnCMS.Accounts.default_org_id()) do
    KilnCMS.CMS.Page
    |> Ash.Query.for_read(action, args, tenant: tenant)
    |> Ash.read!(authorize?: false)
    |> Enum.map(& &1.id)
  end

  defp leg_ids(query, leg, opts) do
    for hit <- Search.hybrid(:page, query, opts), leg in Search.hit_legs(hit), do: hit.id
  end

  describe "what names a record" do
    test "any flagged field, as a scalar or as any item of a list", %{admin: admin} do
      for json <- [
            ~s({"pinyin": "Huang Qi"}),
            ~s({"latin": "Huang Qi"}),
            ~s({"pinyin": "Bai Zhu", "latin": "Huang Qi"}),
            ~s({"latin": ["Bai Zhu", null, "", "Huang Qi"]}),
            ~s({"pinyin": null, "latin": ["Huang Qi"]})
          ] do
        page = admin |> create(%{}) |> store_raw(json)

        assert alias_read("huang qi tea") == [page.id], json
        assert compound_read("huang qi") == [page.id], json
        store_raw(page, "{}")
      end
    end

    test "a number, as its text", %{admin: admin} do
      page = admin |> create(%{}) |> store_raw(~s({"pinyin": 36}))

      assert alias_read("point 36") == [page.id]
      assert alias_read("point 37") == []
    end

    test "a Han name, for a query that is exactly it", %{admin: admin} do
      page = admin |> create(%{}) |> store_raw(~s|{"latin": ["Coptis", "黄连 (huáng lián)"]}|)
      admin |> create(%{}) |> store_raw(~s({"latin": "黄连解毒汤"}))

      assert alias_read("黄连") == [page.id]
    end

    test "nothing else: an empty name, a null, two names' words together, a map that is no object",
         %{admin: admin} do
      for json <- [
            ~s({"pinyin": "", "latin": null}),
            ~s({"pinyin": [], "latin": [""]}),
            ~s({"pinyin": ["Huang", "Bai"], "latin": "Qi Gong"}),
            ~s(["pinyin", "Huang Qi"]),
            ~s("Huang Qi"),
            "null"
          ] do
        admin |> create(%{}) |> store_raw(json)
      end

      assert compound_read("huang qi") == []
      # "Huang" alone is a name in that query; "Huang Qi" and "Qi Gong" are not.
      assert alias_read("bu qi") == []
    end
  end

  describe "what never answers" do
    # The rows carry no stored names, so nothing but the field's own name
    # keeps the value out: the prefilter lets every one of them through.
    test "a private field, or one that is not flagged, holding the name", %{admin: admin} do
      field(admin, %{name: "vault", private: true})
      field(admin, %{name: "motto"})

      for name <- ["vault", "motto", "undeclared"],
          value <- [~s("Huang Qi"), ~s(["Huang Qi"]), ~s({"pinyin": "Huang Qi"})] do
        admin |> create(%{}) |> store_raw(~s({"pinyin": "Bai Zhu", "#{name}": #{value}}))
      end

      assert alias_read("huang qi") == []
      assert compound_read("huang qi") == []

      named = admin |> create(%{}) |> store_raw(~s({"vault": "x", "pinyin": "Huang Qi"}))
      assert alias_read("huang qi") == [named.id]
      assert compound_read("huang qi") == [named.id]
    end

    test "another site's record, and a field only another site flags", %{admin: admin} do
      other =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "other",
          slug: "nm-#{System.unique_integer([:positive])}",
          status: :active
        })

      field(admin, %{name: "trade_name", names_record: true}, tenant: other)

      theirs =
        publish(admin, %{custom_fields: %{"trade_name" => "Huang Qi"}}, tenant: other)

      ours = publish(admin, %{custom_fields: %{"latin" => "Huang Qi"}})

      # Stored under the other site's field name on this one: not a name here.
      admin |> create(%{}) |> store_raw(~s({"trade_name": "Huang Qi"}))

      for {query, leg} <- [{"huang qi", :alias}, {"huangqi", :compound}] do
        assert leg_ids(query, leg, actor: nil) == [ours.id]

        refute ours.id in Enum.map(
                 Search.hybrid(:page, query, actor: nil, tenant: other),
                 & &1.id
               )
      end

      for read <- [&alias_read/2, &compound_read/2] do
        assert read.("huang qi", KilnCMS.Accounts.default_org_id()) == [ours.id]
        assert read.("huang qi", other.id) == [theirs.id]
      end
    end

    test "a draft, to a reader who may not see it", %{admin: admin} do
      published = publish(admin, %{custom_fields: %{"pinyin" => "Huang Qi"}})
      draft = create(admin, %{custom_fields: %{"latin" => "Huang Qi"}})
      KilnCMS.DataCase.drain_oban()

      for {query, leg} <- [{"huang qi", :alias}, {"huangqi", :compound}] do
        assert leg_ids(query, leg, actor: nil) == [published.id]
        assert Enum.sort(leg_ids(query, leg, actor: admin)) == Enum.sort([published.id, draft.id])
      end
    end
  end

  test "one pass over custom_fields covers all the flagged fields" do
    for {action, args} <- [
          {:search_alias, %{query: "huang qi", locale: "en"}},
          {:search_alias, %{query: "黄连", locale: "en"}},
          {:search_compound, %{variants: ["huang qi"], spans: ["huang qi"], locale: "en"}}
        ] do
      {_ids, queries} = QueryCounting.queries(fn -> read(action, args) end)
      [%{sql: sql}] = Enum.filter(queries, &(&1.source == "pages"))

      assert length(String.split(sql, "jsonb_each(")) == 2, "#{action}:\n#{sql}"
      assert length(String.split(sql, "jsonb_array_elements_text(")) == 2, "#{action}:\n#{sql}"
    end
  end
end
