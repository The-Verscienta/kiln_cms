defmodule KilnCMSWeb.ItemDropdownQueriesTest do
  @moduledoc """
  What an item's reference drawn as a dropdown costs the editor (#3944): each
  item has a picker of its own, and they share one read of the candidates.
  """
  # async: false: the counter attaches a global telemetry handler
  # (`KilnCMS.Test.QueryCounting`).
  use KilnCMSWeb.ConnCase, async: false
  @moduletag :capture_log

  import KilnCMS.Test.QueryCounting

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  setup %{conn: conn} do
    email = "idq-#{uniq()}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, admin} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    define = &CMS.create_field_definition!(Map.put(&1, :label, "L"), actor: admin)
    sections = define.(%{content_type: :page, name: "idq_sections", field_type: :flexible})
    card = define.(%{name: "card", field_type: :group, flex_of_id: sections.id})

    define.(%{
      group_of_id: card.id,
      name: "link",
      field_type: :reference,
      target_type: "post",
      widget: "dropdown"
    })

    for n <- 1..3,
        do: CMS.create_post!(%{title: "Post #{n}", slug: "idq-#{uniq()}"}, actor: admin)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin}
  end

  defp page!(admin, items) do
    CMS.create_page!(
      %{
        title: "Items",
        slug: "idq-#{uniq()}",
        custom_fields: %{
          "idq_sections" =>
            for(_ <- 1..items, do: %{"_id" => Ecto.UUID.generate(), "_type" => "card"})
        }
      },
      actor: admin
    )
  end

  defp post_reads(conn, page) do
    conn
    |> page_queries("/editor/content/page/#{page.id}")
    |> Enum.count(&(&1.source == "posts"))
  end

  test "the candidates are read once however many items there are", %{conn: conn, admin: admin} do
    one = page!(admin, 1)
    many = page!(admin, 12)
    warm_up(fn -> post_reads(conn, one) end)

    reads = post_reads(conn, one)
    assert reads >= 1
    assert post_reads(conn, many) == reads
  end
end
