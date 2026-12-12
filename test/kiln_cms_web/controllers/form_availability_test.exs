defmodule KilnCMSWeb.FormAvailabilityTest do
  @moduledoc """
  A closed form on every public surface (#2264): the schema's additive
  `accepting` / `closed_message` / `opens_at` / `closes_at`, the form page,
  the embed, and what an on-site, embedded or JSON submission answers when the
  form is outside its schedule, full, or inactive with a closed message.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  @past ~U[2020-01-01 00:00:00Z]
  @future ~U[2099-01-01 00:00:00Z]

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fav-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form!(attrs) do
    actor = admin()

    form =
      CMS.create_form!(
        Map.merge(
          %{name: "Contact", slug: "fav-#{System.unique_integer([:positive])}"},
          attrs
        ),
        actor: actor
      )

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email, required: true},
      actor: actor
    )

    form
  end

  defp post_json(form, body) do
    build_conn()
    |> unique_ip()
    |> put_req_header("content-type", "application/json")
    |> post("/api/forms/#{form.slug}", Jason.encode!(body))
  end

  defp post_form(form, body) do
    build_conn()
    |> unique_ip()
    |> post("/forms/#{form.slug}", body)
  end

  describe "GET /api/forms/:slug" do
    test "an open form reads accepting, with its schedule", %{conn: conn} do
      form = form!(%{opens_at: @past, closes_at: @future})

      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)

      assert body["accepting"] == true
      assert body["closed_message"] == nil
      assert body["opens_at"] == "2020-01-01T00:00:00Z"
      assert body["closes_at"] == "2099-01-01T00:00:00Z"
      assert [%{"name" => "email"}] = body["fields"]
    end

    test "a form with no schedule reads null for both ends", %{conn: conn} do
      body = conn |> get("/api/forms/#{form!(%{}).slug}") |> json_response(200)

      assert body["accepting"] == true
      assert body["opens_at"] == nil
      assert body["closes_at"] == nil
    end

    test "a form past its closing time is not accepting and says why", %{conn: conn} do
      form = form!(%{closes_at: @past, closed_message: "See you next year."})

      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)

      assert body["accepting"] == false
      assert body["closed_message"] == "See you next year."
    end

    test "an inactive form with a message answers with no fields; without one it is a 404",
         %{conn: conn} do
      closed = form!(%{active: false, closed_message: "Closed for now."})
      gone = form!(%{active: false})

      body = conn |> get("/api/forms/#{closed.slug}") |> json_response(200)
      assert body["accepting"] == false
      assert body["closed_message"] == "Closed for now."
      assert body["fields"] == []
      assert body["challenge"] == nil

      assert build_conn() |> get("/api/forms/#{gone.slug}") |> json_response(404)
    end
  end

  describe "POST /api/forms/:slug" do
    test "a form not open yet is a 422 with closed, reason and message" do
      form = form!(%{opens_at: @future})

      body = form |> post_json(%{email: "a@example.com"}) |> json_response(422)

      assert body == %{
               "ok" => false,
               "closed" => true,
               "reason" => "not_open_yet",
               "message" => "This form isn't open yet.",
               "errors" => %{"form" => "is no longer accepting submissions"}
             }
    end

    test "a full form is refused as full, with its own message" do
      form = form!(%{max_entries: 1, closed_message: "All places are taken."})

      assert form |> post_json(%{email: "a@example.com"}) |> json_response(200)

      body = form |> post_json(%{email: "b@example.com"}) |> json_response(422)
      assert body["closed"] == true
      assert body["reason"] == "full"
      assert body["message"] == "All places are taken."
    end

    test "an inactive form with a message is refused as inactive" do
      form = form!(%{active: false, closed_message: "Closed."})

      body = form |> post_json(%{email: "a@example.com"}) |> json_response(422)
      assert body["reason"] == "inactive"
      assert body["message"] == "Closed."
    end

    test "an address over its limit is a field error on the email field" do
      form = form!(%{max_entries_per_email: 1})

      assert form |> post_json(%{email: "a@example.com"}) |> json_response(200)

      body = form |> post_json(%{email: "A@example.com"}) |> json_response(422)

      assert body == %{
               "ok" => false,
               "errors" => %{"email" => "has already been used to send this form"}
             }
    end
  end

  describe "POST /forms/:slug" do
    test "on-site, a closed form answers a 200 page with its message" do
      form = form!(%{closes_at: @past, closed_message: "The survey has ended."})

      html = form |> post_form(%{"email" => "a@example.com"}) |> html_response(200)

      assert html =~ "This form is closed"
      assert html =~ "The survey has ended."
    end

    test "embedded, it answers the iframe's own page" do
      form = form!(%{opens_at: @future})

      html =
        form
        |> post_form(%{"email" => "a@example.com", "_kiln_embed" => "1"})
        |> html_response(200)

      assert html =~ ~s(class="kiln-embed-body)
      assert html =~ "This form isn&#39;t open yet."
    end

    test "an address over its limit gets the form back with a translated error" do
      form = form!(%{max_entries_per_email: 1})
      post_form(form, %{"email" => "a@example.com"})

      html = form |> post_form(%{"email" => "a@example.com"}) |> html_response(422)
      assert html =~ "This email address has already been used to send this form."
    end
  end

  describe "the form's own page and embed" do
    test "a scheduled-closed form shows its message in place of the fields", %{conn: conn} do
      form = form!(%{closes_at: @past, closed_message: "Entries closed on Friday."})

      html = conn |> get("/forms/#{form.slug}") |> html_response(200)
      assert html =~ "kiln-form-closed"
      assert html =~ "Entries closed on Friday."
      refute html =~ ~s(name="email")

      embed = build_conn() |> get("/forms/#{form.slug}/embed") |> html_response(200)
      assert embed =~ "Entries closed on Friday."
      refute embed =~ ~s(name="email")
    end

    test "an inactive form with a message has a page; one without is still a 404", %{conn: conn} do
      closed = form!(%{active: false, closed_message: "Back in spring."})
      gone = form!(%{active: false})

      html = conn |> get("/forms/#{closed.slug}") |> html_response(200)
      assert html =~ "Back in spring."
      refute html =~ ~s(name="email")

      assert build_conn() |> get("/forms/#{closed.slug}/embed") |> html_response(200) =~
               "Back in spring."

      assert build_conn() |> get("/forms/#{gone.slug}") |> html_response(404)
      assert build_conn() |> get("/forms/#{gone.slug}/embed") |> html_response(404)
    end

    test "an open form renders its fields as before", %{conn: conn} do
      form = form!(%{opens_at: @past, closed_message: "Not shown."})

      html = conn |> get("/forms/#{form.slug}") |> html_response(200)
      assert html =~ ~s(name="email")
      refute html =~ "Not shown."
    end
  end

  describe "a form block on a published page" do
    defp page_with!(form) do
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "A page",
        slug: "fav-page-#{System.unique_integer([:positive])}",
        state: :published,
        blocks:
          KilnCMS.TypedFixtures.typed_blocks([
            %{type: :form, content: form.slug, data: %{"form_slug" => form.slug}, order: 0}
          ])
      })
    end

    test "draws a closed form's message in place of its fields", %{conn: conn} do
      form = form!(%{opens_at: @future, closed_message: "Opens in the new year."})

      html = conn |> get("/#{page_with!(form).slug}") |> html_response(200)
      assert html =~ "kiln-form-closed"
      assert html =~ "Opens in the new year."
      refute html =~ ~s(name="email")
    end

    test "draws an inactive form's message, and nothing for one without", %{conn: conn} do
      closed = form!(%{active: false, closed_message: "Registration is closed."})
      gone = form!(%{active: false})

      assert conn |> get("/#{page_with!(closed).slug}") |> html_response(200) =~
               "Registration is closed."

      html = build_conn() |> get("/#{page_with!(gone).slug}") |> html_response(200)
      refute html =~ "kiln-form-closed"
      refute html =~ ~s(name="email")
    end
  end
end
