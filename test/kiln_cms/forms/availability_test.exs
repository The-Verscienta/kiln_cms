defmodule KilnCMS.Forms.AvailabilityTest do
  @moduledoc """
  A form's open/close schedule, entry limits and closed message (#2264):
  `KilnCMS.Forms.Availability` at the edges of the window, `Forms.submit/3`
  refusing a closed or full form, the limits counted inside the submission's
  create (`Changes.EnforceFormEntryLimits`), the `:closed_by_slug` read an
  anonymous visitor may make, and the site's retention default the form's
  `retention_days` overrides (#2265).
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.FormEntryLimit
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Availability
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  @opens ~U[2026-12-01 09:00:00Z]
  @closes ~U[2026-12-08 17:00:00Z]

  defp admin do
    Ash.Seed.seed!(Accounts.User, %{
      email: "fa-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form!(attrs, fields \\ [%{name: "email", label: "Email", field_type: :email}]) do
    actor = admin()
    slug = "fa-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, attrs), actor: actor)

    for {field, position} <- Enum.with_index(fields) do
      CMS.create_form_field!(Map.merge(%{form_id: form.id, position: position}, field),
        actor: actor
      )
    end

    Forms.get_active(form.slug) || form
  end

  # A submission the scorer holds as spam: no human-verification token.
  defp spam!(form, data) do
    CMS.create_form_submission!(%{form_id: form.id, data: data, challenge: :missing},
      actor: Forms.system(),
      tenant: form.org_id
    )
  end

  defp stored(form),
    do: form.id |> CMS.export_form_submissions!(actor: admin(), tenant: form.org_id) |> length()

  test "answers_publicly?/1: active, or inactive with a closed message (#3984)" do
    assert Availability.answers_publicly?(%{active: true, closed_message: nil})
    # The schedule plays no part: a form that has ended still answers.
    assert Availability.answers_publicly?(%{active: true, closes_at: ~U[2020-01-01 00:00:00Z]})
    refute Availability.answers_publicly?(%{active: false})
    refute Availability.answers_publicly?(%{active: false, closed_message: nil})
    refute Availability.answers_publicly?(%{active: false, closed_message: ""})
    assert Availability.answers_publicly?(%{active: false, closed_message: "Back soon."})
  end

  describe "status/2 at the edges of the schedule" do
    test "opens exactly at opens_at and closes exactly at closes_at" do
      form = %{active: true, opens_at: @opens, closes_at: @closes}

      assert Availability.status(form, DateTime.add(@opens, -1)) == {:closed, :not_open_yet}
      assert Availability.status(form, @opens) == :open
      assert Availability.status(form, DateTime.add(@closes, -1)) == :open
      assert Availability.status(form, @closes) == {:closed, :ended}
      assert Availability.status(form, DateTime.add(@closes, 1)) == {:closed, :ended}
    end

    test "no schedule is always open, and an inactive form is closed whatever the clock" do
      assert Availability.status(%{active: true, opens_at: nil, closes_at: nil}) == :open
      refute Availability.scheduled?(%{opens_at: nil, closes_at: nil})

      assert Availability.status(%{active: false, opens_at: nil, closes_at: nil}) ==
               {:closed, :inactive}
    end

    test "the closed text is the form's own message, else a default for the reason" do
      assert Availability.closed_text(%{closed_message: "Back in March."}, :ended) ==
               "Back in March."

      assert Availability.closed_text(%{closed_message: nil}, :not_open_yet) ==
               "This form isn't open yet."

      assert Availability.closed_text(%{closed_message: ""}, :ended) ==
               "This form is no longer accepting submissions."
    end
  end

  describe "the form's settings" do
    test "a window that closes before it opens is refused" do
      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.create_form(
                 %{name: "W", slug: "fa-w-#{System.unique_integer([:positive])}"}
                 |> Map.merge(%{opens_at: @closes, closes_at: @opens}),
                 actor: admin()
               )

      assert Exception.message(error) =~ "must be later than the opening time"
    end

    test "limits and retention are bounded" do
      for attrs <- [%{max_entries: 0}, %{max_entries_per_email: 1001}, %{retention_days: -1}] do
        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.create_form(
                   Map.merge(
                     %{name: "B", slug: "fa-b-#{System.unique_integer([:positive])}"},
                     attrs
                   ),
                   actor: admin()
                 )
      end
    end
  end

  describe "submit/3 and the schedule" do
    test "a submission before opens_at or from closes_at on is refused as closed" do
      form = form!(%{opens_at: @opens, closes_at: @closes})
      params = %{"email" => "a@example.com"}

      assert {:error, {:closed, :not_open_yet}} =
               Forms.submit(form, params, now: DateTime.add(@opens, -1))

      assert {:ok, %{}} = Forms.submit(form, params, now: @opens)
      assert {:error, {:closed, :ended}} = Forms.submit(form, params, now: @closes)
      assert stored(form) == 1
    end

    test "a closed form answers a filled honeypot the same way" do
      form = form!(%{closes_at: @opens})

      assert {:error, {:closed, :ended}} =
               Forms.submit(form, %{"website" => "spam"}, now: @closes)
    end
  end

  describe "max_entries" do
    test "the entry that fills the form is stored and the next is refused as full" do
      form = form!(%{max_entries: 2})

      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})
      assert {:ok, _} = Forms.submit(form, %{"email" => "b@example.com"})
      assert {:error, {:closed, :full}} = Forms.submit(form, %{"email" => "c@example.com"})
      assert stored(form) == 2
    end

    test "spam never counts towards it" do
      form = form!(%{max_entries: 1})

      spam!(form, %{"email" => "bot@example.com"})
      spam!(form, %{"email" => "bot@example.com"})

      assert {:ok, %{status: :new}} = Forms.submit(form, %{"email" => "a@example.com"})
    end

    test "a full form refuses spam too" do
      form = form!(%{max_entries: 1})
      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               CMS.create_form_submission(
                 %{form_id: form.id, data: %{}, challenge: :missing},
                 actor: Forms.system(),
                 tenant: form.org_id
               )

      assert [%FormEntryLimit{limit: :total}] = errors
    end

    test "a limit lowered after the form was read applies to the next submission" do
      form = form!(%{max_entries: 5})
      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})

      CMS.update_form!(CMS.get_form!(form.id, authorize?: false), %{max_entries: 1},
        authorize?: false
      )

      # `form` is the struct read before the limit was lowered.
      assert {:error, {:closed, :full}} = Forms.submit(form, %{"email" => "b@example.com"})
    end

    # A form read with no limit skips the re-read (one read fewer per
    # submission): a limit set in the moment between that read and the insert
    # applies from the next read on.
    test "a limit set after a limit-less form was read applies once the form is read again" do
      form = form!(%{})
      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})

      updated =
        CMS.update_form!(CMS.get_form!(form.id, authorize?: false), %{max_entries: 1},
          authorize?: false
        )

      assert {:error, {:closed, :full}} = Forms.submit(updated, %{"email" => "b@example.com"})
    end
  end

  describe "max_entries when an entry leaves spam (#3813)" do
    defp mark_reviewed(entry, form),
      do: CMS.mark_form_submission_reviewed(entry, %{}, actor: admin(), tenant: form.org_id)

    test "a full form refuses to take an entry out of spam, and it stays spam" do
      form = form!(%{max_entries: 1})
      held = spam!(form, %{"email" => "maybe@example.com"})
      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})

      assert {:error, %Ash.Error.Invalid{errors: errors}} = mark_reviewed(held, form)
      assert [%FormEntryLimit{limit: :total}] = errors

      assert {:ok, %{status: :spam}} =
               CMS.get_form_submission(held.id, actor: admin(), tenant: form.org_id)

      assert stored(form) == 2
    end

    test "with room left it is taken out of spam and counts from then on" do
      form = form!(%{max_entries: 1})
      held = spam!(form, %{"email" => "maybe@example.com"})

      assert {:ok, %{status: :reviewed}} = mark_reviewed(held, form)
      assert {:error, {:closed, :full}} = Forms.submit(form, %{"email" => "b@example.com"})
    end

    test "an entry that already counted is marked reviewed on a full form" do
      form = form!(%{max_entries: 1})
      assert {:ok, entry} = Forms.submit(form, %{"email" => "a@example.com"})

      assert {:ok, %{status: :reviewed}} = mark_reviewed(entry, form)
    end

    test "the per-address limit does not hold an entry in spam" do
      form = form!(%{max_entries_per_email: 1})
      assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})
      held = spam!(form, %{"email" => "a@example.com"})

      assert {:ok, %{status: :reviewed}} = mark_reviewed(held, form)
    end
  end

  describe "max_entries_per_email" do
    test "is counted by address, trimmed and case-insensitively, on the email field" do
      form = form!(%{max_entries_per_email: 1})

      assert {:ok, _} = Forms.submit(form, %{"email" => "Ada@Example.com"})

      assert {:error, %{"email" => "has already been used to send this form"}} =
               Forms.submit(form, %{"email" => " ada@example.COM "})

      assert {:ok, _} = Forms.submit(form, %{"email" => "grace@example.com"})
      assert stored(form) == 2
    end

    test "spam is not counted, and is not refused by it" do
      form = form!(%{max_entries_per_email: 1})

      spam!(form, %{"email" => "ada@example.com"})
      assert {:ok, %{status: :new}} = Forms.submit(form, %{"email" => "ada@example.com"})
      assert %{status: :spam} = spam!(form, %{"email" => "ada@example.com"})
    end

    test "a form with no email field has nothing to count" do
      form =
        form!(%{max_entries_per_email: 1}, [%{name: "name", label: "Name", field_type: :string}])

      assert {:ok, _} = Forms.submit(form, %{"name" => "Ada"})
      assert {:ok, _} = Forms.submit(form, %{"name" => "Ada"})
    end

    test "a submission that leaves the email blank is not limited" do
      form = form!(%{max_entries_per_email: 1})

      assert {:ok, _} = Forms.submit(form, %{})
      assert {:ok, _} = Forms.submit(form, %{"email" => ""})
    end
  end

  describe "the :closed_by_slug read" do
    test "anonymous visitors read an inactive form only when it has a closed message" do
      with_message = form!(%{active: false, closed_message: "We're closed for the winter."})
      without = form!(%{active: false})
      active = form!(%{closed_message: "Not shown while open."})

      assert %{id: id} = Forms.get_closed(with_message.slug)
      assert id == with_message.id
      assert Forms.get_closed(without.slug) == nil
      assert Forms.get_closed(active.slug) == nil
    end

    test "the closed form's fields stay unreadable to an anonymous visitor" do
      form = form!(%{active: false, closed_message: "Closed."})

      assert {:ok, []} = CMS.form_fields_for(form.id, authorize?: true, tenant: form.org_id)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.form_fields_for(form.id,
                 authorize?: true,
                 authorize_with: :error,
                 tenant: form.org_id
               )
    end

    test "another site's slug is not found" do
      form = form!(%{active: false, closed_message: "Closed."})
      assert Forms.get_closed(form.slug, org("fa-other").id) == nil
    end
  end

  describe "FormRetentionSettings" do
    setup do
      org = org("fa-ret")
      %{org: org, admin: member(org, :admin)}
    end

    test "a site admin saves the default; the retention prune may read it, the form pipeline may not",
         %{org: org, admin: admin} do
      assert {:ok, %{retention_days: 90}} =
               CMS.save_form_retention_settings(%{retention_days: 90}, actor: admin, tenant: org)

      assert [%{retention_days: 90}] =
               CMS.list_form_retention_settings!(
                 actor: SystemActor.new(:form_retention),
                 authorize_with: :error,
                 tenant: org
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.list_form_retention_settings(
                 actor: Forms.system(),
                 authorize_with: :error,
                 tenant: org
               )
    end

    test "an editor may not change it, and the retention prune may not either", %{org: org} do
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_form_retention_settings(%{retention_days: 30},
                 actor: member(org, :editor),
                 tenant: org
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_form_retention_settings(%{retention_days: 30},
                 actor: SystemActor.new(:form_retention),
                 tenant: org
               )
    end
  end

  defp member(org, role) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "fa-m-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end
end
