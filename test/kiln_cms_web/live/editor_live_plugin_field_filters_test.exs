defmodule KilnCMSWeb.EditorLivePluginFieldFiltersTest do
  @moduledoc """
  The content list's field filters and sort on plugin field types (#3412):
  a plugin field whose `graphql_kind/1` is a scalar is offered as the core
  type it maps to (`KilnCMS.CMS.ListFieldQuery.list_type/1`), so an `:int`
  field takes number ranges, a `:boolean` one a yes/no, a `:date` one a day
  range and a `:string` one text matching, and each can order the list. A
  plugin type with no kind, and a plugin list field, are not offered.

  Uses the fixture plugin's `:score` (`:int`), `:weight` (`:float`),
  `:toggle` (`:boolean`), `:deadline` (`:date`), `:tag` (`:string`, may be a
  list), `:rating` (no kind) and `:exploding` (whose `graphql_kind/1` raises
  for a field named `kaboom…`).
  """
  use KilnCMSWeb.ConnCase, async: true
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp admin do
    email = "elpff-#{uniq()}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp define!(admin, name, type, attrs \\ %{}) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :page,
          name: name,
          label: name |> String.replace_prefix("elpff_", "") |> String.capitalize(),
          field_type: type
        },
        attrs
      ),
      actor: admin
    )
  end

  defp a_page(prefix, custom_fields) do
    Ash.Seed.seed!(Page, %{
      title: "#{prefix} page #{uniq()}",
      slug: "elpff-#{uniq()}",
      state: :draft,
      custom_fields: custom_fields
    })
  end

  defp open(conn, prefix, params \\ %{}) do
    query = URI.encode_query(Map.merge(%{"type" => "page", "q" => prefix}, params))
    {:ok, lv, _html} = live(conn, "/editor?" <> query)
    lv |> element("#toggle-filters") |> render_click()
    lv
  end

  defp ids(html) do
    ~r/id="page-([0-9a-f-]{36})"/ |> Regex.scan(html) |> Enum.map(&List.last/1)
  end

  defp pick(lv, field, op) do
    lv
    |> element("#field-filter-form")
    |> render_change(%{"field" => field, "op" => op, "value" => ""})
  end

  defp add(lv, field, op, value) do
    lv
    |> element("#field-filter-form")
    |> render_submit(%{"field" => field, "op" => op, "value" => value})
  end

  setup %{conn: conn} do
    admin = admin()

    define!(admin, "elpff_score", :score)
    define!(admin, "elpff_weight", :weight)
    define!(admin, "elpff_toggle", :toggle)
    define!(admin, "elpff_deadline", :deadline)
    define!(admin, "elpff_tag", :tag)
    define!(admin, "elpff_tags", :tag, %{multiple: true})
    define!(admin, "elpff_rating", :rating)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin, prefix: "PFF#{uniq()}"}
  end

  describe "the form" do
    test "offers plugin scalars, with the control and ops of the mapped type", %{
      conn: conn,
      prefix: prefix
    } do
      lv = open(conn, prefix)

      for name <- ~w(elpff_score elpff_weight elpff_toggle elpff_deadline elpff_tag),
          do: assert(has_element?(lv, "#field-filter-field option[value=#{name}]"))

      # A list of a plugin type is offered with the list's ops (#2679).
      assert has_element?(lv, "#field-filter-field option[value=elpff_tags]")
      refute has_element?(lv, "#field-filter-field option[value=elpff_rating]")

      pick(lv, "elpff_score", "gte")
      assert has_element?(lv, "#field-filter-value[type=number][step='1']")
      assert has_element?(lv, "#field-filter-op option[value=gt]", "Greater than")
      refute has_element?(lv, "#field-filter-op option[value=contains]")

      pick(lv, "elpff_weight", "lt")
      assert has_element?(lv, "#field-filter-value[type=number][step=any]")

      pick(lv, "elpff_toggle", "eq")
      assert has_element?(lv, "select#field-filter-value option[value=true]", "Yes")
      refute has_element?(lv, "#field-filter-op option[value=gt]")

      pick(lv, "elpff_deadline", "gte")
      assert has_element?(lv, "#field-filter-value[type=date]")
      assert has_element?(lv, "#field-filter-op option[value=gte]", "From")

      pick(lv, "elpff_tag", "contains")
      assert has_element?(lv, "#field-filter-value[type=text]")
    end

    test "a plugin whose graphql_kind/1 raises does not crash the list; its field is not offered",
         %{conn: conn, admin: admin, prefix: prefix} do
      define!(admin, "kaboom_#{uniq()}", :exploding)
      page = a_page(prefix, %{"elpff_score" => 1})

      lv = open(conn, prefix)
      assert ids(render(lv)) == [page.id]
      assert has_element?(lv, "#field-filter-field option[value=elpff_score]")
      refute has_element?(lv, "#field-filter-field option[value^=kaboom]")
      refute has_element?(lv, "#field-sort option[value^='field:kaboom']")
    end

    test "a value that is not of the field's kind is refused", %{conn: conn, prefix: prefix} do
      lv = open(conn, prefix)

      for {field, op, value} <- [
            {"elpff_score", "eq", "ten"},
            {"elpff_score", "contains", "1"},
            {"elpff_toggle", "gt", "true"},
            {"elpff_deadline", "gte", "soon"},
            {"elpff_rating", "eq", "3"},
            {"elpff_tags", "eq", "rust"}
          ] do
        html =
          render_hook(lv, "add_field_filter", %{"field" => field, "op" => op, "value" => value})

        assert html =~ "not valid here"
        refute has_element?(lv, "#field-filter-chip-0")
      end
    end
  end

  describe "filtering" do
    test "an :int range compares numbers (9 is below 10)", %{conn: conn, prefix: prefix} do
      nine = a_page(prefix, %{"elpff_score" => 9})
      ten = a_page(prefix, %{"elpff_score" => 10})
      lv = open(conn, prefix)

      add(lv, "elpff_score", "gte", "10")
      assert_patch(lv)
      assert ids(render(lv)) == [ten.id]
      assert has_element?(lv, "#field-filter-chip-0", "Score ≥ 10")

      lv |> element("#field-filter-chip-0") |> render_click()
      assert_patch(lv)
      add(lv, "elpff_score", "lt", "10")
      assert_patch(lv)
      assert ids(render(lv)) == [nine.id]
    end

    test "a :float range", %{conn: conn, prefix: prefix} do
      _light = a_page(prefix, %{"elpff_weight" => 1.5})
      heavy = a_page(prefix, %{"elpff_weight" => 12.25})
      lv = open(conn, prefix)

      add(lv, "elpff_weight", "gt", "2")
      assert_patch(lv)
      assert ids(render(lv)) == [heavy.id]
    end

    test "a :boolean equality, with a Yes/No chip", %{conn: conn, prefix: prefix} do
      on = a_page(prefix, %{"elpff_toggle" => true})
      _off = a_page(prefix, %{"elpff_toggle" => false})
      lv = open(conn, prefix)

      add(lv, "elpff_toggle", "eq", "true")
      assert_patch(lv)
      assert ids(render(lv)) == [on.id]
      assert has_element?(lv, "#field-filter-chip-0", "Toggle is Yes")
    end

    test "a :date range reads as from/until", %{conn: conn, prefix: prefix} do
      _early = a_page(prefix, %{"elpff_deadline" => "2026-01-10"})
      late = a_page(prefix, %{"elpff_deadline" => "2026-06-10"})
      lv = open(conn, prefix)

      add(lv, "elpff_deadline", "gte", "2026-03-01")
      assert_patch(lv)
      assert ids(render(lv)) == [late.id]
      assert has_element?(lv, "#field-filter-chip-0", "Deadline from 2026-03-01")
    end

    test "a :string kind matches text", %{conn: conn, prefix: prefix} do
      rust = a_page(prefix, %{"elpff_tag" => "rust"})
      _go = a_page(prefix, %{"elpff_tag" => "go"})
      lv = open(conn, prefix)

      add(lv, "elpff_tag", "contains", "us")
      assert_patch(lv)
      assert ids(render(lv)) == [rust.id]
    end
  end

  describe "the field sort" do
    test "lists plugin scalars, not a plugin list or a kindless type, and orders by value", %{
      conn: conn,
      prefix: prefix
    } do
      nine = a_page(prefix, %{"elpff_score" => 9})
      ten = a_page(prefix, %{"elpff_score" => 10})
      lv = open(conn, prefix, %{"sort" => "-field:elpff_score"})

      for name <- ~w(elpff_score elpff_weight elpff_toggle elpff_deadline elpff_tag),
          do: assert(has_element?(lv, "#field-sort option[value='field:#{name}']"))

      refute has_element?(lv, "#field-sort option[value='field:elpff_tags']")
      refute has_element?(lv, "#field-sort option[value='field:elpff_rating']")

      assert ids(render(lv)) == [ten.id, nine.id]

      lv |> form("#content-filter", %{"sort" => "field:elpff_score"}) |> render_change()
      assert_patch(lv)
      assert ids(render(lv)) == [nine.id, ten.id]
    end
  end
end
