defmodule KilnCMSWeb.FormFileDownloadControllerTest do
  @moduledoc """
  Downloading a form entry's file (part of #2263): site admins only, a plain 404
  for everything else, saved and never shown, and recorded by ids alone.
  """
  # async: false: the Local adapter's directories are VM-global.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormFile

  @moduletag :capture_log
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.fetch_env(:kiln_cms, KilnCMS.Storage.Local)
    Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: tmp, private_root: tmp)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, KilnCMS.Storage.Local, value)
        :error -> Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
      end
    end)

    form = form!()
    entry = entry!(form)
    file = file!(form, entry, tmp)
    %{form: form, entry: entry, form_file: file, path: file_path(form.id, entry.id, file.id)}
  end

  defp form! do
    CMS.create_form!(%{name: "Jobs", slug: "ffd-#{System.unique_integer([:positive])}"},
      authorize?: false
    )
  end

  defp entry!(form),
    do: CMS.create_form_submission!(%{form_id: form.id, data: %{}}, authorize?: false)

  defp file!(form, entry, dir) do
    key = "form-#{Ecto.UUID.generate()}.pdf"
    File.write!(Path.join(dir, key), "%PDF-bytes")

    Ash.Seed.seed!(FormFile, %{
      org_id: form.org_id,
      form_id: form.id,
      form_submission_id: entry.id,
      field_name: "cv",
      filename: "Jane Doe \"cv\".pdf",
      content_type: "application/pdf",
      byte_size: 10,
      sha256: "abc",
      storage_key: key,
      scanned_at: DateTime.utc_now(),
      stored_at: DateTime.utc_now(),
      attached_at: DateTime.utc_now()
    })
  end

  defp file_path(form_id, entry_id, file_id),
    do: "/editor/forms/#{form_id}/entries/#{entry_id}/files/#{file_id}"

  defp sign_in(conn, role) do
    email = "ffd-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => "password123456"},
        []
      )

    {conn |> init_test_session(%{}) |> AshAuthentication.Plug.Helpers.store_in_session(user),
     user}
  end

  defp events(form) do
    KilnCMS.Security.list_events!(%{type: :form_file_downloaded},
      authorize?: false,
      tenant: form.org_id
    )
    |> Enum.filter(&(&1.metadata["form_id"] == form.id))
  end

  test "an admin saves the file, and nothing caches or runs it", %{conn: conn, path: path} do
    {conn, _admin} = sign_in(conn, :admin)
    conn = get(conn, path)

    assert response(conn, 200) == "%PDF-bytes"
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ "attachment"
    assert disposition =~ "Jane%20Doe"
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "content-security-policy") == ["sandbox; default-src 'none'"]
    assert [type] = get_resp_header(conn, "content-type")
    assert type =~ "application/pdf"
  end

  test "the download is recorded by ids, never by the file's name", ctx do
    {conn, admin} = sign_in(ctx.conn, :admin)
    assert conn |> get(ctx.path) |> response(200)

    assert [event] = events(ctx.form)
    assert event.actor_id == admin.id
    assert {event.target_type, event.target_id} == {"form_file", ctx.form_file.id}

    assert event.metadata == %{
             "form_id" => ctx.form.id,
             "entry_id" => ctx.entry.id,
             "file_id" => ctx.form_file.id
           }

    refute inspect(event) =~ "Jane Doe"
  end

  test "a HEAD records nothing", ctx do
    {conn, _admin} = sign_in(ctx.conn, :admin)
    assert conn |> head(ctx.path) |> response(200) == ""
    assert events(ctx.form) == []
  end

  test "an editor, a viewer, a visitor and another site's admin get a 404", ctx do
    for role <- [:editor, :viewer] do
      {conn, _user} = sign_in(ctx.conn, role)
      assert conn |> get(ctx.path) |> response(404)
    end

    assert ctx.conn |> get(ctx.path) |> response(404)

    # An admin elsewhere, and only a viewer here.
    {conn, user} = sign_in(ctx.conn, :viewer)
    org = KilnCMS.OrgFixtures.org("ffd-other")

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: :admin
    })

    assert conn |> get(ctx.path) |> response(404)
    assert events(ctx.form) == []
  end

  test "a file of another site is a 404 for an admin of this one", ctx do
    org = KilnCMS.OrgFixtures.org("ffd-file")
    opts = [authorize?: false, tenant: org.id]
    form = CMS.create_form!(%{name: "There", slug: "there"}, opts)
    entry = CMS.create_form_submission!(%{form_id: form.id, data: %{}}, opts)
    file = file!(form, entry, ctx.tmp_dir)

    {conn, _admin} = sign_in(ctx.conn, :admin)
    assert conn |> get(file_path(form.id, entry.id, file.id)) |> response(404)
  end

  test "another form's or entry's address, or no id at all, is a 404", ctx do
    {conn, _admin} = sign_in(ctx.conn, :admin)
    other = form!()
    other_entry = entry!(ctx.form)

    for path <- [
          file_path(other.id, ctx.entry.id, ctx.form_file.id),
          file_path(ctx.form.id, other_entry.id, ctx.form_file.id),
          file_path(ctx.form.id, ctx.entry.id, Ash.UUID.generate()),
          file_path("x", "y", "z"),
          file_path(ctx.form.id, ctx.entry.id, "%00")
        ],
        do: assert(get(conn, path).status in [400, 404])

    assert events(ctx.form) == []
  end

  test "a file missing from its store is a 404 and no download", ctx do
    File.rm!(Path.join(ctx.tmp_dir, ctx.form_file.storage_key))
    {conn, _admin} = sign_in(ctx.conn, :admin)
    assert conn |> get(ctx.path) |> response(404)
    assert events(ctx.form) == []
  end
end
