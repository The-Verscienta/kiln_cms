defmodule KilnCMSWeb.FormBuilderFileFieldTest do
  @moduledoc """
  The form builder and a file upload field (#2263): the palette entry, what
  its settings leave out and say, the notice when the site can't take files and
  the one when a form takes them without a human check, and the Entries tab's
  download link.

  `async: false`: whether a site can take files is read from the scanner's and
  the storage adapter's application env and from the PDF tool's cached answer,
  all node-wide, as is `KilnCMS.ChallengeFixtures.enable!/1`.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.ChallengeFixtures, only: [enable!: 0]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormFile
  alias KilnCMSWeb.FormEntryFiles

  @password "password123456"

  defmodule PublicOnly do
    @moduledoc false
    # The Local adapter as a store with no private area.
    def private_available?, do: false
  end

  setup do
    keys = [KilnCMS.AntiVirus, KilnCMS.Storage]
    previous = for key <- keys, do: {key, Application.fetch_env(:kiln_cms, key)}

    on_exit(fn ->
      KilnCMS.DocumentProcessor.reset_available_cache()

      for {key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(:kiln_cms, key, value)
          :error -> Application.delete_env(:kiln_cms, key)
        end
      end
    end)

    uploads(:on)
  end

  # Puts the site in one state: able to take files, or not for one reason.
  defp uploads(state) do
    if state == :no_scanner,
      do: Application.delete_env(:kiln_cms, KilnCMS.AntiVirus),
      else:
        Application.put_env(:kiln_cms, KilnCMS.AntiVirus,
          adapter: KilnCMS.AntiVirusStub,
          host: "stub",
          scan: :clean
        )

    :persistent_term.put({KilnCMS.DocumentProcessor, :available?}, state != :no_pdf_tool)

    Application.put_env(:kiln_cms, KilnCMS.Storage,
      adapter: if(state == :no_private_storage, do: PublicOnly, else: KilnCMS.Storage.Local)
    )

    :ok
  end

  defp user(role) do
    email = "fbf-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp form!(admin, fields, attrs \\ %{}) do
    form =
      CMS.create_form!(
        Map.merge(%{name: "Jobs", slug: "fbf-#{System.unique_integer([:positive])}"}, attrs),
        actor: admin
      )

    created =
      for field <- fields,
          do: CMS.create_form_field!(Map.put(field, :form_id, form.id), actor: admin)

    {form, created}
  end

  defp open(conn, admin, form, tab \\ nil) do
    path = if tab, do: ~p"/editor/forms/#{form.id}?tab=#{tab}", else: ~p"/editor/forms/#{form.id}"

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(path)

    lv
  end

  defp select(lv, field),
    do:
      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
      |> render_click()

  @cv %{name: "cv", label: "Your CV", field_type: :file}
  @letter %{name: "letter", label: "Letter", field_type: :string}

  defp entry!(form, data),
    do: CMS.create_form_submission!(%{form_id: form.id, data: data}, authorize?: false)

  # The row of a stored file, as `KilnCMS.Forms.Files.attach/2` leaves it.
  defp file!(form, entry, field_name, filename) do
    now = DateTime.utc_now()

    Ash.Seed.seed!(FormFile, %{
      org_id: form.org_id,
      form_id: form.id,
      form_submission_id: entry.id,
      field_name: field_name,
      filename: filename,
      content_type: "application/pdf",
      byte_size: 10,
      sha256: "abc",
      storage_key: "form-#{Ecto.UUID.generate()}.pdf",
      scanned_at: now,
      stored_at: now,
      attached_at: now
    })
  end

  defp download_path(form, entry, file),
    do: "/editor/forms/#{form.id}/entries/#{entry.id}/files/#{file.id}"

  describe "the palette" do
    test "adds a file upload with nothing but its name, label and type", %{conn: conn} do
      admin = user(:admin)
      {form, []} = form!(admin, [])
      lv = open(conn, admin, form)

      lv |> element(~s(button[phx-click="add_field"][phx-value-type="file"])) |> render_click()

      assert [field] = CMS.form_fields_for!(form.id, actor: admin)
      assert field.field_type == :file
      assert field.label == "File upload"
      assert field.options == []

      for attribute <- [:placeholder, :default_value, :min_value, :max_value, :step],
          do: assert(is_nil(Map.fetch!(field, attribute)))

      # Selected, with its own settings.
      assert has_element?(lv, "#field-settings-#{field.id}")
      assert has_element?(lv, "#fs-file-notes")
    end
  end

  describe "a file upload's settings" do
    setup %{conn: conn} do
      admin = user(:admin)
      {form, [cv, letter]} = form!(admin, [@cv, @letter])
      %{admin: admin, form: form, cv: cv, letter: letter, lv: open(conn, admin, form)}
    end

    test "leave out what it can't carry", %{lv: lv, cv: cv, letter: letter} do
      select(lv, letter)
      assert has_element?(lv, "#fs-placeholder")
      assert has_element?(lv, "#fs-default")
      refute has_element?(lv, "#fs-file-notes")

      select(lv, cv)

      for input <- ~w(#fs-placeholder #fs-default #fs-options #fs-min_value #fs-max_value),
          do: refute(has_element?(lv, input))

      for kept <- ~w(#fs-label #fs-name #fs-help), do: assert(has_element?(lv, kept))
      assert has_element?(lv, ~s(input[type="checkbox"][name="field[required]"]))
    end

    test "a new condition on it asks whether a file was sent", ctx do
      %{lv: lv, form: form, letter: letter} = ctx
      select(lv, letter)

      lv |> element(~s(button[phx-click="add_condition"])) |> render_click()

      # "Is" can't be asked of a file, so the row starts on the one test that can.
      stored = Enum.find(CMS.form_fields_for!(form.id, authorize?: false), &(&1.id == letter.id))
      assert %{rule: rule} = KilnCMS.Forms.Logic.stored(stored)
      assert inspect(rule) =~ "not_empty"
      assert inspect(rule) =~ "cv"
    end

    test "say what a file may be and what happens to it", %{lv: lv, cv: cv} do
      html = select(lv, cv)

      assert lv |> element("#fs-file-limits") |> render() =~
               "Up to 5 MB per file and 8 MB for all the files of one submission."

      assert html =~ "A signed PDF loses its signature: its metadata is removed."
      assert html =~ "Word, Excel and PowerPoint files keep their author and company names."
      assert html =~ "can&#39;t be submitted through the API"
      assert html =~ "only once every server runs the new release"
    end

    test "offer no other type, and no other field offers this one", ctx do
      %{lv: lv, cv: cv, letter: letter} = ctx

      select(lv, cv)
      assert has_element?(lv, ~s(#fs-type option[value="file"][selected]))
      refute has_element?(lv, ~s|#fs-type option:not([value="file"])|)

      select(lv, letter)
      assert has_element?(lv, ~s(#fs-type option[value="string"][selected]))
      refute has_element?(lv, ~s(#fs-type option[value="file"]))
    end

    test "a retype sent anyway is refused, either way", ctx do
      %{lv: lv, admin: admin, form: form, cv: cv, letter: letter} = ctx

      for {field, type} <- [{letter, "file"}, {cv, "string"}] do
        select(lv, field)

        html =
          render_hook(lv, "update_field", %{
            "field" => %{"id" => field.id, "field_type" => type},
            "_target" => ["field", "field_type"]
          })

        assert html =~ "can&#39;t be changed into each other"
      end

      assert [:file, :string] =
               form.id |> CMS.form_fields_for!(actor: admin) |> Enum.map(& &1.field_type)
    end
  end

  describe "when the site can't take files" do
    setup do
      admin = user(:admin)
      {form, [cv, letter]} = form!(admin, [@cv, @letter])
      %{admin: admin, form: form, cv: cv, letter: letter}
    end

    for {state, reason} <- [
          no_scanner: "no malware scanner is set up",
          no_pdf_tool: "the server can&#39;t clean PDFs (qpdf is missing or too old)",
          no_private_storage: "the site&#39;s storage has no private area"
        ] do
      test "for #{state}, the field says why and what that does", ctx do
        %{conn: conn, admin: admin, form: form, cv: cv, letter: letter} = ctx
        uploads(unquote(state))
        lv = open(conn, admin, form)

        card = lv |> element("#canvas-field-uploads-off-#{cv.id}") |> render()
        assert card =~ "File uploads are off: " <> unquote(reason)
        assert card =~ "a form with a required file field is closed"
        assert card =~ "an optional file field is not shown"
        refute has_element?(lv, "#canvas-field-uploads-off-#{letter.id}")

        select(lv, cv)
        panel = lv |> element("#fs-file-uploads-off") |> render()
        assert panel =~ "File uploads are off: " <> unquote(reason)
        assert panel =~ "a form with a required file field is closed"
      end
    end

    test "and says nothing while it can", %{conn: conn, admin: admin} do
      enable!()
      {form, [cv, _letter]} = form!(admin, [@cv, @letter], %{challenge: :always})
      lv = open(conn, admin, form)
      select(lv, cv)

      assert has_element?(lv, "#fs-file-notes")
      refute has_element?(lv, "#fs-file-uploads-off")
      refute has_element?(lv, "#canvas-field-uploads-off-#{cv.id}")
    end

    test "a form with no file field is told nothing", %{conn: conn, admin: admin} do
      uploads(:no_scanner)
      {form, [letter]} = form!(admin, [@letter])
      lv = open(conn, admin, form)
      select(lv, letter)

      refute render(lv) =~ "File uploads are off"
    end
  end

  describe "a form with a file field and no human check a visitor can complete" do
    @no_check "File uploads are off: file uploads need a human check on this form."

    test "is told files are off, until it asks for a check", %{conn: conn} do
      enable!()
      admin = user(:admin)
      {form, [cv]} = form!(admin, [@cv])
      lv = open(conn, admin, form)

      card = lv |> element("#canvas-field-uploads-off-#{cv.id}") |> render()
      assert card =~ @no_check
      assert card =~ "a form with a required file field is closed"

      select(lv, cv)
      assert lv |> element("#fs-file-uploads-off") |> render() =~ @no_check
      refute has_element?(lv, "#canvas-files-unchecked")

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()

      lv
      |> form("section form[phx-submit=save_form]", %{
        form: %{name: form.name, slug: form.slug, active: "true", challenge: "always"}
      })
      |> render_submit()

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="fields"])) |> render_click()
      refute has_element?(lv, "#canvas-field-uploads-off-#{cv.id}")
    end

    test "is told so when it asks for a check the operator turned off for forms", ctx do
      enable!()
      admin = user(:admin)
      {form, [cv]} = form!(admin, [@cv], %{challenge: :always})
      KilnCMS.ChallengeFixtures.enable!(forms: false)

      lv = open(ctx.conn, admin, form)
      assert lv |> element("#canvas-field-uploads-off-#{cv.id}") |> render() =~ @no_check
    end

    test "the site's own reason comes first", %{conn: conn} do
      uploads(:no_scanner)
      admin = user(:admin)
      {form, [cv]} = form!(admin, [@cv])
      lv = open(conn, admin, form)

      card = lv |> element("#canvas-field-uploads-off-#{cv.id}") |> render()
      assert card =~ "no malware scanner is set up"
      refute card =~ "human check"
    end

    test "a form without a file field is told nothing", %{conn: conn} do
      admin = user(:admin)
      {form, [_letter]} = form!(admin, [@letter])

      refute render(open(conn, admin, form)) =~ "File uploads are off"
    end

    test "the notice comes with the first file field", %{conn: conn} do
      admin = user(:admin)
      {form, [_letter]} = form!(admin, [@letter])
      lv = open(conn, admin, form)

      lv |> element(~s(button[phx-click="add_field"][phx-value-type="file"])) |> render_click()
      assert render(lv) =~ "File uploads are off: file uploads need a human check on this form."
    end
  end

  describe "the Entries tab" do
    setup do
      admin = user(:admin)
      {form, [cv, letter]} = form!(admin, [@cv, @letter])
      entry = entry!(form, %{"cv" => "Jane Doe.pdf", "letter" => "Hello"})
      file = file!(form, entry, "cv", "Jane Doe.pdf")
      %{admin: admin, form: form, cv: cv, letter: letter, entry: entry, form_file: file}
    end

    test "gives a site admin the file's name as a link that saves it", ctx do
      %{conn: conn, admin: admin, form: form, entry: entry, form_file: file} = ctx
      lv = open(conn, admin, form, "entries")

      link = ~s(a[href="#{download_path(form, entry, file)}"][download])
      assert lv |> element(link) |> render() =~ "Jane Doe.pdf"
      refute has_element?(lv, link <> "[target]")
      # Only the file is a link: the text answer beside it is plain.
      assert lv |> render() |> Floki.parse_fragment!() |> Floki.find("dd a") |> length() == 1
    end

    test "links only the entry the file belongs to", ctx do
      %{conn: conn, admin: admin, form: form, entry: entry, form_file: file} = ctx
      # The same name typed into a later text answer names no file.
      other = entry!(form, %{"cv" => "Jane Doe.pdf"})
      lv = open(conn, admin, form, "entries")

      assert has_element?(lv, ~s(a[href="#{download_path(form, entry, file)}"]))
      refute has_element?(lv, ~s(a[href^="/editor/forms/#{form.id}/entries/#{other.id}/"]))
    end

    test "still offers the file of a field that was deleted", ctx do
      %{conn: conn, admin: admin, form: form, cv: cv, entry: entry, form_file: file} = ctx
      CMS.destroy_form_field!(cv, actor: admin)
      lv = open(conn, admin, form, "entries")

      orphaned = lv |> element("#submission-#{entry.id}-orphaned") |> render()
      assert orphaned =~ "From a renamed or removed field"
      assert orphaned =~ ~s(href="#{download_path(form, entry, file)}")
      assert orphaned =~ "Jane Doe.pdf"
    end

    test "offers a file whose key the entry no longer has", ctx do
      %{conn: conn, admin: admin, form: form, entry: entry} = ctx
      stray = file!(form, entry, "resume", "Old name.pdf")
      lv = open(conn, admin, form, "entries")

      files = lv |> element("#submission-#{entry.id}-files") |> render()
      assert files =~ ~s(href="#{download_path(form, entry, stray)}")
      assert files =~ "Old name.pdf"
    end

    test "shows a plain name for a value that has no file row", ctx do
      %{conn: conn, admin: admin, form: form, entry: entry} = ctx
      lv = open(conn, admin, form)
      # The rows are read with the tab; without them the page has no link.
      Ash.Seed.update!(ctx.form_file, %{form_submission_id: nil})

      html =
        lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

      assert html =~ "Jane Doe.pdf"
      refute html =~ "/entries/#{entry.id}/files/"
    end
  end

  describe "FormEntryFiles.for_entries/4" do
    setup do
      admin = user(:admin)
      {form, _fields} = form!(admin, [@cv])
      entry = entry!(form, %{"cv" => "Jane Doe.pdf"})
      file = file!(form, entry, "cv", "Jane Doe.pdf")
      %{admin: admin, form: form, entry: entry, form_file: file}
    end

    test "answers a site admin, by entry and by field name", ctx do
      %{admin: admin, form: form, entry: entry, form_file: file} = ctx

      assert %{} = files = FormEntryFiles.for_entries(form.id, [entry.id], admin, form.org_id)
      assert Map.keys(files) == [entry.id]
      assert files[entry.id]["cv"].id == file.id
      assert FormEntryFiles.for_entries(form.id, [], admin, form.org_id) == %{}
    end

    test "answers an editor, a viewer and nobody with no file", ctx do
      %{form: form, entry: entry} = ctx

      for actor <- [user(:editor), user(:viewer), nil],
          do: assert(FormEntryFiles.for_entries(form.id, [entry.id], actor, form.org_id) == %{})

      # Not the tier check alone: the read itself refuses an editor.
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.list_form_files(
                 actor: user(:editor),
                 tenant: form.org_id,
                 authorize_with: :error
               )
    end

    test "answers no file of another form or of another site", ctx do
      %{admin: admin, form: form, entry: entry} = ctx
      {other, _fields} = form!(admin, [@cv])
      assert FormEntryFiles.for_entries(other.id, [entry.id], admin, form.org_id) == %{}

      elsewhere = KilnCMS.OrgFixtures.org("fbf-elsewhere")
      assert FormEntryFiles.for_entries(form.id, [entry.id], admin, elsewhere.id) == %{}
    end
  end
end
