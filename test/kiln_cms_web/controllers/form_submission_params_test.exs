defmodule KilnCMSWeb.FormSubmissionParamsTest do
  @moduledoc """
  What a public submission (`POST /forms/:slug`, `POST /api/forms/:slug`) is
  read from:

    * the request body alone (#3273): a field named `slug` gets the
      visitor's answer, not the form's slug from the path;
    * a `locale` the submission's `locale` attribute would refuse, such as
      one over its length limit, is recorded as nil and the submission is
      answered as usual (#3274), never a 500.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fsp-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form!(fields) do
    actor = admin()

    form =
      CMS.create_form!(
        %{
          name: "Contact",
          slug: "fsp-#{System.unique_integer([:positive])}",
          success_message: "Merci!"
        },
        actor: actor
      )

    for {field, position} <- Enum.with_index(fields) do
      CMS.create_form_field!(Map.merge(%{form_id: form.id, position: position}, field),
        actor: actor
      )
    end

    form
  end

  defp slug_form! do
    form!([
      %{name: "email", label: "Email", field_type: :email, required: true},
      %{name: "slug", label: "Your handle", field_type: :string, required: true}
    ])
  end

  defp email_form!, do: form!([%{name: "email", label: "Email", field_type: :email}])

  defp post_json(conn, path, body) do
    conn
    |> unique_ip()
    |> put_req_header("content-type", "application/json")
    |> post(path, Jason.encode!(body))
  end

  defp stored(form), do: CMS.recent_form_submissions!(form.id, authorize?: false)

  describe "a field named slug (#3273)" do
    test "an on-site submission stores the visitor's answer", %{conn: conn} do
      form = slug_form!()

      conn
      |> unique_ip()
      |> post("/forms/#{form.slug}", %{"email" => "a@b.co", "slug" => "ember-fan"})
      |> html_response(200)

      assert [submission] = stored(form)
      assert submission.data == %{"email" => "a@b.co", "slug" => "ember-fan"}
    end

    test "a JSON submission stores the visitor's answer", %{conn: conn} do
      form = slug_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", slug: "ember-fan"})
        |> json_response(200)

      assert body["ok"] == true
      assert [submission] = stored(form)
      assert submission.data == %{"email" => "a@b.co", "slug" => "ember-fan"}
    end

    test "left empty, the required field is refused rather than filled with the form's slug",
         %{conn: conn} do
      form = slug_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co"})
        |> json_response(422)

      assert Map.keys(body["errors"]) == ["slug"]
      assert stored(form) == []
    end

    test "the on-site re-render fills the field with the visitor's answer", %{conn: conn} do
      form = slug_form!()

      html =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"email" => "nope", "slug" => "ember-fan"})
        |> html_response(422)

      [value] =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(~s(input[name="slug"]))
        |> LazyHTML.attribute("value")

      assert value == "ember-fan"
    end

    test "a query-string value is not read as an answer", %{conn: conn} do
      form =
        form!([
          %{name: "email", label: "Email", field_type: :email},
          %{name: "message", label: "Message", field_type: :text}
        ])

      conn
      |> unique_ip()
      |> post("/forms/#{form.slug}?message=from-the-url", %{"email" => "a@b.co"})
      |> html_response(200)

      assert [submission] = stored(form)
      assert submission.data == %{"email" => "a@b.co"}
    end
  end

  describe "the locale param (#3274)" do
    test "an over-long one on-site still thanks the visitor, stored as nil", %{conn: conn} do
      form = email_form!()

      html =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{
          "email" => "a@b.co",
          "locale" => String.duplicate("x", 300)
        })
        |> html_response(200)

      assert html =~ "Merci!"
      assert [submission] = stored(form)
      assert submission.locale == nil
      assert submission.data == %{"email" => "a@b.co"}
    end

    test "an over-long one over JSON still answers ok, stored as nil", %{conn: conn} do
      form = email_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{
          email: "a@b.co",
          locale: String.duplicate("x", 300)
        })
        |> json_response(200)

      assert body["ok"] == true
      assert [submission] = stored(form)
      assert submission.locale == nil
    end

    test "one at the length limit is kept", %{conn: conn} do
      form = email_form!()
      locale = String.duplicate("x", KilnCMS.Limits.identifier())

      conn
      |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", locale: locale})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.locale == locale
    end

    test "one this site doesn't serve is kept, as before", %{conn: conn} do
      form = email_form!()

      conn
      |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", locale: "de-AT"})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.locale == "de-AT"
    end

    test "one that isn't a string is stored as nil", %{conn: conn} do
      form = email_form!()

      conn
      |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", locale: ["fr"]})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.locale == nil
    end

    test "one with a control character in it is stored as nil", %{conn: conn} do
      form = email_form!()

      conn
      |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", locale: "fr\nen"})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.locale == nil
    end
  end
end
