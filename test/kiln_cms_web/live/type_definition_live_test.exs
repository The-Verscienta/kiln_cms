defmodule KilnCMSWeb.TypeDefinitionLiveTest do
  @moduledoc """
  The admin content-types UI (`/editor/types`): admins define dynamic content
  types (decision D17); their fields are then managed on `/editor/fields`.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "td-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  # #1773 (WCAG 2.4.2): the heading said "Content types" but the browser tab
  # said only "KilnCMS" — the page never assigned :page_title.
  test "the page has a descriptive document title", %{conn: conn} do
    {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/types")
    assert page_title(lv) =~ "Content types"
  end

  test "an admin creates a dynamic content type through the UI", %{conn: conn} do
    admin = authed_user(:admin)
    {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/types")

    assert html =~ "Content types"

    name = "recipe#{System.unique_integer([:positive])}"

    lv
    |> form("#new-type-form", type_definition: %{name: name, label: "Recipe"})
    |> render_submit()
    |> follow_redirect(conn)

    definition = CMS.get_type_definition_by_name!(name, authorize?: false)
    assert definition.path_segment == name <> "s"

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/types")
    assert html =~ "Recipe"
    assert html =~ name
  end

  # #1817: a new type has no fields, so its authors have nothing to fill in
  # until it does — creating one goes straight to its fields, type ticked.
  test "creating a type goes on to the fields page with the type ticked", %{conn: conn} do
    admin = authed_user(:admin)
    conn = log_in(conn, admin)
    {:ok, lv, _html} = live(conn, ~p"/editor/types")
    name = "dish#{System.unique_integer([:positive])}"

    result =
      lv
      |> form("#new-type-form", type_definition: %{name: name, label: "Dish"})
      |> render_submit()

    definition = CMS.get_type_definition_by_name!(name, authorize?: false)
    to = ~p"/editor/fields?#{[type: "def:#{definition.id}"]}"
    assert {:error, {:live_redirect, %{to: ^to}}} = result

    {:ok, fields, html} = follow_redirect(result, conn)
    assert html =~ "Content type created. Now add its fields."

    assert has_element?(
             fields,
             ~s|#new-field-form input[type=checkbox][value="def:#{definition.id}"][checked]|
           )

    # The type list links each type to its own fields the same way.
    {:ok, types, _html} = live(conn, ~p"/editor/types")
    assert has_element?(types, ~s|#type-#{definition.id} a[href="#{to}"]|)
  end

  # #1816: the URL segment was filled from the machine name once, then the
  # filled value came back as if typed — a typo fixed in the machine name
  # stayed in the URL.
  describe "the URL segment" do
    test "follows the machine name until the admin edits it", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/types")

      name_change(lv, "recpie", "")
      assert segment_value(lv) == "recpies"

      # Correcting the machine name corrects the segment with it.
      name_change(lv, "recipe", "recpies")
      assert segment_value(lv) == "recipes"

      # Typing into the segment takes it over.
      lv
      |> form("#new-type-form")
      |> render_change(%{
        "_target" => ["type_definition", "path_segment"],
        "type_definition" => %{"name" => "recipe", "path_segment" => "dishes"}
      })

      name_change(lv, "recipes_v2", "dishes")
      assert segment_value(lv) == "dishes"

      # Clearing the segment hands it back to the machine name.
      lv
      |> form("#new-type-form")
      |> render_change(%{
        "_target" => ["type_definition", "path_segment"],
        "type_definition" => %{"name" => "recipes_v2", "path_segment" => ""}
      })

      name_change(lv, "meal", "")
      assert segment_value(lv) == "meals"
    end

    test "an edited segment is the one saved", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
      name = "seg#{System.unique_integer([:positive])}"

      lv
      |> form("#new-type-form")
      |> render_change(%{
        "_target" => ["type_definition", "path_segment"],
        "type_definition" => %{"name" => name, "path_segment" => "custom-seg"}
      })

      lv
      |> form("#new-type-form",
        type_definition: %{name: name, label: "Seg", path_segment: "custom-seg"}
      )
      |> render_submit()

      assert CMS.get_type_definition_by_name!(name, authorize?: false).path_segment ==
               "custom-seg"
    end
  end

  defp name_change(lv, name, segment) do
    lv
    |> form("#new-type-form")
    |> render_change(%{
      "_target" => ["type_definition", "name"],
      "type_definition" => %{"name" => name, "path_segment" => segment}
    })
  end

  defp segment_value(lv) do
    lv
    |> element(~s|#new-type-form input[name="type_definition[path_segment]"]|)
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.attribute("value")
    |> List.first()
  end

  test "collision with a built-in type is rejected with an error", %{conn: conn} do
    admin = authed_user(:admin)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")

    html =
      lv
      |> form("#new-type-form", type_definition: %{name: "page", label: "Page again"})
      |> render_submit()

    assert html =~ "already used"
  end

  test "archiving and restoring a type", %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "arch#{System.unique_integer([:positive])}", label: "Archivable"},
        actor: admin
      )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")

    lv |> element("#type-#{definition.id} button[phx-click=archive]") |> render_click()

    html = render(lv)
    assert html =~ "Archived types"

    lv |> element("#archived-type-#{definition.id} button[phx-click=restore]") |> render_click()

    refute render(lv) =~ "Archived types"
    assert CMS.get_type_definition!(definition.id, actor: admin)
  end

  test "non-admins are redirected away", %{conn: conn} do
    editor = authed_user(:editor)

    assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
             conn |> log_in(editor) |> live(~p"/editor/types")
  end

  test "a dynamic type is offered as a scope on the custom-fields page", %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "sc#{System.unique_integer([:positive])}", label: "Scoped"},
        actor: admin
      )

    {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    assert html =~ "def:#{definition.id}"

    lv
    |> form("#new-field-form",
      field_definition: %{
        scopes: ["def:#{definition.id}"],
        name: "servings",
        label: "Servings",
        field_type: "integer"
      }
    )
    |> render_submit()

    assert render(lv) =~ "Servings"

    assert definition.id
           |> CMS.field_definitions_for_definition!(authorize?: false)
           |> Enum.any?(&(&1.name == "servings"))
  end

  # #2256: a type's robots defaults are set where its other defaults are.
  test "the robots defaults are set when a type is created", %{conn: conn} do
    admin = authed_user(:admin)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
    name = "robots#{System.unique_integer([:positive])}"

    lv
    |> form("#new-type-form",
      type_definition: %{name: name, label: "Robots", noindex_default: "true"}
    )
    |> render_submit()

    definition = CMS.get_type_definition_by_name!(name, authorize?: false)
    assert definition.noindex_default == true
    assert definition.nofollow_default == false
  end

  # The edit form is on the page beside the new-type form; their input ids
  # must differ or LiveViewTest raises on the duplicate id.
  # #2764: Edit read the type with a bang getter, so editing a type another
  # admin had just archived crashed the page.
  test "Edit on a type archived behind the page says so and refreshes the list",
       %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "stale#{System.unique_integer([:positive])}", label: "Stale"},
        actor: admin
      )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")

    CMS.destroy_type_definition!(definition, actor: admin)

    html = lv |> element("#type-#{definition.id} button[phx-click=edit]") |> render_click()

    assert html =~ "That content type no longer exists."
    refute has_element?(lv, "#type-#{definition.id}")
    refute has_element?(lv, "#edit-type-#{definition.id}")
  end

  test "the robots defaults are edited on an existing type", %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "edrobots#{System.unique_integer([:positive])}", label: "Ed"},
        actor: admin
      )

    refute definition.noindex_default

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
    lv |> element("#type-#{definition.id} button[phx-click=edit]") |> render_click()

    lv
    |> form("#edit-type-#{definition.id}",
      type_definition: %{noindex_default: "true", nofollow_default: "true"}
    )
    |> render_submit()

    saved = CMS.get_type_definition!(definition.id, actor: admin)
    assert saved.noindex_default == true
    assert saved.nofollow_default == true
  end

  test "a title template is set on an existing type, and a bad one is refused", %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "tpl#{System.unique_integer([:positive])}", label: "Tpl"},
        actor: admin
      )

    CMS.create_field_definition!(
      %{type_definition_id: definition.id, name: "city", label: "City", field_type: :string},
      actor: admin
    )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
    lv |> element("#type-#{definition.id} button[phx-click=edit]") |> render_click()

    html =
      lv
      |> form("#edit-type-#{definition.id}", type_definition: %{title_template: "{{ title }}"})
      |> render_submit()

    assert html =~ "title"
    assert CMS.get_type_definition!(definition.id, actor: admin).title_template == nil

    lv
    |> form("#edit-type-#{definition.id}",
      type_definition: %{title_template: "Town: {{ field.city }}"}
    )
    |> render_submit()

    assert CMS.get_type_definition!(definition.id, actor: admin).title_template ==
             "Town: {{ field.city }}"
  end

  # #4027: a field rename rewrites the type's patterns, so a form opened before
  # it holds the old name.
  describe "a type changed while its form is open" do
    @stale "Someone else changed this content type while you were editing it"

    setup %{conn: conn} do
      admin = authed_user(:admin)

      type =
        CMS.create_type_definition!(
          %{
            name: "open#{System.unique_integer([:positive])}",
            label: "Open",
            slug_pattern: "[title]-[field:town]"
          },
          actor: admin
        )

      field =
        CMS.create_field_definition!(
          %{type_definition_id: type.id, name: "town", label: "Town", field_type: :string},
          actor: admin
        )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
      lv |> element("#type-#{type.id} button[phx-click=edit]") |> render_click()
      %{admin: admin, lv: lv, type: type, field: field, form: "#edit-type-#{type.id}"}
    end

    test "an edited pattern is refused, the form closes and the page says so", ctx do
      CMS.update_field_definition!(ctx.field, %{name: "city"}, actor: ctx.admin)

      html =
        ctx.lv
        |> form(ctx.form, type_definition: %{slug_pattern: "[field:town]-[title]"})
        |> render_submit()

      assert html =~ @stale
      refute has_element?(ctx.lv, ctx.form)
      assert slug_pattern(ctx) == "[title]-[field:city]"

      # Opened again, it shows what the rename stored.
      ctx.lv |> element("#type-#{ctx.type.id} button[phx-click=edit]") |> render_click()
      assert ctx.lv |> element(ctx.form) |> render() =~ "[title]-[field:city]"
    end

    test "an edit of the label alone still saves, and leaves the pattern", ctx do
      CMS.update_field_definition!(ctx.field, %{name: "city"}, actor: ctx.admin)

      html = ctx.lv |> form(ctx.form, type_definition: %{label: "Relabeled"}) |> render_submit()

      assert html =~ "Saved."
      assert CMS.get_type_definition!(ctx.type.id, actor: ctx.admin).label == "Relabeled"
      assert slug_pattern(ctx) == "[title]-[field:city]"
    end

    test "a second submit of a saved form is ignored", ctx do
      params = %{"type_definition" => %{"label" => "Once"}}
      assert render_submit(ctx.lv, "save_edit", params) =~ "Saved."
      render_submit(ctx.lv, "save_edit", %{"type_definition" => %{"label" => "Twice"}})
      render_change(ctx.lv, "validate_edit", params)

      refute has_element?(ctx.lv, ctx.form)
      assert CMS.get_type_definition!(ctx.type.id, actor: ctx.admin).label == "Once"
    end

    defp slug_pattern(ctx),
      do: CMS.get_type_definition!(ctx.type.id, actor: ctx.admin).slug_pattern
  end

  test "a refused restore shows the list as it is now", %{conn: conn} do
    admin = authed_user(:admin)

    definition =
      CMS.create_type_definition!(
        %{name: "back#{System.unique_integer([:positive])}", label: "Back"},
        actor: admin
      )

    CMS.destroy_type_definition!(definition, actor: admin)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/types")
    assert has_element?(lv, "#archived-type-#{definition.id}")

    # Another admin gets there first.
    archived =
      [actor: admin]
      |> CMS.list_archived_type_definitions!()
      |> Enum.find(&(&1.id == definition.id))

    CMS.restore_type_definition!(archived, actor: admin)

    html =
      lv |> element("#archived-type-#{definition.id} button[phx-click=restore]") |> render_click()

    assert html =~ "Couldn&#39;t restore that content type."
    refute has_element?(lv, "#archived-type-#{definition.id}")
    assert has_element?(lv, "#type-#{definition.id}")
  end
end
