defmodule KilnCMSWeb.FormUploadTest do
  @moduledoc """
  A form's file field over HTTP (#2263): how the public form draws it, what a
  multipart submission gets on each route, what the JSON route refuses, and
  the page a request over the parser's limit reads.
  """
  # async: false: the scanner, the store and the rate limiter are VM-global.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.FormUploadCase

  alias KilnCMS.CMS
  alias KilnCMS.Forms.Uploads

  @moduletag :capture_log
  @moduletag :tmp_dir

  setup :uploads_on

  defp entries(form), do: CMS.recent_form_submissions!(form.id, authorize?: false)
  defp post_form(conn, path, params), do: conn |> unique_ip() |> post(path, checked(params))

  describe "the public form" do
    test "is multipart and draws one file input with its limits", %{conn: conn} do
      form = form_with([file_field("cv", %{label: "Your CV", help_text: "A recent one"})])
      html = conn |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)

      assert html =~ ~s(enctype="multipart/form-data")
      assert html =~ ~s(type="file")
      assert html =~ ~s(name="cv")
      assert html =~ ~s(accept=".docx,.gif,.jpeg,.jpg,.pdf,.png,.pptx,.webp,.xlsx")
      assert html =~ ~s(data-kiln-max-bytes="5000000")
      assert html =~ ~s(data-kiln-max-total-bytes="8000000")
      assert html =~ "Up to 5 MB per file, and 8 MB for all the files of this form."

      assert html =~
               ~s(aria-describedby="kiln-form-#{form.slug}-cv-help kiln-form-#{form.slug}-cv-limits")

      # The size check's script, loaded once.
      assert length(String.split(html, "challenge_static.js")) == 2
      refute html =~ "data-kiln-file-reselect"
    end

    test "a form with no file field is not multipart and loads no script", %{conn: conn} do
      form = form_with([%{name: "note", field_type: :string}])
      html = conn |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)

      refute html =~ "enctype"
      refute html =~ "challenge_static.js"
      refute html =~ "data-kiln-max-bytes"
    end

    test "the embed and a stepped form draw it too", %{conn: conn} do
      form =
        form_with([
          %{name: "note", field_type: :string},
          %{name: "step_2", field_type: :page_break, label: "Your file"},
          file_field()
        ])

      for path <- ["/forms/#{form.slug}", "/forms/#{form.slug}/embed"] do
        html = build_conn() |> unique_ip() |> get(path) |> html_response(200)
        assert html =~ ~s(enctype="multipart/form-data")
        assert html =~ ~s(type="file")
        assert html =~ "data-kiln-steps"
        # The steps load the script already; the embed's check names it too.
        assert html =~ "challenge_static.js"
      end

      assert conn
    end
  end

  describe "a multipart submission" do
    test "stores the file and the entry, on the site's page and in the embed", ctx do
      form = form_with([file_field(), %{name: "note", field_type: :string}])

      for extra <- [%{}, %{"_kiln_embed" => "1"}] do
        params = Map.merge(%{"cv" => upload(ctx, docx(), "My CV.docx"), "note" => "hi"}, extra)
        conn = post_form(build_conn(), "/forms/#{form.slug}", params)
        assert html_response(conn, 200)
      end

      assert [%{data: %{"cv" => "My CV.docx", "note" => "hi"}}, _two] = entries(form)
      assert length(file_rows()) == 2
    end

    test "under a language prefix", ctx do
      form = form_with([file_field()])
      [locale | _] = KilnCMS.I18n.locales() -- [KilnCMS.I18n.default_locale()]

      conn =
        post_form(build_conn(), "/#{locale}/forms/#{form.slug}", %{"cv" => upload(ctx, docx())})

      assert html_response(conn, 200)
      assert [%{data: %{"cv" => "cv.docx"}}] = entries(form)
    end

    test "a refused file comes back as the same form, saying to choose it again", ctx do
      form =
        form_with([file_field("cv", %{label: "Your CV"}), %{name: "note", field_type: :string}])

      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "cv" => upload(ctx, "MZ not a document", "cv.pdf"),
          "note" => "kept"
        })

      html = html_response(conn, 422)
      assert html =~ "Your CV: This kind of file isn&#39;t accepted."
      assert html =~ ~s(enctype="multipart/form-data")
      assert html =~ "Choose your file again: it was not kept."
      # The summary links to the file input itself.
      assert html =~ ~s(href="#kiln-form-#{form.slug}-cv")

      assert html =~
               ~r/<input[^>]*id="kiln-form-#{form.slug}-cv"[^>]*type="file"|<input[^>]*type="file"[^>]*id="kiln-form-#{form.slug}-cv"/

      assert html =~ ~s(value="kept")
      # Never anything of the upload itself.
      refute html =~ "MZ not"
      assert entries(form) == []
      assert file_rows() == []
    end

    test "a file over the per-file limit is refused without a scan", ctx do
      form = form_with([file_field()])
      recording_scanner()
      big = docx(Uploads.max_bytes()) <> <<0>>

      conn = post_form(build_conn(), "/forms/#{form.slug}", %{"cv" => upload(ctx, big)})

      assert html_response(conn, 422) =~ "This file is too large: 5 MB at most."
      refute_received {:scanned, _path}
    end

    test "a file the scanner refuses, and a scanner that is down", ctx do
      form = form_with([file_field()])

      scanner({:infected, "Eicar-Signature"})
      conn = post_form(build_conn(), "/forms/#{form.slug}", %{"cv" => upload(ctx, docx())})
      html = html_response(conn, 422)
      assert html =~ "couldn&#39;t be accepted"
      refute html =~ "Eicar"

      scanner({:error, :unreachable})
      conn = post_form(build_conn(), "/forms/#{form.slug}", %{"cv" => upload(ctx, docx())})
      assert html_response(conn, 422) =~ "Try again in a few minutes."

      # Still open: a scanner that is down closes nothing.
      html = build_conn() |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)
      assert html =~ ~s(type="file")
      assert entries(form) == []
    end
  end

  describe "human verification" do
    import KilnCMS.ChallengeFixtures

    setup do
      enable!()
      :ok
    end

    test "a submission with a file is never held: no token, no scan, nothing stored", ctx do
      form = form_with([file_field()], %{challenge: :always})
      recording_scanner()

      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "cv" => upload(ctx, docx()),
          "_kiln_challenge" => ""
        })

      assert html_response(conn, 422)
      refute_received {:scanned, _path}
      assert entries(form) == []
      assert file_rows() == []

      # Without a file the same submission is held, as before.
      plain = form_with([%{name: "note", field_type: :string}], %{challenge: :always})

      conn =
        post_form(build_conn(), "/forms/#{plain.slug}", %{"note" => "hi", "_kiln_challenge" => ""})

      assert html_response(conn, 200)
      assert [%{challenge: :missing, status: :spam}] = entries(plain)
    end

    test "a refused token never reaches the scanner; a passing one stores the file", ctx do
      form = form_with([file_field()], %{challenge: :always})
      recording_scanner()

      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "cv" => upload(ctx, docx()),
          "_kiln_challenge" => "fail"
        })

      assert html_response(conn, 422)
      refute_received {:scanned, _path}

      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "cv" => upload(ctx, docx()),
          "_kiln_challenge" => "pass"
        })

      assert html_response(conn, 200)
      assert_received {:scanned, _path}
      assert [%{challenge: :passed}] = entries(form)
      assert [_file] = file_rows()
    end
  end

  describe "while the site can't take files" do
    setup do
      no_scanner()
      :ok
    end

    test "a form with a required file field is closed, at render and at submit", ctx do
      form = form_with([file_field()], %{closed_message: "See you in May"})

      for path <- ["/forms/#{form.slug}", "/forms/#{form.slug}/embed"] do
        html = build_conn() |> unique_ip() |> get(path) |> html_response(200)
        assert html =~ "data-kiln-form-closed"
        assert html =~ "can&#39;t take files right now"
        refute html =~ "See you in May"
        refute html =~ ~s(type="file")
      end

      conn = post_form(build_conn(), "/forms/#{form.slug}", %{"cv" => upload(ctx, docx())})
      assert html_response(conn, 200) =~ "can&#39;t take files right now"

      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "cv" => upload(ctx, docx()),
          "_kiln_embed" => "1"
        })

      assert html_response(conn, 200) =~ "can&#39;t take files right now"
      assert entries(form) == []

      schema = build_conn() |> unique_ip() |> get("/api/forms/#{form.slug}") |> json_response(200)
      assert schema["accepting"] == false
      assert schema["closed_message"] =~ "files"
    end

    test "an optional file field is not drawn, and the form works without it", ctx do
      form =
        form_with([file_field("cv", %{required: false}), %{name: "note", field_type: :string}])

      html = build_conn() |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)

      refute html =~ ~s(type="file")
      refute html =~ "enctype"
      assert html =~ ~s(name="note")

      conn = post_form(build_conn(), "/forms/#{form.slug}", %{"note" => "hi"})
      assert html_response(conn, 200)
      assert [%{data: %{"note" => "hi"}}] = entries(form)

      # A page drawn before still has the field: its file is refused, said in
      # the summary with nothing to link to.
      conn =
        post_form(build_conn(), "/forms/#{form.slug}", %{
          "note" => "hi",
          "cv" => upload(ctx, docx())
        })

      html = html_response(conn, 422)
      assert html =~ "Send the form without the file."
      refute html =~ ~s(href="#kiln-form-#{form.slug}-cv")
      refute html =~ ~s(type="file")
    end
  end

  describe "with uploads off, a field whose condition names the file field" do
    setup do
      no_scanner()
      :ok
    end

    test "keeps its condition, and the page reads the file as empty as the server does" do
      form =
        form_with([
          file_field("cv", %{required: false}),
          %{
            name: "cv_note",
            field_type: :string,
            required: true,
            condition: %{action: :show, rule: %{"field" => "cv", "op" => "not_empty"}}
          }
        ])

      html = build_conn() |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)

      refute html =~ ~s(type="file")
      # The file field stands in the page as an empty, hidden marker, so the
      # form script still knows the name and reads no value for it.
      assert html =~ ~s(<span hidden data-kiln-field="cv"></span>)
      assert html =~ "data-kiln-condition"
      # Never natively required: the script decides, and it hides the field.
      [input] = Regex.run(~r/<input[^>]*name="cv_note"[^>]*>/, html)
      refute input =~ ~r/\srequired/
      assert input =~ "data-kiln-required"

      conn = post_form(build_conn(), "/forms/#{form.slug}", %{})
      assert html_response(conn, 200)
      assert [%{data: data}] = entries(form)
      refute Map.has_key?(data, "cv_note")
    end
  end

  describe "a form that is not held to a human check" do
    # Three ways to have no check a visitor can complete: the form asks for
    # none, the operator turned it off for forms, no provider is set up.
    # The last two after the form is saved: a form can't be set to ask for a
    # check that isn't there.
    defp unchecked(:form_asks_for_none), do: %{challenge: :off}
    defp unchecked(_later), do: %{}

    defp take_check_away(:form_asks_for_none), do: :ok
    defp take_check_away(:off_for_forms), do: KilnCMS.ChallengeFixtures.enable!(forms: false)

    defp take_check_away(:no_provider) do
      Application.put_env(:kiln_cms, KilnCMS.Challenge, [])
      KilnCMS.Challenge.reset_cache()
    end

    for state <- [:form_asks_for_none, :off_for_forms, :no_provider] do
      test "#{state}: a required file field closes the form, and nothing is read", ctx do
        form = form_with([file_field()], unchecked(unquote(state)))
        take_check_away(unquote(state))
        recording_scanner()

        html = build_conn() |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)
        assert html =~ "data-kiln-form-closed"
        assert html =~ "can&#39;t take files right now"
        refute html =~ ~s(type="file")

        conn =
          post_form(build_conn(), "/forms/#{form.slug}", %{"cv" => upload(ctx, docx())})

        assert html_response(conn, 200) =~ "can&#39;t take files right now"
        refute_received {:scanned, _path}
        assert entries(form) == []
        assert file_rows() == []
      end

      test "#{state}: an optional file field is hidden; a file sent anyway is never read",
           ctx do
        form =
          form_with(
            [file_field("cv", %{required: false}), %{name: "note", field_type: :string}],
            unchecked(unquote(state))
          )

        take_check_away(unquote(state))
        recording_scanner()

        html = build_conn() |> unique_ip() |> get("/forms/#{form.slug}") |> html_response(200)
        refute html =~ ~s(type="file")
        refute html =~ "enctype"
        assert html =~ ~s(name="note")

        conn = post_form(build_conn(), "/forms/#{form.slug}", %{"note" => "hi"})
        assert html_response(conn, 200)
        assert [%{data: %{"note" => "hi"}}] = entries(form)

        conn =
          post_form(build_conn(), "/forms/#{form.slug}", %{
            "note" => "again",
            "cv" => upload(ctx, docx())
          })

        assert html_response(conn, 422) =~ "Send the form without the file."
        refute_received {:scanned, _path}
        assert [_only_the_first] = entries(form)
        assert file_rows() == []
      end
    end
  end

  describe "the headless API" do
    test "the schema lists a file field as one it can't take", %{conn: conn} do
      form = form_with([file_field(), %{name: "note", field_type: :string}])
      schema = conn |> unique_ip() |> get("/api/forms/#{form.slug}") |> json_response(200)

      assert [cv, note] = schema["fields"]
      assert %{"type" => "file", "supported" => false, "max_bytes" => 5_000_000} = cv
      assert cv["accept"] == Uploads.accept_attribute()
      assert %{"supported" => true, "accept" => nil, "max_bytes" => nil} = note
      assert schema["accepting"] == true
    end

    test "a form with a required file field can't be submitted there", ctx do
      form = form_with([file_field(), %{name: "note", field_type: :string}])
      recording_scanner()

      for params <- [%{"note" => "hi"}, %{"note" => "hi", "cv" => upload(ctx, docx())}] do
        conn = post_form(build_conn(), "/api/forms/#{form.slug}", params)

        assert %{"ok" => false, "code" => "file_upload_unsupported", "errors" => %{"form" => _}} =
                 json_response(conn, 422)
      end

      refute_received {:scanned, _path}
      assert entries(form) == []
    end

    test "an optional one: the form is taken, and a file sent for it is refused", ctx do
      form =
        form_with([file_field("cv", %{required: false}), %{name: "note", field_type: :string}])

      recording_scanner()

      conn = post_form(build_conn(), "/api/forms/#{form.slug}", %{"note" => "hi"})
      assert %{"ok" => true} = json_response(conn, 200)

      conn =
        post_form(build_conn(), "/api/forms/#{form.slug}", %{
          "note" => "hi",
          "cv" => upload(ctx, docx())
        })

      assert %{"errors" => %{"cv" => "can't be sent through the API"}} = json_response(conn, 422)

      # JSON that only looks like an upload is no file either.
      conn =
        post_form(build_conn(), "/api/forms/#{form.slug}", %{
          "note" => "hi",
          "cv" => %{"path" => "/etc/passwd", "filename" => "x.pdf"}
        })

      assert %{"errors" => %{"cv" => "can't be sent through the API"}} = json_response(conn, 422)
      refute_received {:scanned, _path}
      assert file_rows() == []
    end
  end

  describe "a request over the parser's limit" do
    defp multipart(bytes) do
      boundary = "kilnformboundary"

      body =
        "--#{boundary}\r\n" <>
          ~s(content-disposition: form-data; name="cv"; filename="cv.docx"\r\n) <>
          "content-type: application/octet-stream\r\n\r\n" <>
          bytes <>
          "\r\n--#{boundary}\r\n" <>
          ~s(content-disposition: form-data; name="_kiln_challenge"\r\n\r\n) <>
          "pass\r\n--#{boundary}--\r\n"

      {"multipart/form-data; boundary=#{boundary}", body}
    end

    test "a real multipart body within the limit is parsed and stored", %{conn: conn} do
      form = form_with([file_field()])
      {type, body} = multipart(docx())

      conn =
        conn
        |> unique_ip()
        |> put_req_header("content-type", type)
        |> post("/forms/#{form.slug}", body)

      assert html_response(conn, 200)
      assert [%{data: %{"cv" => "cv.docx"}}] = entries(form)
    end

    test "over it, a form reads why, in the path's language; nothing reaches the form" do
      form = form_with([file_field()])
      recording_scanner()
      {type, body} = multipart(:binary.copy(<<0>>, Uploads.max_total_bytes() + 1_000))
      [locale | _] = KilnCMS.I18n.locales() -- [KilnCMS.I18n.default_locale()]

      for path <- ["/forms/#{form.slug}", "/#{locale}/forms/#{form.slug}"] do
        {413, _headers, page} =
          assert_error_sent 413, fn ->
            build_conn()
            |> unique_ip()
            |> put_req_header("content-type", type)
            |> post(path, body)
          end

        assert page =~ ~s(data-role="form-too-large")
        if path == "/forms/#{form.slug}", do: assert(page =~ "8 MB at most")
      end

      refute_received {:scanned, _path}
      assert entries(form) == []
    end

    test "any other path keeps the plain answer" do
      {type, body} = multipart(:binary.copy(<<0>>, Uploads.max_total_bytes() + 1_000))

      {413, _headers, page} =
        assert_error_sent 413, fn ->
          build_conn()
          |> unique_ip()
          |> put_req_header("content-type", type)
          |> post("/newsletter/subscribe", body)
        end

      refute page =~ "form-too-large"
    end

    test "the headless route takes no files and keeps the plain answer" do
      form = form_with([file_field()])
      {type, body} = multipart(:binary.copy(<<0>>, Uploads.max_total_bytes() + 1_000))

      {413, _headers, page} =
        assert_error_sent 413, fn ->
          build_conn()
          |> unique_ip()
          |> put_req_header("content-type", type)
          |> post("/api/forms/#{form.slug}", body)
        end

      refute page =~ "form-too-large"
    end
  end
end
