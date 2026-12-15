defmodule KilnCMSWeb.FormBuilderAvailabilityTest do
  @moduledoc """
  The form builder's Availability settings (#2264): the open/close schedule
  typed as wall-clock time in the form's own zone and stored in UTC, the entry
  limits and the closed message, and the Entries tab's count of a limit.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Forms

  @password "password123456"

  defp authed_user(role) do
    email = "fba-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp builder(conn, form_attrs, fields \\ []) do
    admin = authed_user(:admin)
    slug = "fba-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, form_attrs), actor: admin)

    for field <- fields,
        do: CMS.create_form_field!(Map.put(field, :form_id, form.id), actor: admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    %{form: form, lv: lv, admin: admin}
  end

  defp tab(lv, name),
    do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"])) |> render_click()

  defp stored(form, admin), do: CMS.get_form!(form.id, actor: admin)

  test "saves the schedule in the form's zone, the limits and the message", %{conn: conn} do
    %{form: form, lv: lv, admin: admin} = builder(conn, %{time_zone: "Europe/Paris"})
    tab(lv, "general")

    html =
      lv
      |> form("#form-general",
        form: %{
          opens_at: "2026-12-01T09:00",
          closes_at: "2026-12-08T17:30",
          max_entries: "50",
          max_entries_per_email: "1",
          closed_message: "Registration is closed."
        }
      )
      |> render_submit()

    assert html =~ "Saved."

    saved = stored(form, admin)
    # Paris is UTC+1 in December.
    assert saved.opens_at == ~U[2026-12-01 08:00:00Z]
    assert saved.closes_at == ~U[2026-12-08 16:30:00Z]
    assert saved.max_entries == 50
    assert saved.max_entries_per_email == 1
    assert saved.closed_message == "Registration is closed."

    # Shown back as typed, in the form's zone.
    assert has_element?(lv, ~s(#gf-opens-at[value="2026-12-01T09:00"]))
    assert has_element?(lv, ~s(#gf-closes-at[value="2026-12-08T17:30"]))
  end

  test "blank inputs clear the schedule and the limits", %{conn: conn} do
    %{form: form, lv: lv, admin: admin} =
      builder(conn, %{
        opens_at: ~U[2026-12-01 08:00:00Z],
        max_entries: 5,
        max_entries_per_email: 2,
        closed_message: "Closed."
      })

    tab(lv, "general")

    lv
    |> form("#form-general",
      form: %{opens_at: "", max_entries: "", max_entries_per_email: "", closed_message: ""}
    )
    |> render_submit()

    saved = stored(form, admin)
    assert saved.opens_at == nil
    assert saved.max_entries == nil
    assert saved.max_entries_per_email == nil
    assert saved.closed_message == nil
  end

  test "a window that closes before it opens is refused and kept on screen", %{conn: conn} do
    %{form: form, lv: lv, admin: admin} = builder(conn, %{})
    tab(lv, "general")

    html =
      lv
      |> form("#form-general",
        form: %{opens_at: "2026-12-08T09:00", closes_at: "2026-12-01T09:00"}
      )
      |> render_submit()

    assert html =~ "Closes: must be later than the opening time"
    assert has_element?(lv, ~s(#gf-closes-at[value="2026-12-01T09:00"]))
    assert stored(form, admin).opens_at == nil
  end

  test "a time that isn't one is refused without saving", %{conn: conn} do
    %{form: form, lv: lv, admin: admin} = builder(conn, %{})
    tab(lv, "general")

    html =
      lv
      |> form("#form-general", form: %{opens_at: "next tuesday"})
      |> render_submit()

    assert html =~ "Enter the opening time as a date and a time"
    assert stored(form, admin).opens_at == nil
  end

  test "says when the per-address limit has no email field to count", %{conn: conn} do
    %{lv: lv} = builder(conn, %{}, [%{name: "name", label: "Name", field_type: :string}])
    tab(lv, "general")

    assert render(element(lv, "#gf-max-per-email-help")) =~ "has no email field"
  end

  test "the Entries tab counts the entries a limit allows", %{conn: conn} do
    %{form: form, lv: lv} =
      builder(conn, %{max_entries: 2}, [%{name: "email", label: "Email", field_type: :email}])

    form = Forms.get_active(form.slug)
    assert {:ok, _} = Forms.submit(form, %{"email" => "a@example.com"})
    assert {:ok, _} = Forms.submit(form, %{"email" => "b@example.com"})

    tab(lv, "entries")

    text = lv |> element("#entries-limit") |> render()
    assert text =~ "2 of 2 entries stored."
    assert text =~ "The form is full"
  end

  test "a full form keeps an entry in spam and says why (#3813)", %{conn: conn} do
    %{form: form, lv: lv} =
      builder(conn, %{max_entries: 1}, [%{name: "email", label: "Email", field_type: :email}])

    held =
      CMS.create_form_submission!(
        %{form_id: form.id, data: %{"email" => "maybe@example.com"}, challenge: :missing},
        actor: Forms.system(),
        tenant: form.org_id
      )

    assert {:ok, _} = Forms.submit(Forms.get_active(form.slug), %{"email" => "a@example.com"})

    tab(lv, "entries")

    html =
      lv
      |> element(~s(button[phx-click="mark_submission_reviewed"][phx-value-id="#{held.id}"]))
      |> render_click()

    assert html =~ "so 1 entry stays in spam"
    assert CMS.get_form_submission!(held.id, authorize?: false).status == :spam
  end

  test "an inactive form with a closed message shows its address (#3813)", %{conn: conn} do
    %{form: form, lv: lv} = builder(conn, %{active: false, closed_message: "Back in May."})

    assert has_element?(lv, "a#form-public-url", "/forms/#{form.slug}")
    assert has_element?(lv, "#form-public-closed", "its page shows your message while closed")
    refute render(lv) =~ "Not public while inactive."
  end

  test "an inactive form without a message says it is not public", %{conn: conn} do
    %{lv: lv} = builder(conn, %{active: false})

    assert has_element?(lv, "p#form-public-url", "Not public while inactive.")
    refute has_element?(lv, "#form-public-closed")
  end

  test "Availability links to its guide (#3813)", %{conn: conn} do
    %{lv: lv} = builder(conn, %{})
    tab(lv, "general")

    assert has_element?(
             lv,
             ~s(#gf-availability-docs[href="#{KilnCMSWeb.CoreComponents.docs_url("forms.md#open-and-close-a-form-on-a-schedule")}"])
           )
  end

  test "a form with no limit shows no count", %{conn: conn} do
    %{lv: lv} = builder(conn, %{})
    tab(lv, "entries")

    refute has_element?(lv, "#entries-limit")
  end

  describe "a full form (#3843)" do
    test "the Entries tab offers to deactivate it", %{conn: conn} do
      %{form: form, lv: lv, admin: admin} =
        builder(conn, %{max_entries: 1}, [%{name: "email", label: "Email", field_type: :email}])

      assert {:ok, _} = Forms.submit(Forms.get_active(form.slug), %{"email" => "a@example.com"})
      tab(lv, "entries")

      assert has_element?(lv, "#entries-full", "only learn it is full when they send it")

      html = lv |> element("#entries-deactivate") |> render_click()

      assert html =~ "Form deactivated."
      refute stored(form, admin).active
      refute has_element?(lv, "#entries-full")
    end

    test "is not offered while there is room, nor once inactive", %{conn: conn} do
      %{form: form, lv: lv} =
        builder(conn, %{max_entries: 2}, [%{name: "email", label: "Email", field_type: :email}])

      assert {:ok, _} = Forms.submit(Forms.get_active(form.slug), %{"email" => "a@example.com"})
      tab(lv, "entries")
      refute has_element?(lv, "#entries-full")

      %{form: form, lv: lv} = builder(conn, %{max_entries: 1, active: false})

      CMS.create_form_submission!(%{form_id: form.id, data: %{"email" => "a@example.com"}},
        actor: Forms.system(),
        tenant: form.org_id
      )

      tab(lv, "entries")
      assert has_element?(lv, "#entries-limit", "The form is full")
      refute has_element?(lv, "#entries-full")
    end
  end

  describe "changing the time zone of a scheduled form (#3843)" do
    defp type_zone(lv, zone) do
      lv
      |> element("#form-general")
      |> render_change(%{"_target" => ["form", "time_zone"], "form" => %{"time_zone" => zone}})
    end

    test "says Opens and Closes will be read in the new zone", %{conn: conn} do
      %{lv: lv} =
        builder(conn, %{time_zone: "Europe/Paris", opens_at: ~U[2026-12-01 08:00:00Z]})

      tab(lv, "general")
      refute has_element?(lv, "#gf-schedule-zone-change")

      type_zone(lv, "America/New_York")

      assert has_element?(
               lv,
               "#gf-schedule-zone-change",
               "Opens and Closes are read in America/New_York"
             )

      # Back to the stored zone, or a name still being typed: nothing moves.
      type_zone(lv, "Europe/Paris")
      refute has_element?(lv, "#gf-schedule-zone-change")

      type_zone(lv, "America/New_Yo")
      refute has_element?(lv, "#gf-schedule-zone-change")
    end

    test "says nothing for a form with no schedule", %{conn: conn} do
      %{lv: lv} = builder(conn, %{time_zone: "Europe/Paris"})
      tab(lv, "general")

      type_zone(lv, "America/New_York")
      refute has_element?(lv, "#gf-schedule-zone-change")
    end
  end
end
