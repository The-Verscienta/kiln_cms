defmodule KilnCMSWeb.CalendarLiveTest do
  @moduledoc """
  The editorial calendar (`/editor/calendar`): plots scheduled publishes,
  embargo ends, go-lives, review-due dates, task due dates and release
  go-lives, each chip linking to its record; the navigation moves the window,
  the view switch changes how it is drawn, and the filters narrow it.

  The projection itself is tested in `KilnCMS.CMS.CalendarTest` — these are the
  assertions that only hold once it is rendered.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Test.AccessibleNames

  @password "password123456"

  defp authed_admin, do: authed_user(:admin)
  defp authed_viewer, do: authed_user(:viewer)

  defp authed_user(role, extra \\ %{}) do
    email = "cal-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp slug, do: "cal-#{System.unique_integer([:positive])}"

  # A fixture date that is always in the future and always mid-month: the 15th
  # of next month. Anchoring on `today + n` instead put the fixture in a
  # different month from the one the calendar rendered on any day within `n`
  # of month end. Callers mount at `calendar_at(soon())` so the rendered month
  # is the anchor's, whatever today is; `+1`/`+2` stay inside it.
  defp soon do
    Date.utc_today() |> Date.beginning_of_month() |> Date.shift(month: 1) |> Date.add(14)
  end

  # `soon/0`'s mirror: the 15th of LAST month — always fully in the past and
  # always mid-month, for fixtures that must sit on a grid where every cell
  # is behind us on every real-clock day (#1357). Kept next to `soon/0` so
  # the mid-month rationale above covers both directions.
  defp recently do
    Date.utc_today() |> Date.beginning_of_month() |> Date.shift(month: -1) |> Date.add(14)
  end

  defp calendar_at(%Date{} = at), do: ~p"/editor/calendar?at=#{Date.to_iso8601(at)}"

  # The calendar's broadcast topic is per-org, and most of this suite writes
  # to the shared default org — mounted there, every concurrent async test's
  # lifecycle write lands another `:calendar_changed` in the LiveView's
  # mailbox, and each one can re-query the grid at a moment the test does not
  # choose. A freshly-seeded org has a topic nothing else publishes on, so the
  # only messages in play are the ones the test itself causes.
  defp quiet_org do
    Ash.Seed.seed!(Organization, %{
      name: "Calendar Quiet",
      slug: "cal-quiet-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  # The distinct revisions the grid's drop lists carry.
  defp drop_revs(html) do
    html
    |> Floki.parse_document!()
    |> Floki.find("ul[data-calendar-drop]")
    |> Floki.attribute("data-rev")
    |> Enum.uniq()
  end

  test "plots publish, unpublish, and went-live events with editor links", %{conn: conn} do
    admin = authed_admin()
    # Keep every fixture inside the *current* month regardless of today's date.
    middle_of_month = DateTime.new!(Date.beginning_of_month(Date.utc_today()), ~T[12:00:00])

    scheduled =
      CMS.create_page!(
        %{
          title: "Launch post #{System.unique_integer([:positive])}",
          slug: slug(),
          scheduled_at: middle_of_month
        },
        actor: admin
      )

    live_page =
      CMS.create_page!(%{title: "Live page #{System.unique_integer([:positive])}", slug: slug()},
        actor: admin
      )

    live_page = CMS.publish_page!(live_page, %{}, actor: admin)

    embargoed =
      CMS.update_page!(live_page, %{unpublish_at: middle_of_month}, actor: admin)

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")

    assert html =~ scheduled.title
    assert html =~ embargoed.title
    # The published page contributes both a went-live and an unpublish chip.
    assert html =~ ~p"/editor/content/page/#{scheduled.id}"
    assert html =~ ~p"/editor/content/page/#{embargoed.id}"
    assert html =~ "Scheduled unpublish"
  end

  test "a month cell's '+N more' links to the week holding that day", %{conn: conn} do
    admin = authed_admin()
    day = soon()

    titles =
      for hour <- 8..12 do
        page =
          CMS.create_page!(
            %{
              title: "Crowded #{hour} #{System.unique_integer([:positive])}",
              slug: slug(),
              scheduled_at: DateTime.new!(day, Time.new!(hour, 0, 0))
            },
            actor: admin
          )

        page.title
      end

    {:ok, lv, _html} = conn |> log_in(admin) |> live(calendar_at(day))

    # Scoped to the day's grid cell: the small-screen list below the grid
    # renders every title, so a page-wide match would find all five.
    cell = "ul[data-calendar-drop='#{Date.to_iso8601(day)}']"
    shown = fn -> Enum.count(titles, &(lv |> element(cell) |> render() =~ &1)) end

    # Five on one day, four chips per month cell: one is hidden.
    assert shown.() == 4

    lv |> element("#{cell} a", "+1 more") |> render_click()

    assert_patch(lv, ~p"/editor/calendar?#{[view: "week", at: Date.to_iso8601(day)]}")

    assert shown.() == 5
    refute has_element?(lv, "#{cell} a", "more")
  end

  test "month navigation moves the window", %{conn: conn} do
    admin = authed_admin()
    this_month = DateTime.new!(Date.beginning_of_month(Date.utc_today()), ~T[12:00:00])

    page =
      CMS.create_page!(
        %{
          title: "Windowed #{System.unique_integer([:positive])}",
          slug: slug(),
          scheduled_at: this_month
        },
        actor: admin
      )

    {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")
    assert html =~ page.title

    next = Date.utc_today() |> Date.beginning_of_month() |> Date.shift(month: 1)

    html =
      lv
      |> element("a[aria-label='Next month']")
      |> render_click()

    assert html =~ Calendar.strftime(next, "%B %Y")
    refute html =~ page.title
  end

  test "dynamic entries appear on the calendar", %{conn: conn} do
    admin = authed_admin()
    this_month = DateTime.new!(Date.beginning_of_month(Date.utc_today()), ~T[12:00:00])

    definition =
      CMS.create_type_definition!(
        %{name: "cal#{System.unique_integer([:positive])}", label: "Cal"},
        actor: admin
      )

    entry =
      KilnCMS.CMS.ContentTypes.create!(
        definition.name,
        %{
          title: "Dyn event #{System.unique_integer([:positive])}",
          slug: slug(),
          scheduled_at: this_month
        },
        actor: admin
      )

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")

    assert html =~ entry.title
    assert html =~ ~p"/editor/content/#{definition.name}/#{entry.id}"
  end

  test "a task's due date shows a chip linking to its content (#501)", %{conn: conn} do
    admin = authed_admin()
    this_month_middle = Date.beginning_of_month(Date.utc_today()) |> Date.add(14)

    page =
      CMS.create_page!(
        %{title: "Task-due page #{System.unique_integer([:positive])}", slug: slug()},
        actor: admin
      )

    CMS.assign_task!(
      %{
        content_type: "page",
        content_id: page.id,
        assignee_id: admin.id,
        due_on: this_month_middle
      },
      actor: admin
    )

    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")

    assert html =~ page.title
    assert html =~ ~p"/editor/content/page/#{page.id}"
    assert html =~ "Task due"
  end

  describe "views" do
    test "the view switch renders week and list, and keeps the anchor", %{conn: conn} do
      admin = authed_admin()
      # Anchor mid-month so a week window around it stays inside the month.
      at = Date.beginning_of_month(Date.utc_today()) |> Date.add(14)

      page =
        CMS.create_page!(
          %{
            title: "Anchored #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: DateTime.new!(at, ~T[09:00:00])
          },
          actor: admin
        )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(calendar_at(at))

      week = lv |> element("a", "Week") |> render_click()
      assert week =~ page.title
      # The week view shows times; the month grid does not.
      assert week =~ "09:00"

      list = lv |> element("a", "List") |> render_click()
      assert list =~ page.title
    end

    test "the week navigation steps seven days, not a month", %{conn: conn} do
      admin = authed_admin()
      at = Date.beginning_of_month(Date.utc_today()) |> Date.add(7)

      page =
        CMS.create_page!(
          %{
            title: "Thisweek #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: DateTime.new!(at, ~T[09:00:00])
          },
          actor: admin
        )

      {:ok, lv, html} =
        conn |> log_in(admin) |> live(~p"/editor/calendar?view=week&at=#{Date.to_iso8601(at)}")

      assert html =~ page.title

      # The control announces itself as a week step, and moving one week forward
      # leaves this week's chip behind.
      moved = lv |> element("a[aria-label='Next week']") |> render_click()
      refute moved =~ page.title
    end

    test "an empty window renders the empty state, not a blank grid", %{conn: conn} do
      admin = authed_admin()
      # Far enough out that no other test's fixture can land in the window.
      far = Date.utc_today() |> Date.shift(year: 3)

      {:ok, _lv, html} =
        conn
        |> log_in(admin)
        |> live(~p"/editor/calendar?view=list&at=#{Date.to_iso8601(far)}")

      assert html =~ "Nothing scheduled in this window"
    end
  end

  describe "lifecycle lanes" do
    test "an overdue record plots a review-due chip carrying its health", %{conn: conn} do
      admin = authed_admin()

      page =
        CMS.create_page!(
          %{
            title: "Stale #{System.unique_integer([:positive])}",
            slug: slug(),
            review_after_days: 5
          },
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)

      # Published 20 days ago on a 5-day cadence: due 15 days ago, so overdue.
      page
      |> Ash.Changeset.for_update(:backdate_published_at, %{
        published_at: DateTime.add(DateTime.utc_now(), -20 * 86_400, :second)
      })
      |> Ash.update!(authorize?: false)

      at = DateTime.utc_now() |> DateTime.add(-15 * 86_400, :second) |> DateTime.to_date()

      {:ok, _lv, html} =
        conn
        |> log_in(admin)
        |> live(~p"/editor/calendar?view=list&at=#{Date.to_iso8601(at)}")

      assert html =~ page.title
      assert html =~ "Overdue"
    end

    test "a flagged expiry reads as expired rather than as an unpublish", %{conn: conn} do
      admin = authed_admin()
      yesterday = DateTime.add(DateTime.utc_now(), -86_400, :second)

      page =
        CMS.create_page!(
          %{
            title: "Notice #{System.unique_integer([:positive])}",
            slug: slug(),
            expiry_action: :flag
          },
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)
      page = CMS.update_page!(page, %{unpublish_at: yesterday}, actor: admin)

      at = DateTime.to_date(yesterday)

      {:ok, _lv, html} =
        conn
        |> log_in(admin)
        |> live(~p"/editor/calendar?view=list&at=#{Date.to_iso8601(at)}")

      assert html =~ page.title
      assert html =~ "Expired"
    end
  end

  describe "filters" do
    test "the health filter narrows the grid and survives in the URL", %{conn: conn} do
      admin = authed_admin()

      this_month =
        DateTime.new!(Date.beginning_of_month(Date.utc_today()) |> Date.add(3), ~T[09:00:00])

      plain =
        CMS.create_page!(
          %{
            title: "Plain #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: this_month
          },
          actor: admin
        )

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")
      assert html =~ plain.title

      filtered =
        lv
        |> form("form[phx-change='filter']", %{"health" => "overdue"})
        |> render_change()

      refute filtered =~ plain.title

      # Query order is the router's, not the caller's — assert the pairs.
      assert_patched(
        lv,
        ~p"/editor/calendar?at=#{Date.to_iso8601(Date.utc_today())}&health=overdue&view=month"
      )
    end

    test "an unknown filter value shows everything rather than nothing", %{conn: conn} do
      admin = authed_admin()

      this_month =
        DateTime.new!(Date.beginning_of_month(Date.utc_today()) |> Date.add(3), ~T[09:00:00])

      page =
        CMS.create_page!(
          %{
            title: "Unfiltered #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: this_month
          },
          actor: admin
        )

      {:ok, _lv, html} =
        conn |> log_in(admin) |> live(~p"/editor/calendar?kind=not_a_lane")

      assert html =~ page.title
    end

    # `type[a]=b` decodes to a map, which reached the projection as a type
    # name and crashed the mount (#2786).
    test "a type filter that is not a string shows everything", %{conn: conn} do
      admin = authed_admin()
      day = soon()

      page =
        CMS.create_page!(
          %{
            title: "Any type #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: DateTime.new!(day, ~T[09:00:00])
          },
          actor: admin
        )

      for query <- ["type[a]=b", "type[]=page"] do
        {:ok, _lv, html} =
          conn
          |> log_in(admin)
          |> live("/editor/calendar?at=#{Date.to_iso8601(day)}&#{query}")

        assert html =~ page.title
      end
    end

    test "each filter is named by its label alone, not its options (#1769)", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_admin()) |> live(~p"/editor/calendar")

      assert AccessibleNames.names(html, "form[phx-change='filter'] select") == [
               "Type",
               "Lane",
               "Health"
             ]

      # A wrapping <label> folds every option's text into the name; the
      # explicit for/id pairing is what keeps it short.
      assert html
             |> LazyHTML.from_document()
             |> LazyHTML.query("form[phx-change='filter'] label select")
             |> Enum.empty?()
    end
  end

  describe "live updates" do
    test "a lifecycle write elsewhere refreshes an open calendar", %{conn: conn} do
      admin = authed_admin()
      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")

      title = "Latecomer #{System.unique_integer([:positive])}"
      refute html =~ title

      # A write that happens outside this LiveView entirely — the broadcast is
      # attached to the action, not to the editor's event handlers.
      CMS.create_page!(
        %{
          title: title,
          slug: slug(),
          scheduled_at:
            DateTime.new!(Date.beginning_of_month(Date.utc_today()) |> Date.add(3), ~T[09:00:00])
        },
        actor: admin
      )

      # The refresh lands one coalescing window after the broadcast, not
      # inline — so poll the render rather than asserting on the next one.
      eventually(lv, title)
    end

    # Release actions and trashing carry `BroadcastCalendar` too (#3442):
    # before, the grid kept a moved release's go-live chip, and a trashed
    # page's, until some unrelated content write happened to re-query it.
    # Quiet orgs, so the only re-query in play is the one the write causes.
    defp scheduled_release(admin, org, at) do
      CMS.create_release!(%{name: "Launch #{System.unique_integer([:positive])}"},
        actor: admin,
        tenant: org
      )
      |> CMS.schedule_release!(%{scheduled_at: at}, actor: admin, tenant: org)
    end

    test "a release rescheduled elsewhere leaves an open calendar", %{conn: conn} do
      admin = authed_admin()
      org = quiet_org()
      day = soon()
      release = scheduled_release(admin, org, DateTime.new!(day, ~T[09:00:00]))

      {:ok, lv, html} = conn |> org_conn(org) |> log_in(admin) |> live(calendar_at(day))
      assert html =~ release.name

      # Two months on: off this month's grid, padding days included.
      CMS.schedule_release!(
        release,
        %{scheduled_at: DateTime.new!(Date.shift(day, month: 2), ~T[09:00:00])},
        actor: admin,
        tenant: org
      )

      eventually(lv, release.name, false)
    end

    test "a release deleted elsewhere leaves an open calendar", %{conn: conn} do
      admin = authed_admin()
      org = quiet_org()
      day = soon()
      release = scheduled_release(admin, org, DateTime.new!(day, ~T[09:00:00]))

      {:ok, lv, html} = conn |> org_conn(org) |> log_in(admin) |> live(calendar_at(day))
      assert html =~ release.name

      # A hard delete: the hook's result is the row as it was read, and its
      # `org_id` must still name the topic the open grid listens on.
      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        KilnCMS.CMS.Changes.BroadcastCalendar.topic(org.id)
      )

      :ok = CMS.destroy_release!(release, actor: admin, tenant: org)

      release_id = release.id
      assert_receive {:calendar_changed, ^release_id}
      eventually(lv, release.name, false)
    end

    test "a page trashed elsewhere leaves an open calendar, and comes back on restore",
         %{conn: conn} do
      admin = authed_admin()
      org = quiet_org()
      day = soon()
      page = scheduled_page(admin, DateTime.new!(day, ~T[09:00:00]), %{}, org)

      {:ok, lv, html} = conn |> org_conn(org) |> log_in(admin) |> live(calendar_at(day))
      assert html =~ page.title

      :ok = CMS.destroy_page!(page, actor: admin, tenant: org)
      eventually(lv, page.title, false)

      # The trashed row, not the held struct: restoring one whose
      # `archived_at` already reads nil would write nothing.
      [trashed] =
        CMS.list_trashed_pages!(actor: admin, tenant: org, query: [filter: [id: page.id]])

      CMS.restore_page!(trashed, actor: admin, tenant: org)
      eventually(lv, page.title)
    end

    # A burst of writes elsewhere (a bulk import, a release going out, a
    # scheduler sweep) queues one `:calendar_changed` per write, and every one
    # asks for the same re-query. The first arms a fixed window; the rest are
    # absorbed by it (#1336). Proven by the `[:kiln_cms, :calendar, :requery]`
    # event `handle_info/2` emits once per re-query, carrying how many
    # messages that re-query answered — not by repo query telemetry, which
    # counts the projection's fan-out (one logical re-query is several
    # physical ones: per content type, plus the type registry, tasks and
    # releases), and not by timing.
    defp burst_calendar(conn) do
      admin = authed_admin()

      # Mid-measurement, another test's `:calendar_changed` would be counted
      # as one of this test's; see `quiet_org/0`.
      org = quiet_org()

      {:ok, lv, _html} = conn |> org_conn(org) |> log_in(admin) |> live(~p"/editor/calendar")

      test_pid = self()
      handler_id = "calendar-coalesce-#{System.unique_integer([:positive])}"

      # `:telemetry.execute/3` runs each handler synchronously, IN THE PROCESS
      # THAT EMITTED THE EVENT. So `self()` inside this handler is whatever
      # CalendarLive just re-queried, and this attachment (VM-wide, since
      # `:telemetry` has no per-test scope) only reports `lv.pid`'s own.
      :telemetry.attach(
        handler_id,
        [:kiln_cms, :calendar, :requery],
        fn _event, %{messages: messages}, _metadata, %{lv_pid: lv_pid, test_pid: test_pid} ->
          if self() == lv_pid, do: send(test_pid, {:calendar_requery, messages})
        end,
        %{lv_pid: lv.pid, test_pid: test_pid}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      lv
    end

    # Collects re-query events until they account for `total` messages. Each
    # wait is for an event that must arrive (a window always closes), so the
    # timeout is a failure budget, not a measurement.
    defp requeries_answering(total, acc \\ []) do
      if Enum.sum(acc) >= total do
        Enum.reverse(acc)
      else
        assert_receive {:calendar_requery, messages},
                       2_000,
                       "a coalescing window opened but never re-queried"

        requeries_answering(total, [messages | acc])
      end
    end

    test "a queued burst of change notifications is coalesced into one re-query",
         %{conn: conn} do
      lv = burst_calendar(conn)

      # `:sys.suspend/1` pauses lv.pid's message loop without blocking
      # `send/2`, so all 20 land before the first is handled — and therefore
      # ahead of the window's timer, which the first one arms.
      :sys.suspend(lv.pid)
      for _ <- 1..20, do: send(lv.pid, {:calendar_changed, Ash.UUID.generate()})
      :sys.resume(lv.pid)

      assert requeries_answering(20) == [20],
             "20 queued :calendar_changed messages were not answered by exactly " <>
               "one re-query"

      # `render/1` is itself a message: once it returns, anything the burst
      # could still have scheduled has run.
      render(lv)
      refute_received {:calendar_requery, _}
    end

    # The case the old `receive ... after 0` drain could not coalesce (#1336),
    # made deterministic: `render/1` between sends means every message is
    # handled before the next is sent — a sequential import whose writes
    # arrive faster than a human notices but slower than a mailbox scan. The
    # drain saw an empty mailbox each time and re-queried per message, 10 for
    # 10 (mutation-verified). A fixed window from the first message bounds
    # the re-queries by elapsed time instead, whatever the scheduler does.
    test "change notifications spread over time still share a window", %{conn: conn} do
      lv = burst_calendar(conn)

      started = System.monotonic_time(:millisecond)

      for _ <- 1..10 do
        send(lv.pid, {:calendar_changed, Ash.UUID.generate()})
        render(lv)
      end

      elapsed = System.monotonic_time(:millisecond) - started
      requeries = requeries_answering(10)

      # Each window opens on a message at or after the previous one closed,
      # so messages spread over `elapsed` ms can open at most this many. On a
      # machine too loaded to send 10 messages inside one window the bound
      # loosens rather than flakes; the regression it guards is one re-query
      # per message.
      bound = div(elapsed, KilnCMSWeb.CalendarLive.requery_window_ms()) + 1

      assert length(requeries) <= bound,
             "10 :calendar_changed messages over #{elapsed}ms ran " <>
               "#{length(requeries)} re-queries (#{inspect(requeries)}), more than " <>
               "the #{bound} window(s) that span allows — handle_info/2 is " <>
               "re-querying per message instead of coalescing"

      assert Enum.sum(requeries) == 10
      render(lv)
      refute_received {:calendar_requery, _}
    end
  end

  describe "reschedule" do
    defp scheduled_page(admin, at, attrs \\ %{}, org \\ nil) do
      CMS.create_page!(
        Map.merge(
          %{
            title: "Movable #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: at
          },
          attrs
        ),
        if(org, do: [actor: admin, tenant: org], else: [actor: admin])
      )
    end

    # Mount the calendar on `at`'s month and prove the fixture is actually on
    # it: every reschedule below depends on that, and the "leaves the record
    # alone" assertions would pass vacuously otherwise.
    defp open_calendar_on(conn, user, %Date{} = at, %{title: title}) do
      {:ok, lv, html} = conn |> log_in(user) |> live(calendar_at(at))

      assert html =~ title
      {:ok, lv, html}
    end

    # A move that fails server-side — including a DB checkout dropped under
    # full-suite contention (#1348) — leaves the record unmoved, and the bare
    # `==` mismatch on the reloaded row says nothing about why. The hook's own
    # response carries the reason as an error flash, so fail with that first.
    defp assert_move_accepted(html) do
      case html |> Floki.parse_document!() |> Floki.find("#flash-error") do
        [] -> :ok
        nodes -> flunk("reschedule was refused: #{nodes |> Floki.text() |> String.trim()}")
      end
    end

    test "moves a scheduled publish to the dropped day, keeping its time", %{conn: conn} do
      admin = authed_admin()
      day = soon()
      at = DateTime.new!(day, ~T[09:30:00])
      page = scheduled_page(admin, at)

      {:ok, lv, _html} = open_calendar_on(conn, admin, day, page)

      target = Date.add(day, 1)

      render_hook(lv, "reschedule", %{
        "id" => page.id,
        "type" => "page",
        "kind" => "publish",
        "date" => Date.to_iso8601(target)
      })
      |> assert_move_accepted()

      reloaded = CMS.get_page!(page.id, actor: admin)
      assert DateTime.to_date(reloaded.scheduled_at) == target
      # The day moved; the time of day did not. Truncated because the column
      # is `utc_datetime_usec` and the fixture's literal carries no microseconds.
      assert reloaded.scheduled_at |> DateTime.to_time() |> Time.truncate(:second) ==
               ~T[09:30:00]
    end

    # `:schedule` is a compare-and-swap (#2745): a go-live claimed after the
    # grid loaded is refused, and said as that, not as the state machine's
    # "Attempted to change state …" text.
    #
    # In a quiet org (#3111): a claimed release has no go-live chip, so any
    # re-query between the claim and the hook (set off, in the default org, by
    # another async test's write) empties the grid of it, and `find_event/3`
    # refuses the hook before the compare-and-swap is ever tried.
    test "a release claimed since the grid loaded is not rescheduled", %{conn: conn} do
      admin = authed_admin()
      org = quiet_org()
      day = soon()
      at = DateTime.new!(day, ~T[09:00:00])

      release =
        CMS.create_release!(%{name: "Claimed launch #{System.unique_integer([:positive])}"},
          actor: admin,
          tenant: org
        )
        |> CMS.schedule_release!(%{scheduled_at: at}, actor: admin, tenant: org)

      {:ok, lv, _html} = open_calendar_on(org_conn(conn, org), admin, day, %{title: release.name})

      # The claim broadcasts `:calendar_changed` (#3442), and the re-query it
      # sets off would drop the chip before the hook is judged, so the hook
      # would be refused by `find_event/3`, not by the compare-and-swap. Its
      # after-commit effects are held back until the hook has run, then let go.
      {{:ok, _}, held} =
        KilnCMS.AfterCommit.capture(fn ->
          CMS.start_release(release, %{}, actor: admin, tenant: org)
        end)

      html =
        render_hook(lv, "reschedule", %{
          "id" => release.id,
          "type" => "release",
          "kind" => "release_scheduled",
          "date" => Date.to_iso8601(Date.add(day, 1))
        })

      assert html =~ "This release changed since you opened it."
      refute html =~ "Attempted to change state"

      claimed = CMS.get_release!(release.id, authorize?: false)
      assert claimed.state == :publishing
      assert claimed.scheduled_at == release.scheduled_at

      # Let go, the claim's own broadcast reaches the grid.
      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        KilnCMS.CMS.Changes.BroadcastCalendar.topic(org.id)
      )

      :ok = KilnCMS.AfterCommit.replay(held)
      release_id = release.id
      assert_receive {:calendar_changed, ^release_id}
      eventually(lv, release.name, false)

      KilnCMS.DataCase.drain_oban()
    end

    test "moves an embargo end, whatever its expiry action", %{conn: conn} do
      admin = authed_admin()
      day = soon()

      page =
        CMS.create_page!(
          %{
            title: "Embargo #{System.unique_integer([:positive])}",
            slug: slug(),
            expiry_action: :archive
          },
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)

      page =
        CMS.update_page!(page, %{unpublish_at: DateTime.new!(day, ~T[17:00:00])}, actor: admin)

      {:ok, lv, _html} = open_calendar_on(conn, admin, day, page)

      target = Date.add(day, 2)

      render_hook(lv, "reschedule", %{
        "id" => page.id,
        "type" => "page",
        "kind" => "archive",
        "date" => Date.to_iso8601(target)
      })
      |> assert_move_accepted()

      assert DateTime.to_date(CMS.get_page!(page.id, actor: admin).unpublish_at) == target
    end

    # A live page's unpublish date is an unpublish (#2134): an editor on a site
    # where only admins publish is refused, in words, and nothing moves.
    test "refuses an editor moving a live page's unpublish date while publishing needs an admin",
         %{conn: conn} do
      admin = authed_admin()
      editor = authed_user(:editor)
      day = soon()
      at = DateTime.new!(day, ~T[17:00:00])

      page =
        %{title: "Embargo #{System.unique_integer([:positive])}", slug: slug()}
        |> CMS.create_page!(actor: admin)
        |> CMS.publish_page!(%{}, actor: admin)
        |> CMS.update_page!(%{unpublish_at: at}, actor: admin)

      {:ok, lv, _html} = open_calendar_on(conn, editor, day, page)

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "unpublish",
          "date" => Date.to_iso8601(Date.add(day, 2))
        })

      assert html =~ "Only an admin can move the unpublish date of a live page on this site."
      refute html =~ "Forbidden"
      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).unpublish_at, at) == :eq
    end

    # The admin sentence is for the editor the publish switch refused (#2473).
    # An editor scoped away from the type would not be helped by an admin's
    # say-so on publishing; they are told what actually stops them.
    test "tells an editor scoped away from the type so, not that an admin moves dates",
         %{conn: conn} do
      admin = authed_admin()

      {:ok, _} =
        KilnCMS.CMS.EditorialSettings.save(%{editors_can_publish: true},
          actor: admin,
          tenant: KilnCMS.Accounts.default_org_id()
        )

      editor = authed_user(:editor, %{editable_types: ["post"]})
      day = soon()
      at = DateTime.new!(day, ~T[09:30:00])
      page = scheduled_page(admin, at)

      {:ok, lv, _html} = open_calendar_on(conn, editor, day, page)

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.add(day, 2))
        })

      assert html =~ "You can&#39;t edit this content type."
      refute html =~ "Only an admin"
      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
    end

    # A record that left the actor's reach after the window loaded is gone from
    # their view: the refused read is not a refused publish (#2473).
    #
    # In a quiet org (#3111), so the chip is still in the window when the hook
    # arrives: a re-query in between would refuse the move in `find_event/3`,
    # in the same words, and the fetch this test is about would never run.
    test "says an item trashed since the window loaded is gone, not that an admin moves it",
         %{conn: conn} do
      admin = authed_admin()
      editor = authed_user(:editor)
      org = quiet_org()

      # `User.role` is a tier on the default org only; anywhere else it takes
      # a membership.
      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: editor.id,
        organization_id: org.id,
        role: :editor
      })

      day = soon()
      at = DateTime.new!(day, ~T[09:30:00])
      page = scheduled_page(admin, at, %{}, org)

      {:ok, lv, _html} = open_calendar_on(org_conn(conn, org), editor, day, page)

      CMS.destroy_page!(page, actor: admin, tenant: org)

      # What the calendar's fetch now gets back: the read filters the row out.
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}} =
               KilnCMS.CMS.ContentTypes.get_record("page", page.id,
                 actor: editor,
                 tenant: org.id
               )

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.add(day, 2))
        })

      assert html =~ "That item is no longer on the calendar — reload to see why."
      refute html =~ "Only an admin"
    end

    test "refuses a move into the past and leaves the record alone", %{conn: conn} do
      admin = authed_admin()
      # An overdue chip on last month's grid, dragged one day further back.
      # Anchoring on the real clock instead (a chip today, dropped onto
      # yesterday) had a month-boundary edge: on the 1st, "yesterday" is not
      # a cell of the mounted month at all (#1357). Here every day of the
      # mounted month is behind us on every real-clock day, and the arrow-key
      # reschedule path makes a backwards move off any cell a real input.
      day = recently()
      at = DateTime.new!(day, ~T[23:59:59])
      page = scheduled_page(admin, at)

      {:ok, lv, _html} = open_calendar_on(conn, admin, day, page)

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.add(day, -1))
        })

      assert html =~ "Can&#39;t reschedule into the past" or
               html =~ "Can't reschedule into the past"

      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
    end

    # SortableJS has already moved the chip in the browser when the server
    # refuses. Re-reading an unchanged window renders nothing new, so LiveView
    # sent no patch and the chip stayed on the refused day (#2786). The drop
    # lists carry a revision a refusal bumps, which re-renders every one of
    # them from the server's state.
    test "a refused move re-renders the drop lists, so the chip goes back", %{conn: conn} do
      admin = authed_admin()
      day = recently()
      page = scheduled_page(admin, DateTime.new!(day, ~T[23:59:59]))

      {:ok, lv, html} = open_calendar_on(conn, admin, day, page)
      assert drop_revs(html) == ["0"]

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.add(day, -1))
        })

      assert html =~ "reschedule into the past"
      assert drop_revs(html) == ["1"]
    end

    test "refuses a drop onto today once the chip's time of day has passed", %{conn: conn} do
      admin = authed_admin()
      # A drop keeps the chip's time of day, so "today" is only in the future
      # until that time comes round. Midnight is always behind us — and a
      # midnight chip on the 15th of *next* month is always itself in the
      # future, unlike the old end-of-current-month fixture, which was born
      # already-past on the last day of a month and proved the refusal for
      # the wrong reason (#1357). Today may or may not be a cell of the
      # mounted month's grid depending on the real-clock day, and either way
      # this is the past refusal: it is asked before the off-grid one
      # (#1384), which the test below this one pins on purpose.
      day = soon()
      at = DateTime.new!(day, ~T[00:00:00])
      page = scheduled_page(admin, at)

      {:ok, lv, _html} = open_calendar_on(conn, admin, day, page)

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.utc_today())
        })

      assert html =~ "Can&#39;t reschedule into the past" or
               html =~ "Can't reschedule into the past"

      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
    end

    test "a chip dated today — even 23:59:59 tonight — is on the grid", %{conn: conn} do
      admin = authed_admin()
      # The #1357 rewrites moved every other fixture off today's cell, so
      # this is the one assertion that the remainder of *today* is never
      # excluded from the window (say, by a now-anchored clamp). `day` is
      # captured once and anchors both the fixture and the `?at=` mount, so
      # a midnight roll between them cannot split chip and grid.
      day = Date.utc_today()
      at = DateTime.new!(day, ~T[23:59:59])
      page = scheduled_page(admin, at)

      # `open_calendar_on` asserts the chip's title rendered on that month.
      {:ok, _lv, _html} = open_calendar_on(conn, admin, day, page)
    end

    test "refuses to drag a lane that offers no handle, without crashing", %{conn: conn} do
      admin = authed_admin()
      # `published` is on the calendar but is history, not a plan — the chip
      # has no drag handle. The payload names its own kind, so a hand-pushed
      # event must be refused server-side rather than reach a `case` with no
      # clause for it.
      page = CMS.create_page!(%{title: "Live #{slug()}", slug: slug()}, actor: admin)
      page = CMS.publish_page!(page, %{}, actor: admin)

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/calendar")
      assert html =~ page.title

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "published",
          "date" => Date.to_iso8601(soon())
        })

      assert html =~ "can&#39;t be moved by dragging" or html =~ "can't be moved by dragging"

      assert DateTime.compare(
               CMS.get_page!(page.id, actor: admin).published_at,
               page.published_at
             ) ==
               :eq
    end

    test "refuses an event that is not in the rendered window", %{conn: conn} do
      admin = authed_admin()
      day = soon()
      # Scheduled far outside the rendered month, so the calendar never loaded it.
      far = DateTime.new!(Date.shift(day, year: 2), ~T[09:00:00])
      page = scheduled_page(admin, far)

      {:ok, lv, html} = conn |> log_in(admin) |> live(calendar_at(day))
      refute html =~ page.title

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(day)
        })

      assert html =~ "no longer on the calendar"
      # The window lookup is the authorization boundary, so nothing moved.
      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, far) == :eq
    end

    test "the month grid's padding days are part of the window", %{conn: conn} do
      admin = authed_admin()
      # The month view pads out to full weeks, and every padding cell is a drop
      # target. Anchor on a month whose grid runs past its own last day.
      day = month_with_trailing_padding()
      padding = day |> Date.end_of_month() |> Date.end_of_week()
      assert padding.month != day.month

      already_there = scheduled_page(admin, DateTime.new!(padding, ~T[09:00:00]))
      movable = scheduled_page(admin, DateTime.new!(day, ~T[09:00:00]))

      {:ok, lv, html} = conn |> log_in(admin) |> live(calendar_at(day))
      # Something scheduled on a padding day draws a chip like any other day.
      assert html =~ already_there.title

      moved =
        render_hook(lv, "reschedule", %{
          "id" => movable.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(padding)
        })

      assert DateTime.to_date(CMS.get_page!(movable.id, actor: admin).scheduled_at) == padding
      # And a chip dropped there does not vanish from the grid it was dropped on.
      assert moved =~ movable.title
    end

    # Some months fill their weeks exactly (February 2027 starts on a Monday
    # and ends on a Sunday); walk forward from the anchor until one does not.
    defp month_with_trailing_padding do
      Stream.iterate(soon(), &Date.shift(&1, month: 1))
      |> Enum.find(fn day -> Date.end_of_week(Date.end_of_month(day)).month != day.month end)
    end

    # --- off the rendered grid (#1384) ----------------------------------------

    # A month far enough out that the week either side of its grid is still in
    # the future. `soon/0` alone is not far enough for these: the grid of *next*
    # month can start in this one, so a backwards nudge off it lands behind
    # today on the last days of a month — and `refuse_past/1` is asked first, so
    # the test would pass on the wrong refusal.
    defp far_month, do: Date.shift(soon(), month: 2)

    # The first such month whose grid has the shape a given edge needs.
    defp far_month(shaped?) do
      far_month() |> Stream.iterate(&Date.shift(&1, month: 1)) |> Enum.find(shaped?)
    end

    defp week_calendar_at(%Date{} = at),
      do: ~p"/editor/calendar?view=week&at=#{Date.to_iso8601(at)}"

    # One off-grid nudge, end to end: a future chip on `from`, the calendar
    # mounted at `path`, and the target `to` that an arrow key would compute
    # pushed the way the hook pushes it.
    #
    # Three assertions, because the bug was that the write *succeeded*: the
    # record is untouched, the refusal says why, and the chip is still drawn on
    # the grid it was nudged from — which is the part a "Moved …" announcement
    # and a vanished chip got wrong.
    defp assert_refuses_off_grid(conn, admin, path, %Date{} = from, %Date{} = to) do
      at = DateTime.new!(from, ~T[09:00:00])
      page = scheduled_page(admin, at)

      {:ok, lv, html} = conn |> log_in(admin) |> live(path)
      assert html =~ page.title

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(to)
        })

      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
      assert html =~ "That day is not on this calendar"
      assert html =~ page.title
    end

    test "refuses ArrowDown off the last row of a month ending on a Sunday", %{conn: conn} do
      admin = authed_admin()
      # The case #1332 named: no trailing padding row, so the grid stops at the
      # month's own last day and a week forward from it is off the grid.
      day = far_month(&(Date.day_of_week(Date.end_of_month(&1)) == 7))
      last = Date.end_of_month(day)
      assert Date.end_of_week(last) == last

      assert_refuses_off_grid(conn, admin, calendar_at(day), last, Date.add(last, 7))
    end

    test "refuses ArrowUp off the first row of a month starting on a Monday", %{conn: conn} do
      admin = authed_admin()
      # The mirror: no leading padding row, so a week back from the first row
      # is off the top of the grid.
      day = far_month(&(Date.day_of_week(Date.beginning_of_month(&1)) == 1))
      first = Date.beginning_of_month(day)
      assert Date.beginning_of_week(first) == first

      assert_refuses_off_grid(conn, admin, calendar_at(day), first, Date.add(first, -7))
    end

    test "refuses ArrowLeft off the grid's first cell", %{conn: conn} do
      admin = authed_admin()
      day = far_month()
      # The first cell, padding or not — padding days are themselves on the
      # grid, so the chip renders there and only the target is outside.
      first = day |> Date.beginning_of_month() |> Date.beginning_of_week()

      assert_refuses_off_grid(conn, admin, calendar_at(day), first, Date.add(first, -1))
    end

    test "refuses ArrowRight off the grid's last cell", %{conn: conn} do
      admin = authed_admin()
      day = far_month()
      last = day |> Date.end_of_month() |> Date.end_of_week()

      assert_refuses_off_grid(conn, admin, calendar_at(day), last, Date.add(last, 1))
    end

    test "refuses ArrowDown in week view, whose grid is a single row", %{conn: conn} do
      admin = authed_admin()
      day = far_month()

      assert_refuses_off_grid(conn, admin, week_calendar_at(day), day, Date.add(day, 7))
    end

    test "refuses ArrowUp in week view, whose grid is a single row", %{conn: conn} do
      admin = authed_admin()
      day = far_month()

      assert_refuses_off_grid(conn, admin, week_calendar_at(day), day, Date.add(day, -7))
    end

    test "refuses ArrowRight off the end of the week view's row", %{conn: conn} do
      admin = authed_admin()
      day = far_month()
      sunday = day |> Date.beginning_of_week() |> Date.add(6)

      assert_refuses_off_grid(conn, admin, week_calendar_at(day), sunday, Date.add(sunday, 1))
    end

    test "refuses ArrowLeft off the start of the week view's row", %{conn: conn} do
      admin = authed_admin()
      day = far_month()
      monday = Date.beginning_of_week(day)

      assert_refuses_off_grid(conn, admin, week_calendar_at(day), monday, Date.add(monday, -1))
    end

    test "a nudge within the week view's own row still moves", %{conn: conn} do
      admin = authed_admin()
      # The other side of the four refusals above: week view queries a
      # seven-day window, and a check that judged it against the month's grid —
      # or simply refused everything — would pass every one of them.
      day = far_month()
      monday = Date.beginning_of_week(day)
      at = DateTime.new!(monday, ~T[09:00:00])
      page = scheduled_page(admin, at)

      {:ok, lv, html} = conn |> log_in(admin) |> live(week_calendar_at(day))
      assert html =~ page.title

      target = Date.add(monday, 1)

      render_hook(lv, "reschedule", %{
        "id" => page.id,
        "type" => "page",
        "kind" => "publish",
        "date" => Date.to_iso8601(target)
      })
      |> assert_move_accepted()

      assert DateTime.to_date(CMS.get_page!(page.id, actor: admin).scheduled_at) == target
    end

    test "a nudge that is both into the past and off the grid names the past", %{conn: conn} do
      admin = authed_admin()
      # Last month's grid: every cell of it is behind us, so the day before its
      # first cell is refused twice over. Which message the editor reads is
      # decided by the order the two checks are asked in, and "into the past" is
      # the more useful half of the answer — a fixed order, not an accident.
      day = recently()
      at = DateTime.new!(day, ~T[09:00:00])
      page = scheduled_page(admin, at)

      {:ok, lv, _html} = open_calendar_on(conn, admin, day, page)

      before_grid =
        day |> Date.beginning_of_month() |> Date.beginning_of_week() |> Date.add(-1)

      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(before_grid)
        })

      assert html =~ "Can&#39;t reschedule into the past" or
               html =~ "Can't reschedule into the past"

      refute html =~ "That day is not on this calendar"
      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
    end

    test "a viewer never reaches the calendar at all", %{conn: conn} do
      # The route lives in the `:editor_routes` live session, so the boundary
      # for a viewer is the mount, not the event handler — there is no forged
      # payload to test, because there is no socket to send one on. Mounted at
      # the bare URL every nav link uses: the hook halts before any param is read.
      assert {:error, {:redirect, _}} =
               conn |> log_in(authed_viewer()) |> live(~p"/editor/calendar")
    end

    test "an editor scoped to other types cannot move what they cannot edit", %{conn: conn} do
      admin = authed_admin()
      day = soon()
      at = DateTime.new!(day, ~T[09:00:00])
      page = scheduled_page(admin, at)

      # Granular RBAC (#332): this editor may author posts, not pages. The page
      # is still *readable*, so it is on their calendar and the window lookup
      # succeeds — the refusal has to come from the write's own policy.
      scoped =
        authed_user(:editor, %{editable_types: ["post"]})

      {:ok, lv, _html} = open_calendar_on(conn, scoped, day, page)

      render_hook(lv, "reschedule", %{
        "id" => page.id,
        "type" => "page",
        "kind" => "publish",
        "date" => Date.to_iso8601(Date.add(day, 1))
      })

      assert DateTime.compare(CMS.get_page!(page.id, actor: admin).scheduled_at, at) == :eq
    end

    test "announces the move for a screen reader", %{conn: conn} do
      admin = authed_admin()
      day = soon()
      page = scheduled_page(admin, DateTime.new!(day, ~T[09:00:00]))

      {:ok, lv, html} = open_calendar_on(conn, admin, day, page)
      # The live region exists before anything happens — one inserted later is
      # not reliably announced.
      assert html =~ ~s(aria-live="polite")

      moved =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "publish",
          "date" => Date.to_iso8601(Date.add(day, 1))
        })

      assert_move_accepted(moved)
      assert moved =~ "Moved"
    end
  end

  # The drag handle is offered only to someone who may move that date (#2894,
  # #2474 item 1): a content chip to an admin or an editor who may publish and
  # edit the type, a release go-live to an admin. The drop is still refused by
  # policy ("reschedule" above); this is what the chip offers in the first place.
  describe "who is offered the drag handle" do
    defp chip(id, kind), do: ~s{li[data-event-id="#{id}"][data-event-kind="#{kind}"]}

    defp set_editors_can_publish!(value) do
      {:ok, _} =
        KilnCMS.CMS.EditorialSettings.save(%{editors_can_publish: value},
          actor: authed_admin(),
          tenant: KilnCMS.Accounts.default_org_id()
        )
    end

    # A scheduled draft (publish chip) and a live page with an unpublish date
    # (unpublish chip), both on `day`.
    defp publish_and_unpublish_chips(day) do
      admin = authed_admin()

      scheduled =
        CMS.create_page!(
          %{
            title: "Handle publish #{System.unique_integer([:positive])}",
            slug: slug(),
            scheduled_at: DateTime.new!(day, ~T[09:00:00])
          },
          actor: admin
        )

      live =
        %{title: "Handle unpublish #{System.unique_integer([:positive])}", slug: slug()}
        |> CMS.create_page!(actor: admin)
        |> CMS.publish_page!(%{}, actor: admin)
        |> CMS.update_page!(%{unpublish_at: DateTime.new!(day, ~T[17:00:00])}, actor: admin)

      {scheduled, live}
    end

    defp assert_offered(lv, selector) do
      assert has_element?(lv, selector <> "[data-reschedulable]")
      link = lv |> element(selector <> " a") |> render()
      assert link =~ "cursor-grab"
      assert link =~ "arrow keys move it"
    end

    defp refute_offered(lv, selector) do
      assert has_element?(lv, selector)
      refute has_element?(lv, selector <> "[data-reschedulable]")
      link = lv |> element(selector <> " a") |> render()
      refute link =~ "cursor-grab"
      refute link =~ "arrow keys move it"
    end

    test "an editor who may not publish gets no handle on publish or unpublish chips",
         %{conn: conn} do
      set_editors_can_publish!(false)
      day = soon()
      {scheduled, live} = publish_and_unpublish_chips(day)

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(calendar_at(day))

      refute_offered(lv, chip(scheduled.id, "publish"))
      refute_offered(lv, chip(live.id, "unpublish"))
    end

    test "an editor who may publish gets the handle on both", %{conn: conn} do
      set_editors_can_publish!(true)
      day = soon()
      {scheduled, live} = publish_and_unpublish_chips(day)

      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(calendar_at(day))

      assert_offered(lv, chip(scheduled.id, "publish"))
      assert_offered(lv, chip(live.id, "unpublish"))
    end

    test "an editor who may publish gets no handle on a type outside their editable types",
         %{conn: conn} do
      set_editors_can_publish!(true)
      day = soon()
      {scheduled, live} = publish_and_unpublish_chips(day)

      editor = authed_user(:editor, %{editable_types: ["post"]})
      {:ok, lv, _html} = conn |> log_in(editor) |> live(calendar_at(day))

      refute_offered(lv, chip(scheduled.id, "publish"))
      refute_offered(lv, chip(live.id, "unpublish"))
    end

    test "an admin gets the handle whatever the switch says", %{conn: conn} do
      set_editors_can_publish!(false)
      day = soon()
      {scheduled, live} = publish_and_unpublish_chips(day)

      {:ok, lv, _html} = conn |> log_in(authed_admin()) |> live(calendar_at(day))

      assert_offered(lv, chip(scheduled.id, "publish"))
      assert_offered(lv, chip(live.id, "unpublish"))
    end

    test "a release go-live is draggable for an admin only", %{conn: conn} do
      set_editors_can_publish!(true)
      admin = authed_admin()
      day = soon()

      release =
        CMS.create_release!(%{name: "Handle release #{System.unique_integer([:positive])}"},
          actor: admin
        )
        |> CMS.schedule_release!(%{scheduled_at: DateTime.new!(day, ~T[09:00:00])},
          actor: admin
        )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(calendar_at(day))
      assert_offered(lv, chip(release.id, "release_scheduled"))

      {:ok, lv, _html} =
        build_conn() |> log_in(authed_user(:editor)) |> live(calendar_at(day))

      refute_offered(lv, chip(release.id, "release_scheduled"))
    end
  end

  describe "mark reviewed from the calendar" do
    test "an overdue chip attests, and the chip stops asking", %{conn: conn} do
      admin = authed_admin()

      page =
        CMS.create_page!(
          %{
            title: "Stale #{System.unique_integer([:positive])}",
            slug: slug(),
            review_after_days: 5
          },
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)

      page
      |> Ash.Changeset.for_update(:backdate_published_at, %{
        published_at: DateTime.add(DateTime.utc_now(), -20 * 86_400, :second)
      })
      |> Ash.update!(authorize?: false)

      # due_at is 15 days back, so anchor the list window there.
      at = Date.add(Date.utc_today(), -15)

      {:ok, lv, html} =
        conn |> log_in(admin) |> live(~p"/editor/calendar?view=list&at=#{Date.to_iso8601(at)}")

      assert html =~ "Mark reviewed"

      after_click =
        lv
        |> element("button[phx-value-id='#{page.id}'][phx-click='mark_reviewed']")
        |> render_click()

      assert CMS.get_page!(page.id, actor: admin).last_reviewed_at
      # The clock reset, so the review-due chip has moved out of this window
      # entirely — and with it the button.
      refute after_click =~ "Mark reviewed"
    end
  end

  # #1822: lanes and health were filters an author had to guess at.
  describe "help tips" do
    test "the Lane and Health filters each explain themselves", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/calendar")

      for {id, label, says} <- [
            {"calendar-lanes-help", "About lanes", "Each lane is one kind of date"},
            {"calendar-health-help", "About health", "still needs a check"}
          ] do
        assert has_element?(
                 lv,
                 ~s(button##{id}-button[type="button"][popovertarget="#{id}"][aria-label="#{label}"])
               )

        assert has_element?(lv, ~s(##{id}[popover][role="dialog"]), says)
        assert has_element?(lv, ~s(##{id} a[href*="content-lifecycles.md#"][rel="noopener"]))
      end

      # Beside the label, not inside it: the select keeps its one-word name.
      refute has_element?(lv, "label[for=calendar-filter-kind] button")
      refute has_element?(lv, "label[for=calendar-filter-health] button")
    end

    # #1839: a swatch and two words never said what a lane means — least of
    # all the Proposed lane, which publishes nothing on its own.
    test "the colour key explains every lane and the health pills", %{conn: conn} do
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(~p"/editor/calendar")

      assert has_element?(
               lv,
               ~s(button#calendar-legend-help-button[popovertarget="calendar-legend-help"][aria-label="What the colours mean"])
             )

      panel = ~s(#calendar-legend-help[popover][role="dialog"])

      for says <- [
            "Proposed publish",
            "Nothing is published until an admin confirms it",
            "Release failed",
            "Health pills",
            "Its review date has arrived"
          ] do
        assert has_element?(lv, panel, says)
      end
    end
  end

  describe "new content on a day (#1812)" do
    defp new_button(%Date{} = day),
      do: ~s{button[phx-click="new_on_day"][phx-value-date="#{Date.to_iso8601(day)}"]}

    defp allow_editors_to_publish! do
      {:ok, _} =
        KilnCMS.CMS.EditorialSettings.save(%{editors_can_publish: true},
          actor: authed_admin(),
          tenant: KilnCMS.Accounts.default_org_id()
        )
    end

    test "a future day's + opens a picker of types; choosing one opens a new document scheduled for that day",
         %{conn: conn} do
      day = soon()
      {:ok, lv, _html} = conn |> log_in(authed_admin()) |> live(calendar_at(day))

      button = element(lv, new_button(day))
      assert render(button) =~ ~s{aria-label="New content on #{Calendar.strftime(day, "%-d %B")}"}
      refute has_element?(lv, "#calendar-new-dialog")

      html = render_click(button)

      assert has_element?(lv, ~s{#calendar-new-dialog[role="dialog"]})
      assert html =~ "New on #{Calendar.strftime(day, "%-d %B")}"

      expected = "/editor/content/page/new?scheduled_at=#{Date.to_iso8601(day)}T09%3A00%3A00Z"

      assert {:error, {:live_redirect, %{to: ^expected}}} =
               lv |> element("#calendar-new-dialog a", "Page") |> render_click()
    end

    test "the picker lists every type the admin may author, and closes", %{conn: conn} do
      day = soon()
      {:ok, lv, _html} = conn |> log_in(authed_admin()) |> live(calendar_at(day))

      lv |> element(new_button(day)) |> render_click()

      assert has_element?(lv, "#calendar-new-dialog a", "Page")
      assert has_element?(lv, "#calendar-new-dialog a", "Post")

      render_click(lv, "close_new_on_day", %{})
      refute has_element?(lv, "#calendar-new-dialog")
    end

    test "an empty month still shows its grid so a day can be started on", %{conn: conn} do
      # Far enough out that nothing another test seeded lands on it.
      day = Date.shift(soon(), month: 7)
      {:ok, lv, html} = conn |> log_in(authed_admin()) |> live(calendar_at(day))

      assert html =~ "Nothing scheduled in this window"
      assert has_element?(lv, new_button(day))
    end

    test "past days offer no +, and a forged click on one is refused", %{conn: conn} do
      day = recently()
      {:ok, lv, _html} = conn |> log_in(authed_admin()) |> live(calendar_at(day))

      refute has_element?(lv, new_button(day))
      refute has_element?(lv, new_button(Date.add(Date.utc_today(), -1)))

      html = render_click(lv, "new_on_day", %{"date" => Date.to_iso8601(day)})
      assert html =~ "That day has passed"
      refute has_element?(lv, "#calendar-new-dialog")

      html = render_click(lv, "new_on_day", %{"date" => "not-a-date"})
      refute has_element?(lv, "#calendar-new-dialog")
      assert html =~ "not a date"
    end

    test "chips keep linking to their record, not to the picker", %{conn: conn} do
      admin = authed_admin()
      day = soon()

      page =
        CMS.create_page!(
          %{title: "Chip #{System.unique_integer([:positive])}", slug: slug()},
          actor: admin
        )

      CMS.update_page!(page, %{scheduled_at: DateTime.new!(day, ~T[10:00:00])}, actor: admin)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(calendar_at(day))

      assert {:error, {:live_redirect, %{to: to}}} =
               lv |> element(~s{li[data-event-id="#{page.id}"] a}) |> render_click()

      assert to == ~p"/editor/content/page/#{page.id}"
    end

    test "an editor who may not set a publish date gets a + that proposes the date",
         %{conn: conn} do
      day = soon()
      {:ok, lv, _html} = conn |> log_in(authed_user(:editor)) |> live(calendar_at(day))

      html = lv |> element(new_button(day)) |> render_click()

      # Same link as an admin's: the editor decides what the date becomes.
      assert html =~ "proposed as its publish date"
      expected = "/editor/content/page/new?scheduled_at=#{Date.to_iso8601(day)}T09%3A00%3A00Z"

      assert {:error, {:live_redirect, %{to: ^expected}}} =
               lv |> element("#calendar-new-dialog a", "Page") |> render_click()
    end

    test "a proposed date is its own outlined lane, labelled, and not draggable",
         %{conn: conn} do
      admin = authed_admin()
      day = soon()

      page =
        CMS.create_page!(
          %{
            title: "Proposal #{System.unique_integer([:positive])}",
            slug: slug(),
            proposed_publish_at: DateTime.new!(day, ~T[09:00:00])
          },
          actor: authed_user(:editor)
        )

      {:ok, lv, html} = conn |> log_in(admin) |> live(calendar_at(day))

      chip = ~s{li[data-event-id="#{page.id}"][data-event-kind="proposed"]}
      assert has_element?(lv, chip)
      # Not offered a drag handle, and the visible text says what it is.
      refute has_element?(lv, chip <> "[data-reschedulable]")
      assert lv |> element(chip) |> render() =~ "Proposed:"
      assert lv |> element(chip <> " a") |> render() =~ "border-dashed"
      # The legend names the lane.
      assert html =~ "Proposed publish"

      # A forged move is refused like any undraggable lane, and nothing moves.
      html =
        render_hook(lv, "reschedule", %{
          "id" => page.id,
          "type" => "page",
          "kind" => "proposed",
          "date" => Date.to_iso8601(Date.add(day, 1))
        })

      assert html =~ "be moved by dragging"
      reloaded = KilnCMS.CMS.ContentTypes.get_record!("page", page.id, actor: admin)
      assert DateTime.to_date(reloaded.proposed_publish_at) == day
      assert reloaded.scheduled_at == nil
    end

    test "an editor on a site that lets editors publish is offered only the types they author",
         %{conn: conn} do
      allow_editors_to_publish!()
      day = soon()
      post_only = authed_user(:editor, %{editable_types: ["post"]})

      {:ok, lv, _html} = conn |> log_in(post_only) |> live(calendar_at(day))

      lv |> element(new_button(day)) |> render_click()

      assert has_element?(lv, "#calendar-new-dialog a", "Post")
      refute has_element?(lv, "#calendar-new-dialog a", "Page")
    end
  end
end
