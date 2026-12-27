defmodule KilnCMS.CMS.FormSubmissionTest do
  @moduledoc """
  `FormSubmission` moderation (#477): the `:mark_spam`/`:mark_reviewed`
  actions, status filtering, and admin-only policies. The scoring pipeline
  itself is covered end-to-end in `KilnCMS.FormsTest`.
  """
  use KilnCMS.DataCase, async: true

  require Ash.Query

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fs-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp viewer do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fs-viewer-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :viewer
    })
  end

  defp form!(admin) do
    CMS.create_form!(%{name: "Contact", slug: "fs-#{System.unique_integer([:positive])}"},
      actor: admin
    )
  end

  defp submission!(form) do
    CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "hi"}},
      authorize?: false
    )
  end

  describe "mark_spam / mark_reviewed" do
    test "mark_spam flips a :new submission to :spam" do
      admin = admin()
      submission = submission!(form!(admin))
      assert submission.status == :new

      assert {:ok, marked} = CMS.mark_form_submission_spam(submission, %{}, actor: admin)
      assert marked.status == :spam
    end

    test "mark_reviewed corrects a false-positive :spam back to legitimate" do
      admin = admin()
      submission = submission!(form!(admin))
      {:ok, spam} = CMS.mark_form_submission_spam(submission, %{}, actor: admin)

      assert {:ok, reviewed} = CMS.mark_form_submission_reviewed(spam, %{}, actor: admin)
      assert reviewed.status == :reviewed
    end

    test "the original spam_score survives a manual status correction" do
      admin = admin()
      form = form!(admin)

      submission =
        CMS.create_form_submission!(
          %{form_id: form.id, data: %{"message" => "Buy http://a.co http://b.co http://c.co"}},
          authorize?: false
        )

      assert submission.spam_score > 0
      {:ok, reviewed} = CMS.mark_form_submission_reviewed(submission, %{}, actor: admin)
      assert reviewed.spam_score == submission.spam_score
    end
  end

  describe "status filtering" do
    test "recent_for_form filters by status when given, lists all when not" do
      admin = admin()
      form = form!(admin)
      new_one = submission!(form)
      {:ok, spam_one} = submission!(form) |> CMS.mark_form_submission_spam(%{}, actor: admin)

      all = CMS.recent_form_submissions!(form.id, actor: admin)
      assert length(all) == 2

      only_spam = CMS.recent_form_submissions!(form.id, %{status: :spam}, actor: admin)
      assert [%{id: id}] = only_spam
      assert id == spam_one.id

      only_new = CMS.recent_form_submissions!(form.id, %{status: :new}, actor: admin)
      assert [%{id: id}] = only_new
      assert id == new_one.id
    end
  end

  describe "policies" do
    test "admins may read, moderate and destroy; viewers may not" do
      admin = admin()
      viewer = viewer()
      submission = submission!(form!(admin))

      assert {:ok, _} = CMS.get_form_submission(submission.id, actor: admin)
      # A get_by read to a policy-denied actor comes back not-found rather
      # than forbidden — Ash filters the row out rather than revealing it
      # exists at all.
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.get_form_submission(submission.id, actor: viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.mark_form_submission_spam(submission, %{}, actor: viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.destroy_form_submission(submission, actor: viewer)
    end
  end

  describe "count_with_key (#2345)" do
    defp editor do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "fs-editor-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :editor
      })
    end

    # An account that is an admin of `org` alone: a viewer everywhere else.
    defp org_admin(org) do
      user = viewer()

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        organization_id: org.id,
        user_id: user.id,
        role: :admin
      })

      user
    end

    defp keyed_submission!(form, data, opts \\ []) do
      CMS.create_form_submission!(
        %{form_id: form.id, data: data},
        Keyword.put(opts, :authorize?, false)
      )
    end

    test "counts the form's submissions whose data carries the key, spam included" do
      admin = admin()
      form = form!(admin)
      keyed_submission!(form, %{"email" => "a@example.com", "message" => "hi"})

      keyed_submission!(form, %{"email" => "b@example.com"})
      |> CMS.mark_form_submission_spam!(%{}, actor: admin)

      keyed_submission!(form, %{"message" => "no email"})

      assert {:ok, 2} = CMS.count_form_submissions_with_key(form.id, "email", actor: admin)
    end

    test "a key no submission carries counts 0, and another form's submissions don't count" do
      admin = admin()
      form = form!(admin)
      other = form!(admin)
      keyed_submission!(form, %{"message" => "hi"})
      keyed_submission!(other, %{"email" => "a@example.com"})

      assert {:ok, 0} = CMS.count_form_submissions_with_key(form.id, "email", actor: admin)
      assert {:ok, 1} = CMS.count_form_submissions_with_key(other.id, "email", actor: admin)
    end

    test "is refused, not counted as 0, for anyone but an admin" do
      admin = admin()
      form = form!(admin)
      keyed_submission!(form, %{"email" => "a@example.com"})

      for actor <- [editor(), viewer(), nil, KilnCMS.Forms.system()] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.count_form_submissions_with_key(form.id, "email", actor: actor),
               "expected #{inspect(actor)} to be refused"
      end
    end

    test "an admin of another org counts nothing of this org's form, and is refused in it" do
      org_a = KilnCMS.OrgFixtures.org("fs-count-a")
      org_b = KilnCMS.OrgFixtures.org("fs-count-b")

      form =
        CMS.create_form!(%{name: "A", slug: "fs-a-#{System.unique_integer([:positive])}"},
          actor: admin(),
          tenant: org_a
        )

      keyed_submission!(form, %{"email" => "a@example.com"}, tenant: org_a)
      admin_b = org_admin(org_b)

      assert {:ok, 0} =
               CMS.count_form_submissions_with_key(form.id, "email",
                 actor: admin_b,
                 tenant: org_b
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.count_form_submissions_with_key(form.id, "email",
                 actor: admin_b,
                 tenant: org_a
               )

      assert {:ok, 1} =
               CMS.count_form_submissions_with_key(form.id, "email",
                 actor: org_admin(org_a),
                 tenant: org_a
               )
    end

    @tag :strict_tenancy
    test "without a tenant, under strict tenancy, it fails rather than counting" do
      org = KilnCMS.OrgFixtures.org("fs-count-strict")
      admin = admin()

      form =
        CMS.create_form!(%{name: "A", slug: "fs-s-#{System.unique_integer([:positive])}"},
          actor: admin,
          tenant: org
        )

      keyed_submission!(form, %{"email" => "a@example.com"}, tenant: org)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               CMS.count_form_submissions_with_key(form.id, "email", actor: admin)

      assert Enum.any?(errors, &match?(%Ash.Error.Invalid.TenantRequired{}, &1))
    end
  end

  describe "rename_key (#2344)" do
    defp field!(form, name, opts \\ []) do
      CMS.create_form_field!(
        %{form_id: form.id, name: name, label: name, field_type: :text},
        Keyword.put(opts, :authorize?, false)
      )
    end

    defp rename_field!(field, name, opts \\ []),
      do: CMS.update_form_field!(field, %{name: name}, Keyword.put(opts, :authorize?, false))

    defp stored(submission),
      do: CMS.get_form_submission!(submission.id, authorize?: false).data

    test "moves the old key's value to the new one in this form's entries only" do
      admin = admin()
      form = form!(admin)
      other = form!(admin)
      field = form |> field!("string") |> rename_field!("full_name")

      values = [
        "Ada",
        42,
        1.5,
        true,
        nil,
        ["a", "b"],
        %{"street" => "Main", "city" => "X"}
      ]

      moved = for v <- values, do: keyed_submission!(form, %{"string" => v, "message" => "hi"})

      spam =
        form
        |> keyed_submission!(%{"string" => "spam"})
        |> CMS.mark_form_submission_spam!(%{}, actor: admin)

      untouched = keyed_submission!(form, %{"message" => "no key"})
      elsewhere = keyed_submission!(other, %{"string" => "other form"})

      assert {:ok, %{renamed: 8, skipped: 0}} =
               CMS.rename_form_submission_key(form.id, field.id, "string", "full_name",
                 actor: admin
               )

      for {submission, value} <- Enum.zip(moved, values) do
        assert stored(submission) == %{"full_name" => value, "message" => "hi"}
      end

      assert stored(spam) == %{"full_name" => "spam"}
      assert stored(untouched) == %{"message" => "no key"}
      assert stored(elsewhere) == %{"string" => "other form"}

      assert {:ok, 0} = CMS.count_form_submissions_with_key(form.id, "string", actor: admin)
    end

    test "an entry already holding the new key is skipped, never overwritten" do
      admin = admin()
      form = form!(admin)
      field = form |> field!("email") |> rename_field!("work_email")

      both = keyed_submission!(form, %{"email" => "old@x", "work_email" => "kept@x"})
      one = keyed_submission!(form, %{"email" => "moved@x"})

      assert {:ok, %{renamed: 1, skipped: 1}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin
               )

      assert stored(both) == %{"email" => "old@x", "work_email" => "kept@x"}
      assert stored(one) == %{"work_email" => "moved@x"}
    end

    test "swapping two names through a temporary one keeps each value with its field" do
      admin = admin()
      form = form!(admin)
      a = field!(form, "a")
      b = field!(form, "b")
      entry = keyed_submission!(form, %{"a" => "value of a", "b" => "value of b"})

      rename = fn field, from, to ->
        renamed = rename_field!(field, to)

        assert {:ok, %{skipped: 0}} =
                 CMS.rename_form_submission_key(form.id, field.id, from, to, actor: admin)

        renamed
      end

      a = rename.(a, "a", "tmp")
      _b = rename.(b, "b", "a")
      _a = rename.(a, "tmp", "b")

      assert stored(entry) == %{"a" => "value of b", "b" => "value of a"}
    end

    test "is refused when the rename no longer stands, and writes nothing" do
      admin = admin()
      form = form!(admin)
      field = form |> field!("email") |> rename_field!("work_email")
      entry = keyed_submission!(form, %{"email" => "a@x"})

      # The field was renamed again since.
      renamed_again = rename_field!(field, "contact")

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin
               )

      # Another field took the old name: its values are not ours to move.
      _taken = field!(form, "email")

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.rename_form_submission_key(form.id, renamed_again.id, "email", "contact",
                 actor: admin
               )

      # A different field of the new name is not the renamed one.
      replaced = field!(form, "work_email")

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin
               )

      # The same name both ways.
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.rename_form_submission_key(form.id, replaced.id, "work_email", "work_email",
                 actor: admin
               )

      assert stored(entry) == %{"email" => "a@x"}
    end

    test "the files of the moved entries move with them, a skipped entry's don't (#2263)" do
      admin = admin()
      form = form!(admin)
      field = form |> field!("cv") |> rename_field!("resume")

      [moved, skipped] =
        for data <- [%{"cv" => "a.pdf"}, %{"cv" => "b.pdf", "resume" => "kept"}] do
          entry = keyed_submission!(form, data)

          Ash.Seed.seed!(KilnCMS.CMS.FormFile, %{
            org_id: form.org_id,
            form_id: form.id,
            form_submission_id: entry.id,
            field_name: "cv",
            filename: "a.pdf",
            content_type: "application/pdf",
            byte_size: 1,
            sha256: "abc",
            storage_key: "form-#{Ecto.UUID.generate()}.pdf",
            scanned_at: DateTime.utc_now(),
            attached_at: DateTime.utc_now()
          })
        end

      assert {:ok, %{renamed: 1, skipped: 1}} =
               CMS.rename_form_submission_key(form.id, field.id, "cv", "resume", actor: admin)

      assert Ash.reload!(moved, authorize?: false).field_name == "resume"
      assert Ash.reload!(skipped, authorize?: false).field_name == "cv"
    end

    test "is refused for anyone but an admin" do
      admin = admin()
      form = form!(admin)
      field = form |> field!("email") |> rename_field!("work_email")
      entry = keyed_submission!(form, %{"email" => "a@x"})

      for actor <- [editor(), viewer(), nil, KilnCMS.Forms.system()] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                   actor: actor
                 ),
               "expected #{inspect(actor)} to be refused"
      end

      assert stored(entry) == %{"email" => "a@x"}
    end

    test "an admin of another org can rename nothing in this org's form, and audits it in theirs" do
      org_a = KilnCMS.OrgFixtures.org("fs-rename-a")
      org_b = KilnCMS.OrgFixtures.org("fs-rename-b")

      form =
        CMS.create_form!(%{name: "A", slug: "fs-ra-#{System.unique_integer([:positive])}"},
          actor: admin(),
          tenant: org_a
        )

      field = form |> field!("email", tenant: org_a) |> rename_field!("work_email", tenant: org_a)
      entry = keyed_submission!(form, %{"email" => "a@x"}, tenant: org_a)
      admin_b = org_admin(org_b)

      # In its own site the form has no such field: refused, not an empty success.
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin_b,
                 tenant: org_b
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin_b,
                 tenant: org_a
               )

      assert stored(entry) == %{"email" => "a@x"}

      admin_a = org_admin(org_a)

      assert {:ok, %{renamed: 1, skipped: 0}} =
               CMS.rename_form_submission_key(form.id, field.id, "email", "work_email",
                 actor: admin_a,
                 tenant: org_a
               )

      assert stored(entry) == %{"work_email" => "a@x"}

      assert [event] =
               KilnCMS.Security.list_events!(
                 %{type: :org_setting_changed, actor_id: admin_a.id},
                 tenant: org_a,
                 authorize?: false
               )

      assert event.target_type == "form"
      assert event.target_id == form.id

      assert event.metadata == %{
               "setting" => "form_entries",
               "updated" => 1,
               "from" => "email",
               "to" => "work_email"
             }
    end
  end

  describe "retention" do
    test "the prune trigger's window only ever matches :spam rows past the cutoff" do
      admin = admin()
      form = form!(admin)

      fresh_spam =
        submission!(form)
        |> CMS.mark_form_submission_spam!(%{}, actor: admin)

      stale_spam =
        submission!(form)
        |> CMS.mark_form_submission_spam!(%{}, actor: admin)
        |> Ash.Seed.update!(%{
          inserted_at:
            DateTime.add(
              DateTime.utc_now(),
              -(CMS.FormSubmission.spam_retention_days() + 1),
              :day
            )
        })

      stale_legit =
        submission!(form)
        |> Ash.Seed.update!(%{
          inserted_at:
            DateTime.add(
              DateTime.utc_now(),
              -(CMS.FormSubmission.spam_retention_days() + 1),
              :day
            )
        })

      due =
        CMS.FormSubmission
        |> Ash.Query.filter(
          status == :spam and
            inserted_at <= ago(^CMS.FormSubmission.spam_retention_days(), :day)
        )
        |> Ash.read!(authorize?: false)
        |> Enum.map(& &1.id)

      assert stale_spam.id in due
      refute fresh_spam.id in due
      refute stale_legit.id in due
    end
  end
end
