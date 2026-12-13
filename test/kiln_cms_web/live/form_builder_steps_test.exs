defmodule KilnCMSWeb.FormBuilderStepsTest do
  @moduledoc """
  Page breaks in the form builder (#2266): "Add page break" adds one named
  `step_N`, the canvas draws it as a divider that reorders like a field, its
  settings are a step title and description only, and it is neither
  duplicated nor offered as a field type or a condition target.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp admin do
    email = "fbs-#{System.unique_integer([:positive])}@example.com"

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

  defp builder(conn) do
    admin = admin()

    form =
      CMS.create_form!(%{name: "Contact", slug: "fbs-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    for {name, position} <- [{"a", 0}, {"b", 1}] do
      CMS.create_form_field!(
        %{
          form_id: form.id,
          name: name,
          label: String.upcase(name),
          field_type: :string,
          position: position
        },
        actor: admin
      )
    end

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/forms/#{form.id}")

    {form, lv}
  end

  # Read past policies: the assertion is what was stored, not who may see it.
  defp fields(form), do: CMS.form_fields_for!(form.id, authorize?: false)

  test "adds a page break, edits its title and moves it between fields", %{conn: conn} do
    {form, lv} = builder(conn)

    lv |> element("#add-page-break") |> render_click()

    [_a, _b, pb] = fields(form)
    assert pb.field_type == :page_break
    assert pb.name == "step_1"
    assert pb.label == "New step"

    # The divider card, and settings with a title and description only.
    assert has_element?(lv, "#canvas-page-break-#{pb.id}")
    assert has_element?(lv, "#field-settings-#{pb.id} #fs-label")
    assert has_element?(lv, "#field-settings-#{pb.id} #fs-help")
    refute has_element?(lv, "#field-settings-#{pb.id} #fs-type")
    refute has_element?(lv, "#field-settings-#{pb.id} input[name='field[required]']")
    refute has_element?(lv, "button[phx-click=duplicate_field][phx-value-id='#{pb.id}']")
    assert has_element?(lv, "button[aria-label='Reorder page break New step']")

    lv
    |> form("#field-settings-#{pb.id}", %{
      "field" => %{"label" => "About you", "help_text" => "Who you are"}
    })
    |> render_submit()

    assert %{label: "About you", help_text: "Who you are"} =
             Enum.find(fields(form), &(&1.id == pb.id))

    assert render(lv) =~ "About you"

    # Dragged between `a` and `b`.
    [a, b, _] = fields(form)
    render_hook(lv, "reorder", %{"order" => [a.id, pb.id, b.id]})
    assert form |> fields() |> Enum.map(& &1.name) == ["a", "step_1", "b"]

    # A second break is `step_2`, and duplicating a break does nothing.
    lv |> element("#add-page-break") |> render_click()
    assert "step_2" in Enum.map(fields(form), & &1.name)
    render_click(lv, "duplicate_field", %{"id" => pb.id})
    assert length(fields(form)) == 4
  end

  test "a page break is never a field type or a condition target", %{conn: conn} do
    {form, lv} = builder(conn)
    lv |> element("#add-page-break") |> render_click()
    [a, _b, pb] = fields(form)
    render_hook(lv, "reorder", %{"order" => [a.id, pb.id, Enum.at(fields(form), 1).id]})

    # The last field's settings: no "Page break" type, no break to test.
    b = Enum.find(fields(form), &(&1.name == "b"))
    lv |> element("button[phx-click=select_field][phx-value-id='#{b.id}']") |> render_click()

    refute has_element?(lv, "#fs-type option[value=page_break]")
    render_click(lv, "add_condition", %{"id" => b.id})
    html = render(lv)
    refute html =~ ~s(value="step_1")
  end

  test "a key named like a page break is listed as orphaned, not under the break", %{conn: conn} do
    {form, lv} = builder(conn)
    lv |> element("#add-page-break") |> render_click()

    # An entry an earlier field named `step_1` left behind (since deleted):
    # seeded, as no submission today stores a page break's name.
    submission =
      Ash.Seed.seed!(KilnCMS.CMS.FormSubmission, %{
        form_id: form.id,
        data: %{"a" => "x", "step_1" => "old answer"}
      })

    lv |> element("button[phx-click=set_tab][phx-value-tab=entries]") |> render_click()

    assert lv |> element("#submission-#{submission.id}-orphaned") |> render() =~ "old answer"
  end
end
