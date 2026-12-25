defmodule KilnCMS.CMS.FormFileTest do
  @moduledoc """
  Who may do what with a form entry's file (part of #2263): every actor on every
  action. A row names a private file, so no person may write one.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.{CMS, SystemActor}
  alias KilnCMS.CMS.FormFile

  setup do
    org = org("form-file")

    form =
      CMS.create_form!(%{name: "Jobs", slug: "jobs"}, authorize?: false, tenant: org.id)

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: %{}},
        authorize?: false,
        tenant: org.id
      )

    attrs = %{
      form_id: form.id,
      field_name: "cv",
      filename: "cv.pdf",
      content_type: "application/pdf",
      byte_size: 1,
      sha256: "abc",
      storage_key: "form-#{Ecto.UUID.generate()}.pdf",
      scanned_at: DateTime.utc_now()
    }

    file =
      Ash.Seed.seed!(
        FormFile,
        Map.merge(attrs, %{
          org_id: org.id,
          form_submission_id: entry.id,
          attached_at: DateTime.utc_now()
        })
      )

    attrs = %{attrs | storage_key: "form-#{Ecto.UUID.generate()}.pdf"}
    %{org: org, form: form, entry: entry, form_file: file, attrs: attrs}
  end

  defp user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "ffp-#{System.unique_integer([:positive])}@example.com",
          hashed_password: "x",
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp member(org, role) do
    user = user()
    Ash.Seed.seed!(OrgMembership, %{organization_id: org.id, user_id: user.id, role: role})
    user
  end

  defp visible?(actor, %{org: org, form_file: file}) do
    case CMS.list_form_files(actor: actor, tenant: org.id) do
      {:ok, files} -> file.id in Enum.map(files, & &1.id)
      {:error, _forbidden} -> false
    end
  end

  test "is read by admins of its site alone", ctx do
    assert visible?(member(ctx.org, :admin), ctx)
    assert visible?(user(%{role: :admin}), ctx)

    for actor <- [
          nil,
          user(),
          member(ctx.org, :viewer),
          member(ctx.org, :editor),
          member(org("ffp-other"), :admin),
          SystemActor.new(:forms),
          SystemActor.new(:form_file_sweep),
          SystemActor.new(:media)
        ],
        do: refute(visible?(actor, ctx))
  end

  test "is found only under its own form and entry", ctx do
    opts = [actor: member(ctx.org, :admin), tenant: ctx.org.id]
    other = Ash.UUID.generate()
    get = &CMS.get_form_file_for_download(&1, &2, ctx.form_file.id, opts)

    assert {:ok, %{}} = get.(ctx.form.id, ctx.entry.id)
    refute match?({:ok, %{}}, get.(other, ctx.entry.id))
    refute match?({:ok, %{}}, get.(ctx.form.id, other))
  end

  test "is written by the form pipeline and the sweep alone, each its own actions", ctx do
    forms = SystemActor.new(:forms)
    sweep = SystemActor.new(:form_file_sweep)

    actors = [
      nil,
      member(ctx.org, :admin),
      user(%{role: :admin}),
      member(ctx.org, :editor),
      SystemActor.new(:media),
      forms,
      sweep
    ]

    allowed = fn action ->
      for actor <- actors, action.(actor), do: actor
    end

    tenant = [tenant: ctx.org.id]
    assert allowed.(&CMS.can_register_form_file?(&1, ctx.attrs, tenant)) == [forms]
    assert allowed.(&CMS.can_mark_form_file_stored?(&1, ctx.form_file, tenant)) == [forms]

    assert allowed.(
             &CMS.can_attach_form_file?(&1, ctx.form_file, ctx.form.id, ctx.entry.id, tenant)
           ) == [forms]

    assert allowed.(&CMS.can_claim_form_file?(&1, ctx.form_file, tenant)) == [sweep]
    assert allowed.(&CMS.can_start_form_file_delete?(&1, ctx.form_file, tenant)) == [sweep]
    assert allowed.(&CMS.can_remove_form_file?(&1, ctx.form_file, tenant)) == [sweep]
  end

  test "has no public field but its id, and no API" do
    assert FormFile |> Ash.Resource.Info.public_attributes() |> Enum.map(& &1.name) == [:id]
    extensions = Spark.extensions(FormFile)
    refute AshJsonApi.Resource in extensions
    refute AshGraphql.Resource in extensions
  end
end
