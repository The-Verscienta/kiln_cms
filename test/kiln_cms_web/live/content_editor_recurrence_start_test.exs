defmodule KilnCMSWeb.ContentEditorRecurrenceStartTest do
  @moduledoc """
  The editor's note when an event's start date is not a date of its
  recurrence rule (#2862). The site lists the series from the rule's first
  date, while some calendar apps also show the start, so the editor names the
  first date. The note never blocks a save.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"
  @note "#cf-recurrence-start-crs_repeats"

  defp authed_admin do
    email = "crs-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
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

  defp editor(conn, admin, fields \\ %{}) do
    for {name, type, label} <- [
          {"crs_when", :datetime_range, "When"},
          {"crs_repeats", :recurrence, "Repeats"}
        ] do
      CMS.create_field_definition!(
        %{content_type: :page, name: name, label: label, field_type: type},
        actor: admin
      )
    end

    page =
      CMS.create_page!(
        %{title: "Gig", slug: "crs-#{System.unique_integer([:positive])}", custom_fields: fields},
        actor: admin
      )

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    {:ok, lv, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
    {lv, page}
  end

  # 10 March 2026 is a Tuesday.
  defp fields(rrule, opts \\ []) do
    %{
      "crs_when" =>
        Map.merge(
          %{"start" => "2026-03-10T09:00", "time_zone" => "Europe/London"},
          if(opts[:all_day], do: %{"all_day" => "true"}, else: %{})
        ),
      "crs_repeats" => %{"rrule" => rrule, "exdates" => ""}
    }
  end

  defp change(lv, fields) do
    lv
    |> form("#page-editor", %{"form" => %{"custom_fields" => fields}})
    |> render_change()
  end

  test "a start that is one of the rule's dates gets no note", %{conn: conn} do
    {lv, _page} = editor(conn, authed_admin())

    change(lv, fields("FREQ=WEEKLY;BYDAY=TU"))

    refute has_element?(lv, @note)
  end

  test "a start the rule skips names the first date the site shows", %{conn: conn} do
    {lv, _page} = editor(conn, authed_admin())

    # The second Tuesday of the year: 13 January 2026 is before the start, so
    # the series opens on 12 January 2027.
    change(lv, fields("FREQ=YEARLY;BYDAY=2TU"))

    assert has_element?(lv, @note, "The first date shown will be 12 January 2027, 09:00")
    assert has_element?(lv, @note, "some calendar apps also show the start date")
  end

  test "an all-day event's note names the date alone", %{conn: conn} do
    {lv, _page} = editor(conn, authed_admin())

    change(lv, fields("FREQ=YEARLY;BYDAY=2TU", all_day: true))

    assert has_element?(lv, @note, "The first date shown will be 12 January 2027;")
  end

  test "the note follows the form: it goes when the rule is cleared or matches", %{conn: conn} do
    {lv, _page} = editor(conn, authed_admin())

    change(lv, fields("FREQ=YEARLY;BYDAY=2TU"))
    assert has_element?(lv, @note)

    change(lv, fields(""))
    refute has_element?(lv, @note)

    change(lv, fields("FREQ=YEARLY;BYDAY=2TU"))
    assert has_element?(lv, @note)

    change(lv, fields("FREQ=MONTHLY;BYDAY=2TU"))
    refute has_element?(lv, @note)
  end

  test "an invalid rule shows its own error and no note", %{conn: conn} do
    {lv, _page} = editor(conn, authed_admin())

    html = change(lv, fields("FREQ=MONTHLY;BYDAY=6TU"))

    assert html =~ "1..5 or -1..-5 in a monthly rule"
    refute has_element?(lv, @note)
  end

  test "a stored event opens with the note", %{conn: conn} do
    admin = authed_admin()

    {lv, _page} =
      editor(conn, admin, %{
        "crs_when" => %{"start" => "2026-03-10T09:00:00", "time_zone" => "Europe/London"},
        "crs_repeats" => %{"rrule" => "FREQ=YEARLY;BYDAY=2TU", "exdates" => []}
      })

    assert has_element?(lv, @note, "12 January 2027")
  end

  test "the note does not block a save", %{conn: conn} do
    admin = authed_admin()
    {lv, page} = editor(conn, admin)

    change(lv, fields("FREQ=YEARLY;BYDAY=2TU"))
    assert has_element?(lv, @note)

    lv
    |> form("#page-editor", %{"form" => %{"custom_fields" => fields("FREQ=YEARLY;BYDAY=2TU")}})
    |> render_submit()

    saved = CMS.get_page!(page.id, actor: admin)
    assert saved.custom_fields["crs_repeats"]["rrule"] == "FREQ=YEARLY;BYDAY=2TU"
    assert saved.custom_fields["crs_when"]["start"] == "2026-03-10T09:00:00"
  end
end
