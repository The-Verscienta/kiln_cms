defmodule KilnCMSWeb.FieldDefinitionSyncRefusedTest do
  @moduledoc """
  The fields admin when a rename or delete is refused because the values
  stored under the field could not be rewritten with it (#3372,
  `KilnCMS.CMS.Errors.FieldValuesNotSynced`): the page stays up, says so, and
  nothing changed.

  The failure is a record whose held map is a JSON string naming the key, a
  shape no write produces, standing in for any statement that fails.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_admin do
    email = "fsr-#{System.unique_integer([:positive])}@example.com"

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

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp corrupt_held!(post, key) do
    KilnCMS.Repo.query!(
      "UPDATE posts SET working_fields = jsonb_build_object('custom_fields', to_jsonb($2::text)), " <>
        "working_base = '{\"custom_fields\": \"x\"}'::jsonb, working_copy_at = now() WHERE id = $1",
      [Ecto.UUID.dump!(post.id), key]
    )
  end

  defp stored(post) do
    %{rows: [[value]]} =
      KilnCMS.Repo.query!("SELECT custom_fields FROM posts WHERE id = $1", [
        Ecto.UUID.dump!(post.id)
      ])

    value
  end

  setup %{conn: conn} do
    admin = authed_admin()
    name = "fsr_subtitle_#{System.unique_integer([:positive])}"

    field =
      CMS.create_field_definition!(
        %{content_type: :post, name: name, label: "Subtitle", field_type: :string},
        actor: admin
      )

    post =
      CMS.create_post!(
        %{
          title: "Refused",
          slug: "fsr-#{System.unique_integer([:positive])}",
          custom_fields: %{name => "Kept"}
        },
        actor: admin
      )

    corrupt_held!(post, name)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    %{lv: lv, field: field, post: post, name: name}
  end

  test "a rename the values can't follow is refused with a flash", ctx do
    ctx.lv |> element("#field-#{ctx.field.id} button[phx-click=edit]") |> render_click()

    html =
      render_submit(ctx.lv, "save_edit", %{
        "field_definition" => %{
          "field_type" => "string",
          "label" => "Subtitle",
          "name" => ctx.name <> "_moved"
        }
      })

    assert html =~ "the values stored under it couldn&#39;t be rewritten"
    assert CMS.get_field_definition!(ctx.field.id, authorize?: false).name == ctx.name
    assert stored(ctx.post)[ctx.name] == "Kept"
  end

  test "a rename what names the field can't follow is refused with its own flash", ctx do
    # A table of this test's own connection hides the real one, so moving the
    # saved views fails (`subject: :references`, #3902).
    KilnCMS.Repo.query!("CREATE TEMP TABLE saved_views (id uuid) ON COMMIT DROP")
    ctx.lv |> element("#field-#{ctx.field.id} button[phx-click=edit]") |> render_click()

    html =
      render_submit(ctx.lv, "save_edit", %{
        "field_definition" => %{
          "field_type" => "string",
          "label" => "Subtitle",
          "name" => ctx.name <> "_moved"
        }
      })

    assert html =~
             "the permissions, saved views, list columns, patterns and other fields that name it"

    refute html =~ "the values stored under it"
    assert CMS.get_field_definition!(ctx.field.id, authorize?: false).name == ctx.name
  end

  test "a delete the values can't follow is refused with a flash", ctx do
    html = render_click(ctx.lv, "delete", %{"id" => ctx.field.id})

    assert html =~ "the values stored under it couldn&#39;t be removed"
    assert CMS.get_field_definition!(ctx.field.id, authorize?: false)
    assert stored(ctx.post)[ctx.name] == "Kept"
  end
end
