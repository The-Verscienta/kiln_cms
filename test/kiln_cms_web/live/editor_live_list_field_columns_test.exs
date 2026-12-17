defmodule KilnCMSWeb.EditorLiveListFieldColumnsTest do
  @moduledoc """
  List-valued custom fields on the content list (#2679): a scalar list, a
  multiple select and a list of people can be columns, their cell joins the
  items, the filter form offers `has`/`has_none`/`count` for them, and they
  are never offered as a sort.
  """
  use KilnCMSWeb.ConnCase, async: true
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp admin do
    email = "lfcols-#{uniq()}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      name: "List Admin",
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

  defp define!(admin, name, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{content_type: :page, name: name, label: String.capitalize(name)}, attrs),
      actor: admin
    )
  end

  defp a_page(prefix, custom_fields) do
    Ash.Seed.seed!(Page, %{
      title: "#{prefix} page #{uniq()}",
      slug: "lfcols-#{uniq()}",
      state: :draft,
      custom_fields: custom_fields
    })
  end

  defp open(conn, prefix, params \\ %{}) do
    query = URI.encode_query(Map.merge(%{"type" => "page", "q" => prefix}, params))
    {:ok, lv, html} = live(conn, "/editor?" <> query)
    {lv, html}
  end

  defp ids(html) do
    ~r/id="page-([0-9a-f-]{36})"/ |> Regex.scan(html) |> Enum.map(&List.last/1) |> Enum.uniq()
  end

  setup %{conn: conn} do
    admin = admin()
    prefix = "LFC#{uniq()}"

    define!(admin, "lfc_herbs", %{field_type: :string, multiple: true})

    define!(admin, "lfc_tags", %{
      field_type: :select,
      multiple: true,
      options: ["veg", "hot"],
      option_labels: %{"veg" => "Vegetarian"}
    })

    define!(admin, "lfc_owners", %{field_type: :user, multiple: true})

    Accounts.set_content_list_columns!(
      admin,
      Accounts.default_org_id(),
      "page",
      ["lfc_herbs", "lfc_tags", "lfc_owners"],
      actor: admin
    )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin, prefix: prefix}
  end

  test "a list's cell joins its items as the single field shows each", ctx do
    gone = Ecto.UUID.generate()

    page =
      a_page(ctx.prefix, %{
        "lfc_herbs" => ["mint", "sage"],
        "lfc_tags" => ["veg", "hot"],
        "lfc_owners" => [ctx.admin.id, gone]
      })

    {lv, _html} = open(ctx.conn, ctx.prefix)
    row = lv |> element("#page-#{page.id}") |> render()

    assert row =~ "mint, sage"
    assert row =~ "Vegetarian, hot"
    assert row =~ "List Admin, Unavailable"
  end

  test "the filter form offers has, has_none and count, and a list is no sort", ctx do
    both = a_page(ctx.prefix, %{"lfc_herbs" => ["mint", "sage"]})
    mint = a_page(ctx.prefix, %{"lfc_herbs" => ["mint"]})
    none = a_page(ctx.prefix, %{})

    {lv, _html} = open(ctx.conn, ctx.prefix)
    lv |> element("#toggle-filters") |> render_click()

    lv
    |> element("#field-filter-form")
    |> render_change(%{"field" => "lfc_herbs", "op" => "has", "value" => ""})

    for op <- ~w(has has_none count null),
        do: assert(has_element?(lv, "#field-filter-op option[value=#{op}]"))

    refute has_element?(lv, "#field-filter-op option[value=eq]")
    refute has_element?(lv, "#field-filter-op option[value=contains]")
    refute has_element?(lv, "#field-sort option[value='field:lfc_herbs']")

    lv
    |> element("#field-filter-form")
    |> render_change(%{"field" => "lfc_herbs", "op" => "count", "value" => ""})

    assert has_element?(lv, "#field-filter-value[type=number][min='0']")

    html =
      lv
      |> element("#field-filter-form")
      |> render_submit(%{"field" => "lfc_herbs", "op" => "has", "value" => "sage"})

    assert ids(html) == [both.id]

    {_lv, html} = open(ctx.conn, ctx.prefix, %{"cf" => "lfc_herbs:has_none:sage"})
    assert Enum.sort(ids(html)) == Enum.sort([mint.id, none.id])

    {_lv, html} = open(ctx.conn, ctx.prefix, %{"cf" => "lfc_herbs:count:2"})
    assert ids(html) == [both.id]
  end

  test "a multiple select's has offers its options", ctx do
    {lv, _html} = open(ctx.conn, ctx.prefix)
    lv |> element("#toggle-filters") |> render_click()

    lv
    |> element("#field-filter-form")
    |> render_change(%{"field" => "lfc_tags", "op" => "has", "value" => ""})

    assert has_element?(lv, "select#field-filter-value option[value=veg]", "Vegetarian")
  end
end
