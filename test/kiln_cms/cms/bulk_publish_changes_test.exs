defmodule KilnCMS.CMS.BulkPublishChangesTest do
  @moduledoc """
  The unpublished changes of many live records published in one run
  (`KilnCMS.CMS.BulkPublishChanges`): who may, what each record answers, and
  that only the version that was confirmed goes live.
  """
  # `async: false`: the safety-field list is one cached row per organization,
  # and these tests use the default org.
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.FailingReads

  alias KilnCMS.CMS
  alias KilnCMS.CMS.BulkPublishChanges
  alias KilnCMS.CMS.EditorialSettings
  alias KilnCMS.CMS.WorkingCopy

  defp user(role, extra \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "bulk-pc-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )
  end

  defp org, do: KilnCMS.Accounts.default_org_id()

  defp settings!(admin, attrs),
    do: {:ok, _} = EditorialSettings.save(attrs, actor: admin, tenant: org())

  defp draft!(admin) do
    n = System.unique_integer([:positive])
    CMS.create_page!(%{title: "Live #{n}", slug: "bulk-pc-#{n}"}, actor: admin)
  end

  defp live!(admin) do
    page = draft!(admin)
    CMS.publish_page!(page, %{}, actor: admin)
    reload(page)
  end

  defp hold!(page, fields, actor) do
    {:ok, _} = CMS.save_page_working_copy(reload(page), %{fields: fields}, actor: actor)
    reload(page)
  end

  defp pending!(admin), do: admin |> live!() |> hold!(%{"seo_title" => "Held"}, admin)

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp plan(pages, actor),
    do: pages |> Enum.map(&{"page", &1.id}) |> BulkPublishChanges.plan(opts(actor))

  defp run(plan, actor), do: BulkPublishChanges.run(plan, opts(actor))
  defp opts(actor), do: [actor: actor, tenant: org()]

  defp versions(page) do
    CMS.list_page_versions!(authorize?: false, tenant: page.org_id)
    |> Enum.filter(
      &(&1.version_source_id == page.id and &1.version_action_name == :publish_changes)
    )
  end

  setup do
    %{admin: user(:admin)}
  end

  test "publishes each record's changes as the actor, with a version", %{admin: admin} do
    pages = [pending!(admin), pending!(admin)]

    assert {:ok, [%{status: :published}, %{status: :published}]} =
             pages |> plan(admin) |> run(admin)

    for page <- pages do
      assert reload(page).seo_title == "Held"
      refute WorkingCopy.pending?(reload(page))
      assert [%{user_id: user_id}] = versions(page)
      assert user_id == admin.id
    end
  end

  test "skips a live record with nothing pending, and a draft", %{admin: admin} do
    live = live!(admin)
    draft = draft!(admin)

    assert [%{status: :skipped, version: nil}, %{status: :skipped}] =
             plan = plan([live, draft], admin)

    assert {:ok, [%{status: :skipped}, %{status: :skipped}]} = run(plan, admin)
    assert reload(draft).state == :draft
    assert reload(live).lock_version == live.lock_version
  end

  test "what was discarded since the question is skipped", %{admin: admin} do
    page = pending!(admin)
    plan = plan([page], admin)
    CMS.discard_page_changes!(page, %{}, actor: admin)

    assert {:ok, [%{status: :skipped}]} = run(plan, admin)
  end

  test "a record saved after the question is refused, and the others go on", %{admin: admin} do
    [stale, other] = pages = [pending!(admin), pending!(admin)]
    plan = plan(pages, admin)
    hold!(stale, %{"seo_title" => "Not confirmed"}, admin)

    assert {:ok, [%{status: :refused, reason: :stale}, %{status: :published}]} = run(plan, admin)
    assert reload(stale).seo_title == nil
    assert WorkingCopy.pending?(reload(stale))
    assert reload(other).seo_title == "Held"
  end

  test "a record saved between the run's own read and its write is refused", %{admin: admin} do
    page = pending!(admin)
    plan = plan([page], admin)
    test_pid = self()
    handler = "bulk-pc-#{System.unique_integer([:positive])}"

    # Another session's save, landing right after the run read the row.
    :telemetry.attach(
      handler,
      [:ash, :cms, :read, :stop],
      fn _event, _measures, %{resource_short_name: name}, _config ->
        if self() == test_pid and name == :page do
          :telemetry.detach(handler)

          KilnCMS.Repo.query!(
            "UPDATE pages SET lock_version = lock_version + 1 WHERE id = $1",
            [Ecto.UUID.dump!(page.id)]
          )
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, [%{status: :refused, reason: :stale}]} = run(plan, admin)
    assert reload(page).seo_title == nil
  end

  test "a field also changed on the live page is refused as a conflict", %{admin: admin} do
    page = pending!(admin)
    CMS.update_page!(page, %{seo_title: "From the API"}, actor: admin)

    assert {:ok, [%{status: :refused, reason: :conflict}]} = [page] |> plan(admin) |> run(admin)
    assert reload(page).seo_title == "From the API"
  end

  test "a change to a safety field is refused for its severity, others publish", %{admin: admin} do
    save = &CMS.save_site_safety_fields!(%{fields: &1}, actor: admin, tenant: org())
    save.(%{"page" => ["seo_title"]})
    on_exit(fn -> save.(%{}) end)

    safety = pending!(admin)
    plain = admin |> live!() |> hold!(%{"seo_description" => "Plain"}, admin)

    assert {:ok, [%{status: :refused, reason: :severity}, %{status: :published}]} =
             [safety, plain] |> plan(admin) |> run(admin)

    assert reload(safety).seo_title == nil
    assert WorkingCopy.pending?(reload(safety))
    assert versions(safety) == []
    assert reload(plain).seo_description == "Plain"
  end

  test "a type the site asks a note for is refused for the note", %{admin: admin} do
    page = pending!(admin)
    settings!(admin, %{change_note_types: ["page"]})

    assert {:ok, [%{status: :refused, reason: :change_note}]} =
             [page] |> plan(admin) |> run(admin)

    assert WorkingCopy.pending?(reload(page))
  end

  test "a trashed record, a malformed id and an unknown type are gone", %{admin: admin} do
    page = pending!(admin)
    plan = plan([page], admin)
    CMS.destroy_page!(page, actor: admin)
    assert {:ok, [%{status: :gone}]} = run(plan, admin)

    keys = [{"page", "nope"}, {"nosuchtype", Ecto.UUID.generate()}]
    plan = BulkPublishChanges.plan(keys, opts(admin))
    assert {:ok, [%{status: :gone}, %{status: :gone}]} = run(plan, admin)
  end

  test "a record that could not be read is not called gone", %{admin: admin} do
    page = pending!(admin)
    plan = plan([page], admin)

    assert {:ok, [%{status: :refused, reason: :unreadable}]} =
             error_reads(:page, fn -> run(plan, admin) end)

    assert WorkingCopy.pending?(reload(page))
  end

  test "a record that could not be read for the question is not called unchanged", ctx do
    page = pending!(ctx.admin)
    plan = error_reads(:page, fn -> plan([page], ctx.admin) end)
    assert [%{status: :unreadable}] = plan
    assert {:ok, [%{status: :refused, reason: :unreadable}]} = run(plan, ctx.admin)
  end

  test "a publish stored before a read after it failed is called published", %{admin: admin} do
    settings!(admin, %{editors_can_publish: true})
    editor = user(:editor)
    page = pending!(admin)
    plan = plan([page], editor)

    # Only once the write is committed, when the returned record is masked.
    after_commit = fn ->
      not KilnCMS.Repo.in_transaction?() and not WorkingCopy.pending?(reload(page))
    end

    assert {:ok, [%{status: :published}]} =
             fail_reads(:org_membership, fn -> run(plan, editor) end, if: after_commit)

    assert reload(page).seo_title == "Held"
  end

  describe "who may" do
    test "an editor only where the site lets editors publish", %{admin: admin} do
      editor = user(:editor)
      page = pending!(admin)
      settings!(admin, %{editors_can_publish: false})

      refute BulkPublishChanges.may_publish?(editor, org())
      assert {:error, :forbidden} = [page] |> plan(editor) |> run(editor)
      assert WorkingCopy.pending?(reload(page))

      settings!(admin, %{editors_can_publish: true})
      assert {:ok, [%{status: :published}]} = [page] |> plan(editor) |> run(editor)
    end

    test "never a viewer, nor nobody", %{admin: admin} do
      page = pending!(admin)
      settings!(admin, %{editors_can_publish: true})

      for actor <- [user(:viewer), nil] do
        refute BulkPublishChanges.may_publish?(actor, org())
        assert {:error, :forbidden} = [page] |> plan(admin) |> run(actor)
      end

      assert WorkingCopy.pending?(reload(page))
    end

    test "an editor scoped to other types is refused by the policy", %{admin: admin} do
      settings!(admin, %{editors_can_publish: true})
      editor = user(:editor, %{editable_types: ["post"]})
      page = pending!(admin)

      assert {:ok, [%{status: :refused, reason: %Ash.Error.Forbidden{}}]} =
               [page] |> plan(admin) |> run(editor)

      assert WorkingCopy.pending?(reload(page))
    end
  end
end
