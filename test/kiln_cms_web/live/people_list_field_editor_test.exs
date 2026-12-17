defmodule KilnCMSWeb.PeopleListFieldEditorTest do
  @moduledoc """
  A `:user` field holding several people in the content editor (#2681): one
  row per person with remove and reorder, an "Add a person" select, and
  someone no longer on the site shown as "Unavailable" and kept.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp seed(role, attrs) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "plfe-#{role}-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp sign_in(user) do
    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => user.email, "password" => @password},
        []
      )

    signed_in
  end

  setup %{conn: conn} do
    admin = sign_in(seed(:admin, %{name: "Admin Person"}))
    writer = seed(:editor, %{name: "Staff Writer"})
    leaver = seed(:editor, %{name: "Gone Person"})
    reviewer = seed(:viewer, %{name: "Re Viewer"})

    CMS.create_field_definition!(
      %{
        content_type: :page,
        name: "owners",
        label: "Owners",
        field_type: :user,
        multiple: true
      },
      actor: admin
    )

    page =
      CMS.create_page!(
        %{
          title: "Profile",
          slug: "plfe-#{System.unique_integer([:positive])}",
          custom_fields: %{"owners" => [admin.id, leaver.id]}
        },
        actor: admin
      )

    KilnCMS.Accounts.anonymize_user!(leaver, actor: admin)

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    {:ok, lv, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
    %{admin: admin, writer: writer, leaver: leaver, reviewer: reviewer, page: page, lv: lv}
  end

  defp owners(ctx), do: CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields["owners"]

  test "shows each person, in order, and one who left as Unavailable", ctx do
    assert has_element?(ctx.lv, "#custom-field-owners", "private")
    assert has_element?(ctx.lv, "#cf-item-owners-0", "Admin Person")
    assert has_element?(ctx.lv, "#cf-item-owners-1", "Unavailable")
    refute has_element?(ctx.lv, "#cf-item-owners-1", "Gone Person")

    # The select offers only who is not already listed.
    assert has_element?(ctx.lv, ~s(#custom-field-owners-add-2 option[value="#{ctx.writer.id}"]))
    refute has_element?(ctx.lv, ~s(#custom-field-owners-add-2 option[value="#{ctx.admin.id}"]))
  end

  test "adds a picked person, keeps the one who left, and saves the list", ctx do
    ctx.lv
    |> form("#page-editor", %{
      "form" => %{
        "custom_fields" => %{"owners" => ["", ctx.admin.id, ctx.leaver.id, ctx.writer.id]}
      }
    })
    |> render_change()

    assert has_element?(ctx.lv, "#cf-item-owners-2", "Staff Writer")
    # A fresh, blank select for the next pick.
    assert has_element?(ctx.lv, "#custom-field-owners-add-3")

    ctx.lv |> form("#page-editor") |> render_submit()

    assert owners(ctx) == [ctx.admin.id, ctx.leaver.id, ctx.writer.id]
  end

  test "removes and reorders people", ctx do
    ctx.lv
    |> element("#cf-item-owners-1 button[phx-click=list_item_remove]")
    |> render_click()

    refute has_element?(ctx.lv, "#cf-item-owners-1")

    ctx.lv
    |> form("#page-editor", %{
      "form" => %{"custom_fields" => %{"owners" => ["", ctx.admin.id, ctx.reviewer.id]}}
    })
    |> render_change()

    render_hook(ctx.lv, "list_item_reorder", %{"field" => "owners", "order" => ["1", "0"]})
    assert has_element?(ctx.lv, "#cf-item-owners-0", "Re Viewer")

    ctx.lv |> form("#page-editor") |> render_submit()

    assert owners(ctx) == [ctx.reviewer.id, ctx.admin.id]
  end
end
