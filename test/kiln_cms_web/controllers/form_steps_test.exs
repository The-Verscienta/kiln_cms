defmodule KilnCMSWeb.FormStepsTest do
  @moduledoc """
  Multi-step forms (#2266) through the router: the headless schema's `steps`,
  the public page's step markup (and what it shows with no script), the step a
  refused submission reopens, and the CSV export, which never has a column for
  a page break. The script itself runs in e2e/tests/form_steps.spec.js; its
  step arithmetic in assets/test/form_steps.test.mjs.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  import KilnCMS.FormFixtures, only: [admin: 0, form!: 1]

  # The fixture's required `email` (position 0), then a break "About you"
  # with a required `name`, then a break with `note`.
  defp stepped_form!(attrs \\ %{}) do
    actor = admin()
    form = form!(attrs)

    for field <-
          [
            %{
              name: "step_1",
              label: "About you",
              help_text: "Who you are",
              field_type: :page_break
            },
            %{name: "name", label: "Name", field_type: :string, required: true},
            %{name: "step_2", label: "Anything else", field_type: :page_break},
            %{name: "note", label: "Note", field_type: :text}
          ]
          |> Enum.with_index(1) do
      {attrs, position} = field

      CMS.create_form_field!(Map.merge(attrs, %{form_id: form.id, position: position}),
        actor: actor
      )
    end

    {form, actor}
  end

  # The fixture's admin, signed in (the export reads a session token).
  defp signed_in(user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp doc(html), do: LazyHTML.from_document(html)
  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  defp attr(doc, selector, name) do
    case doc |> LazyHTML.query(selector) |> LazyHTML.attribute(name) do
      [value | _] -> value
      [] -> nil
    end
  end

  describe "GET /api/forms/:slug" do
    test "lists the steps by field name, and never a page break among the fields", %{conn: conn} do
      {form, _} = stepped_form!()
      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)

      assert Enum.map(body["fields"], & &1["name"]) == ["email", "name", "note"]

      assert body["steps"] == [
               %{"title" => nil, "description" => nil, "fields" => ["email"]},
               %{"title" => "About you", "description" => "Who you are", "fields" => ["name"]},
               %{"title" => "Anything else", "description" => nil, "fields" => ["note"]}
             ]
    end

    test "a form with no page break is one step; a closed one has none", %{conn: conn} do
      form = form!(%{})
      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)
      assert body["steps"] == [%{"title" => nil, "description" => nil, "fields" => ["email"]}]

      closed = form!(%{active: false, closed_message: "Back soon"})
      body = conn |> get("/api/forms/#{closed.slug}") |> json_response(200)
      assert body["steps"] == []
    end

    test "a JSON client submits every step's answers once, at the end", %{conn: conn} do
      {form, _} = stepped_form!()

      body =
        conn
        |> unique_ip()
        |> put_req_header("content-type", "application/json")
        |> post(
          "/api/forms/#{form.slug}",
          Jason.encode!(%{email: "a@example.com", name: "Ada", step_1: "x"})
        )
        |> json_response(200)

      assert body["ok"] == true
      [submission] = CMS.recent_form_submissions!(form.id, %{}, authorize?: false)
      assert submission.data == %{"email" => "a@example.com", "name" => "Ada"}
    end
  end

  describe "the public page" do
    test "draws one fieldset per step, headed by its title, with no-JS fallbacks", %{conn: conn} do
      {form, _} = stepped_form!()
      page = conn |> get("/forms/#{form.slug}") |> html_response(200) |> doc()
      prefix = "kiln-form-#{form.slug}"

      assert attr(page, "form.kiln-form", "data-kiln-steps") != nil
      assert attr(page, "form.kiln-form", "data-kiln-step-open") == nil
      assert count(page, "fieldset[data-kiln-step]") == 3

      # Every step heads its fieldset (its legend) with a focusable heading.
      headings =
        page
        |> LazyHTML.query("fieldset[data-kiln-step] > legend > h2")
        |> Enum.map(&LazyHTML.text/1)

      assert Enum.map(headings, &String.trim/1) == ["Step 1", "About you", "Anything else"]
      assert attr(page, "##{prefix}-step-2-title", "tabindex") == "-1"
      assert LazyHTML.text(LazyHTML.query(page, "##{prefix}-step-2")) =~ "Who you are"

      # No step is hidden by the server: with no script they all show. The
      # Back/Next bar and the progress line are the script's to show.
      assert count(page, "fieldset[data-kiln-step][hidden]") == 0
      assert attr(page, "[data-kiln-step-nav]", "hidden") != nil
      assert attr(page, "##{prefix}-step-progress", "hidden") != nil
      assert attr(page, "##{prefix}-step-progress", "aria-live") == "polite"

      assert attr(page, "##{prefix}-step-progress", "data-kiln-step-progress") ==
               "Step %{current} of %{total}"

      # Labelled controls: the nav buttons have text, and the submit button
      # follows the last step.
      assert page |> LazyHTML.query("[data-kiln-step-back]") |> LazyHTML.text() =~ "Back"
      assert page |> LazyHTML.query("[data-kiln-step-next]") |> LazyHTML.text() =~ "Next"
      assert count(page, "[data-kiln-step-final] button[type=submit]") == 1
      assert count(page, "form.kiln-form button[type=submit]") == 1

      # Required controls keep `required`; the page break draws no control.
      assert attr(page, "##{prefix}-name", "required") != nil
      assert count(page, "[name=step_1]") == 0

      assert count(page, ~s(script[src*="challenge_static"])) == 1
    end

    test "a form whose only page break adds no step renders as it always did", %{conn: conn} do
      actor = admin()
      form = form!(%{})

      CMS.create_form_field!(
        %{
          form_id: form.id,
          name: "step_1",
          label: "Trailing",
          field_type: :page_break,
          position: 9
        },
        actor: actor
      )

      plain = form!(%{})
      stepped_html = conn |> get("/forms/#{form.slug}") |> html_response(200)
      plain_html = conn |> get("/forms/#{plain.slug}") |> html_response(200)

      page = doc(stepped_html)
      assert attr(page, "form.kiln-form", "data-kiln-steps") == nil
      assert count(page, "fieldset[data-kiln-step]") == 0
      refute stepped_html =~ "challenge_static"

      # The same markup as a form without the break, but for the slug.
      form_markup = fn html, slug ->
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query("form.kiln-form")
        |> LazyHTML.to_html()
        |> String.replace(slug, "SLUG")
        |> String.replace(~r/value="[^"]{20,}"/, "TOKEN")
      end

      assert form_markup.(stepped_html, form.slug) == form_markup.(plain_html, plain.slug)
    end
  end

  describe "a refused submission" do
    test "opens the first step holding an error", %{conn: conn} do
      {form, _} = stepped_form!()

      page =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"email" => "a@example.com", "name" => ""})
        |> html_response(422)
        |> doc()

      assert attr(page, "form.kiln-form", "data-kiln-step-open") == "1"
      # The summary links to the field inside that step.
      assert attr(page, "[role=alert] a", "href") == "#kiln-form-#{form.slug}-name"
    end

    test "with errors in two steps, the earlier one", %{conn: conn} do
      {form, _} = stepped_form!()

      page =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"email" => "nope", "name" => ""})
        |> html_response(422)
        |> doc()

      assert attr(page, "form.kiln-form", "data-kiln-step-open") == "0"
      assert count(page, "[role=alert] a") == 2
    end

    test "the per-email limit opens the step with the email field", %{conn: conn} do
      {form, _} = stepped_form!(%{max_entries_per_email: 1})
      params = %{"email" => "same@example.com", "name" => "Ada"}

      conn |> unique_ip() |> post("/forms/#{form.slug}", params) |> html_response(200)

      page =
        build_conn()
        |> unique_ip()
        |> post("/forms/#{form.slug}", params)
        |> html_response(422)
        |> doc()

      assert attr(page, "form.kiln-form", "data-kiln-step-open") == "0"
    end
  end

  describe "the CSV export" do
    test "has no column for a page break", %{conn: conn} do
      {form, actor} = stepped_form!()

      conn
      |> unique_ip()
      |> post("/forms/#{form.slug}", %{
        "email" => "a@example.com",
        "name" => "Ada",
        "step_1" => "x"
      })
      |> html_response(200)

      csv =
        conn
        |> log_in(signed_in(actor))
        |> get("/editor/forms/#{form.id}/entries/export.csv")
        |> response(200)

      [header | _] = String.split(csv, "\r\n")
      assert header =~ "email,name,note,status"
      refute csv =~ "step_"
    end
  end
end
