defmodule KilnCMSWeb.FormSubmissionParamsTest do
  @moduledoc """
  What a public submission (`POST /forms/:slug`, `POST /api/forms/:slug`) is
  read from:

    * the request body alone (#3273): a field named `slug` gets the
      visitor's answer, not the form's slug from the path;
    * a `locale` the submission's `locale` attribute would refuse, such as
      one over its length limit, is recorded as nil and the submission is
      answered as usual (#3274), never a 500;
    * a value with U+0000 in it, which Postgres can't store in text or
      jsonb, is refused on its field like any other invalid value, and
      nothing is stored. Other control characters, such as a textarea's
      line breaks and tabs, are kept.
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

  describe "a value with U+0000 in it" do
    defp nul_form! do
      form!([
        %{name: "email", label: "Email", field_type: :email},
        %{name: "message", label: "Message", field_type: :text},
        %{name: "topics", label: "Topics", field_type: :checkboxes, options: ["News", "Events"]},
        %{name: "source", label: "Source", field_type: :hidden}
      ])
    end

    test "in a text field on-site is refused on the field, nothing stored", %{conn: conn} do
      form = nul_form!()

      html =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"email" => "a@b.co", "message" => "hi\u0000there"})
        |> html_response(422)

      assert html =~ "This value isn&#39;t valid."
      assert stored(form) == []
    end

    # A guard: this passed before the storable check too, since a checkbox
    # value must name an option. It pins that it stays refused.
    test "in a checkbox item on-site is refused on the field, nothing stored", %{conn: conn} do
      form = nul_form!()

      conn
      |> unique_ip()
      |> post("/forms/#{form.slug}", %{"email" => "a@b.co", "topics" => ["News", "News\u0000"]})
      |> html_response(422)

      assert stored(form) == []
    end

    test "in a text field over JSON is a 422 on that field, nothing stored", %{conn: conn} do
      form = nul_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", message: "hi\u0000there"})
        |> json_response(422)

      assert body["errors"] == %{"message" => "is not valid"}
      assert stored(form) == []
    end

    # A guard, like the on-site checkbox test above.
    test "in a checkbox item over JSON is a 422 on that field, nothing stored", %{conn: conn} do
      form = nul_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", topics: ["\u0000News"]})
        |> json_response(422)

      assert Map.keys(body["errors"]) == ["topics"]
      assert stored(form) == []
    end

    test "in a hidden field over JSON is a 422 on that field, nothing stored", %{conn: conn} do
      form = nul_form!()

      body =
        conn
        |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", source: "ad\u0000"})
        |> json_response(422)

      assert body["errors"] == %{"source" => "is not valid"}
      assert stored(form) == []
    end

    # A guard: unknown keys were already dropped before the storable check.
    test "in a key no field has is dropped with the other unknown keys", %{conn: conn} do
      form = nul_form!()

      conn
      |> post_json("/api/forms/#{form.slug}", %{"email" => "a@b.co", "x\u0000y" => "z\u0000"})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.data == %{"email" => "a@b.co"}
    end

    # A guard: the check must not reach past U+0000 and invalid UTF-8.
    test "line breaks and tabs in a text field are kept", %{conn: conn} do
      form = nul_form!()

      conn
      |> post_json("/api/forms/#{form.slug}", %{email: "a@b.co", message: "one\n\ttwo\r\nthree"})
      |> json_response(200)

      assert [submission] = stored(form)
      assert submission.data["message"] == "one\n\ttwo\r\nthree"
    end
  end
end
