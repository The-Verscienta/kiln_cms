defmodule KilnCMSWeb.SpecialDateDialogTest do
  @moduledoc """
  Adding one special date to many locations: to the rows of the record open in
  the content editor, and to the records ticked in the content list.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import KilnCMS.Test.FailingReads, only: [error_reads: 3]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.WorkingCopy

  @password "password123456"
  @week %{"mon_opens" => "09:00", "mon_closes" => "17:00"}
  @christmas %{"date" => "2026-12-25", "closed" => true, "note" => "Christmas Day"}

  defp authed_user(role, extra \\ %{}) do
    email = "sdd-#{System.unique_integer([:positive])}@example.com"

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

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp open(conn, user, path) do
    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      |> live(path)

    lv
  end

  defp field!(admin, attrs) do
    attrs = Map.put_new(attrs, :label, String.capitalize(attrs.name))
    CMS.create_field_definition!(attrs, actor: admin)
  end

  defp page!(admin, title, rows) do
    CMS.create_page!(
      %{
        title: title,
        slug: "sdd-#{System.unique_integer([:positive])}",
        custom_fields: %{"sdd_places" => rows}
      },
      actor: admin
    )
  end

  defp click(lv, selector), do: lv |> element(selector) |> render_click()

  defp preview(lv, params),
    do: lv |> form("#special-date-form", %{"special_date" => params}) |> render_submit()

  # Both steps, when there is anything to change.
  defp add(lv, params) do
    preview(lv, params)
    if has_element?(lv, "#special-date-apply"), do: click(lv, "#special-date-apply")
  end

  # "Paste opening hours" in the location at `index`.
  defp paste(lv, index, text) do
    id = "custom-field-sdd_places-#{index}-hours-paste"
    unless has_element?(lv, "##{id}-text"), do: click(lv, "##{id}-toggle")

    lv |> element("##{id}-text") |> render_change(%{"_kiln_hours_paste" => %{id => text}})
    click(lv, "##{id}-fill")
    # The filling is asked of the editor, whose answer is the next render.
    render(lv)
  end

  defp stored(page, admin), do: CMS.get_page!(page.id, actor: admin)

  setup do
    admin = authed_user(:admin)

    group =
      field!(admin, %{
        content_type: :page,
        name: "sdd_places",
        label: "Locations",
        field_type: :group,
        multiple: true
      })

    field!(admin, %{group_of_id: group.id, name: "city", field_type: :string, position: 0})
    field!(admin, %{group_of_id: group.id, name: "hours", field_type: :business_hours})

    page =
      page!(admin, "Shops", [
        %{"city" => "Leeds", "hours" => @week},
        %{"city" => "York", "hours" => @week},
        %{
          "city" => "Hull",
          "hours" => Map.put(@week, "special", [%{@christmas | "note" => "Ours"}])
        },
        %{"city" => "Ripon"}
      ])

    %{admin: admin, page: page}
  end

  describe "in the content editor" do
    setup ctx do
      %{lv: open(ctx.conn, ctx.admin, ~p"/editor/content/page/#{ctx.page.id}")}
    end

    test "adds the date to the ticked rows, says what it skipped, and saves with the page", ctx do
      click(ctx.lv, "#special-date-open")
      assert has_element?(ctx.lv, "#special-date-places", "Locations: Leeds")
      assert has_element?(ctx.lv, "#special-date-place-3[disabled]")

      add(ctx.lv, %{
        "date" => "2026-12-25",
        "note" => "Christmas Day",
        "places" => %{"sdd_places/1/hours" => "false"}
      })

      report = ctx.lv |> element("#special-date") |> render()
      assert report =~ "1 location changed."
      assert report =~ "1 location skipped."
      assert report =~ "Skipped: already has this date"
      refute has_element?(ctx.lv, "#special-date-report", "York")

      # An edit of the form: nothing is stored before the save.
      assert stored(ctx.page, ctx.admin).custom_fields == ctx.page.custom_fields
      click(ctx.lv, "#special-date-report ~ div button[phx-click=special_date_close]")
      refute has_element?(ctx.lv, "#special-date")
      ctx.lv |> form("#page-editor") |> render_submit()

      assert [leeds, york, hull, ripon] = stored(ctx.page, ctx.admin).custom_fields["sdd_places"]
      assert leeds["hours"]["special"] == [@christmas]
      assert york["hours"] == @week
      assert [%{"note" => "Ours"}] = hull["hours"]["special"]
      refute Map.has_key?(ripon, "hours")
    end

    test "replaces an entry when asked, with hours and a break of its own", ctx do
      click(ctx.lv, "#special-date-open")

      ctx.lv
      |> form("#special-date-form", %{"special_date" => %{"closed" => "false"}})
      |> render_change()

      click(ctx.lv, "#special-date-add-break")

      add(ctx.lv, %{
        "date" => "2026-12-25",
        "opens" => "09:00",
        "closes" => "15:00",
        "break_2_from" => "12:00",
        "break_2_to" => "12:30",
        "replace" => "true"
      })

      assert has_element?(ctx.lv, "#special-date-summary", "3 locations changed.")
      assert has_element?(ctx.lv, "#special-date-report", "Entry replaced")
      ctx.lv |> form("#page-editor") |> render_submit()

      entry = %{
        "date" => "2026-12-25",
        "opens" => "09:00",
        "closes" => "15:00",
        "break_from" => "12:00",
        "break_to" => "12:30"
      }

      assert [^entry] = hull_special(ctx)
    end

    test "says what is wrong with the date and changes nothing", ctx do
      click(ctx.lv, "#special-date-open")
      add(ctx.lv, %{"date" => ""})
      assert has_element?(ctx.lv, "#special-date-error", "Choose a date.")

      ctx.lv
      |> form("#special-date-form", %{"special_date" => %{"closed" => "false"}})
      |> render_change()

      add(ctx.lv, %{"date" => "2026-12-25"})
      assert has_element?(ctx.lv, "#special-date-error", "needs an opening and a closing time")

      none = Map.new(0..2, &{"sdd_places/#{&1}/hours", "false"})
      add(ctx.lv, %{"date" => "2026-12-25", "closed" => "true", "places" => none})
      assert has_element?(ctx.lv, "#special-date-error", "Choose at least one location.")
      refute has_element?(ctx.lv, "#special-date-report")
    end

    test "a list that moved under the dialog changes nothing", ctx do
      click(ctx.lv, "#special-date-open")

      render_hook(ctx.lv, "group_row_move", %{
        "field" => "sdd_places",
        "index" => "0",
        "dir" => "down"
      })

      add(ctx.lv, %{"date" => "2026-12-25"})
      assert has_element?(ctx.lv, "#special-date [role=alert]", "The locations changed")
      refute has_element?(ctx.lv, "#special-date-report")
    end

    test "a field this person may not change still shows and hides the others", ctx do
      toggle = %{content_type: :page, name: "sdd_late", label: "Late", field_type: :boolean}
      CMS.create_field_definition!(toggle, actor: ctx.admin)

      for {name, value} <- [{"sdd_night", true}, {"sdd_day", false}] do
        CMS.create_field_definition!(
          %{
            content_type: :page,
            name: name,
            label: name,
            field_type: :business_hours,
            visible_when: %{"field" => "sdd_late", "op" => "eq", "value" => value}
          },
          actor: ctx.admin
        )
      end

      fields = Map.put(ctx.page.custom_fields, "sdd_late", true)
      CMS.update_page!(ctx.page, %{custom_fields: fields}, actor: ctx.admin)
      grants = ~w(custom_fields.sdd_places custom_fields.sdd_night custom_fields.sdd_day)
      editor = authed_user(:editor, %{field_grants: %{"page" => grants}})

      lv = open(ctx.conn, editor, ~p"/editor/content/page/#{ctx.page.id}")
      click(lv, "#special-date-open")
      assert has_element?(lv, "#special-date-places", "sdd_night")
      refute has_element?(lv, "#special-date-places", "sdd_day")
    end

    test "shows what would change first, and goes back to what was typed", ctx do
      click(ctx.lv, "#special-date-open")
      params = %{"date" => "2026-12-25", "note" => "All shut", "replace" => "true"}
      preview(ctx.lv, params)

      assert has_element?(ctx.lv, "#special-date-summary", "3 locations will change.")

      assert has_element?(
               ctx.lv,
               "#special-date-summary",
               "1 existing entry will be overwritten."
             )

      overwritten = "Will be overwritten: closed 2026-12-25 (Ours)"
      assert has_element?(ctx.lv, "#special-date-report", overwritten)
      refute has_element?(ctx.lv, "#custom-field-sdd_places-0-hours-special-0-date")

      click(ctx.lv, "#special-date-back")
      assert has_element?(ctx.lv, ~s(#special-date-note[value="All shut"]))
      assert has_element?(ctx.lv, ~s(#special-date-replace[checked]))

      preview(ctx.lv, %{"replace" => "false"})
      assert has_element?(ctx.lv, "#special-date-summary", "2 locations will change.")
      assert has_element?(ctx.lv, "#special-date-report", "Keeps: closed 2026-12-25 (Ours)")
    end

    test "a change between the preview and the go-ahead is not overwritten", ctx do
      click(ctx.lv, "#special-date-open")
      preview(ctx.lv, %{"date" => "2026-12-25", "replace" => "true"})

      render_hook(ctx.lv, "group_row_move", %{
        "field" => "sdd_places",
        "index" => "0",
        "dir" => "down"
      })

      click(ctx.lv, "#special-date-apply")
      assert has_element?(ctx.lv, "#special-date [role=alert]", "The locations changed")
      assert has_element?(ctx.lv, "#special-date-form")
    end

    test "undo puts every location back as it was", ctx do
      click(ctx.lv, "#special-date-open")
      add(ctx.lv, %{"date" => "2026-12-25", "note" => "All shut", "replace" => "true"})
      assert has_element?(ctx.lv, "#special-date-report", "Before: closed 2026-12-25 (Ours)")
      click(ctx.lv, "#special-date-undo")
      assert has_element?(ctx.lv, "#special-date-summary", "Undone at 3 locations.")
      refute has_element?(ctx.lv, "#special-date-undo")

      click(ctx.lv, "#special-date-undone")
      ctx.lv |> form("#page-editor") |> render_submit()
      assert stored(ctx.page, ctx.admin).custom_fields == ctx.page.custom_fields
    end

    test "hours pasted before, between and after stay, and so does the date", ctx do
      # Ripon gives no hours until some are pasted.
      paste(ctx.lv, 3, "Tue 10am-2pm")
      click(ctx.lv, "#special-date-open")
      refute has_element?(ctx.lv, "#special-date-place-3[disabled]")
      add(ctx.lv, %{"date" => "2026-12-25", "note" => "Christmas Day"})

      paste(ctx.lv, 0, "Mon 10am-2pm, Sat 10am-2pm")
      paste(ctx.lv, 3, "Wed 10am-2pm")
      ctx.lv |> form("#page-editor") |> render_submit()

      sat = %{"sat_opens" => "10:00", "sat_closes" => "14:00"}
      tue_wed = Map.new(~w(tue wed), &{&1 <> "_opens", "10:00"})
      tue_wed = Map.merge(tue_wed, Map.new(~w(tue wed), &{&1 <> "_closes", "14:00"}))

      assert [leeds, _york, _hull, ripon] =
               stored(ctx.page, ctx.admin).custom_fields["sdd_places"]

      # Leeds keeps the Monday it had.
      assert leeds["hours"] == @week |> Map.merge(sat) |> Map.put("special", [@christmas])
      assert ripon["hours"] == Map.put(tue_wed, "special", [@christmas])
    end

    test "undo takes the date out and leaves the hours pasted since", ctx do
      click(ctx.lv, "#special-date-open")
      add(ctx.lv, %{"date" => "2026-12-25", "note" => "Christmas Day"})
      paste(ctx.lv, 0, "Sat 10am-2pm")
      click(ctx.lv, "#special-date-undo")
      ctx.lv |> form("#page-editor") |> render_submit()

      assert [leeds, york | _rest] = stored(ctx.page, ctx.admin).custom_fields["sdd_places"]

      assert leeds["hours"] ==
               Map.merge(@week, %{"sat_opens" => "10:00", "sat_closes" => "14:00"})

      assert york["hours"] == @week
    end

    test "undo gives no location the entry of one that took its place", ctx do
      click(ctx.lv, "#special-date-open")
      add(ctx.lv, %{"date" => "2026-12-25", "note" => "All shut", "replace" => "true"})

      render_hook(ctx.lv, "group_row_move", %{
        "field" => "sdd_places",
        "index" => "1",
        "dir" => "down"
      })

      click(ctx.lv, "#special-date-undo")
      assert has_element?(ctx.lv, "#special-date-report", "so nothing was undone")
      ctx.lv |> form("#page-editor") |> render_submit()
      places = stored(ctx.page, ctx.admin).custom_fields["sdd_places"]
      notes = for %{"hours" => %{"special" => [entry]}} <- places, do: entry["note"]
      assert notes == ["All shut", "All shut", "All shut"]
    end

    test "is not offered for one location, nor to a role that may not change the field", ctx do
      one = page!(ctx.admin, "One", [%{"city" => "Leeds", "hours" => @week}])

      refute ctx.conn
             |> open(ctx.admin, ~p"/editor/content/page/#{one.id}")
             |> has_element?("#special-date-open")

      editor = authed_user(:editor, %{field_grants: %{"page" => ["title"]}})
      lv = open(ctx.conn, editor, ~p"/editor/content/page/#{ctx.page.id}")
      refute has_element?(lv, "#special-date-open")
      render_hook(lv, "special_date_open", %{})
      refute has_element?(lv, "#special-date")
    end
  end

  defp hull_special(ctx) do
    [_leeds, _york, hull, _ripon] = stored(ctx.page, ctx.admin).custom_fields["sdd_places"]
    hull["hours"]["special"]
  end

  describe "in the content list" do
    defp tick(lv, page),
      do: lv |> element(~s(input[phx-value-key="page:#{page.id}"])) |> render_click()

    test "adds the date to every location of the ticked records", ctx do
      live = page!(ctx.admin, "Live shops", [%{"city" => "Bath", "hours" => @week}])
      CMS.publish_page!(live, %{}, actor: ctx.admin)
      gone = page!(ctx.admin, "Gone shops", [%{"city" => "Deal", "hours" => @week}])
      editor = authed_user(:editor)

      lv = open(ctx.conn, editor, ~p"/editor")
      refute has_element?(lv, "#bulk-special-date")
      for page <- [ctx.page, live, gone], do: tick(lv, page)
      :ok = CMS.destroy_page(gone, actor: ctx.admin)

      click(lv, "#bulk-special-date")
      refute has_element?(lv, "#special-date-places")
      add(lv, %{"date" => "2026-12-25", "note" => "Christmas Day"})

      report = lv |> element("#special-date") |> render()
      assert report =~ "3 locations changed."
      assert report =~ "2 locations skipped."
      assert report =~ "1 item could not be changed."
      assert report =~ "1 published item has the date as an unpublished change."
      assert has_element?(lv, "#special-date-result-#{live.id}", "Locations: Bath")
      assert has_element?(lv, "#special-date-result-#{gone.id}", "no longer exists")

      assert [%{"hours" => %{"special" => [@christmas]}} | _rest] =
               stored(ctx.page, ctx.admin).custom_fields["sdd_places"]

      live = stored(live, ctx.admin)
      assert [%{"hours" => @week}] = live.custom_fields["sdd_places"]

      assert [%{"hours" => %{"special" => [@christmas]}}] =
               WorkingCopy.view(live).custom_fields["sdd_places"]
    end

    test "someone who may publish then puts the date on the site from the list", ctx do
      live = page!(ctx.admin, "Live shops", [%{"city" => "Bath", "hours" => @week}])
      CMS.publish_page!(live, %{}, actor: ctx.admin)

      lv = open(ctx.conn, ctx.admin, ~p"/editor")
      tick(lv, live)
      click(lv, "#bulk-special-date")
      assert has_element?(lv, "#special-date-form", "keep the items ticked")
      add(lv, %{"date" => "2026-12-25", "note" => "Christmas Day"})
      assert has_element?(lv, "#special-date-summary", "It is still ticked")
      click(lv, "#special-date-done")

      click(lv, ~s(#bulk-actions button[phx-value-action="publish_changes"]))
      click(lv, ~s(button[phx-click="confirm_bulk"]))

      assert [%{"hours" => %{"special" => [@christmas]}}] =
               stored(live, ctx.admin).custom_fields["sdd_places"]
    end

    test "reports a record the editor may not change, and leaves it alone", ctx do
      editor = authed_user(:editor, %{editable_types: ["post"]})
      lv = open(ctx.conn, editor, ~p"/editor")
      # The list does not show them the row; the events can still name it.
      render_hook(lv, "toggle_select", %{"key" => "page:#{ctx.page.id}"})
      render_hook(lv, "special_date_open", %{})
      add(lv, %{"date" => "2026-12-25"})

      assert has_element?(lv, "#special-date-summary", "0 locations will change.")
      refute has_element?(lv, "#special-date-apply")
      assert has_element?(lv, "#special-date-result-#{ctx.page.id}", "permission")
      assert stored(ctx.page, ctx.admin).custom_fields == ctx.page.custom_fields
    end

    test "a second press keeps the first report, and a forged key is left out", ctx do
      lv = open(ctx.conn, ctx.admin, ~p"/editor")
      tick(lv, ctx.page)
      render_hook(lv, "toggle_select", %{"key" => "page"})
      click(lv, "#bulk-special-date")

      add(lv, %{"date" => "2026-12-25", "note" => "Christmas Day"})
      send(lv.pid, {KilnCMSWeb.SpecialDateDialog, :apply})

      assert has_element?(lv, "#special-date-summary", "2 locations changed.")
      assert has_element?(lv, "#special-date-summary", "2 locations skipped.")
    end

    test "previews without writing, leaves a record that changed since, and undoes", ctx do
      other = page!(ctx.admin, "Other shops", [%{"city" => "Bath", "hours" => @week}])
      lv = open(ctx.conn, ctx.admin, ~p"/editor")
      for page <- [ctx.page, other], do: tick(lv, page)
      click(lv, "#bulk-special-date")
      preview(lv, %{"date" => "2026-12-25", "replace" => "true"})

      assert has_element?(lv, "#special-date-summary", "4 locations will change.")
      assert has_element?(lv, "#special-date-summary", "1 existing entry will be overwritten.")
      assert stored(ctx.page, ctx.admin).lock_version == ctx.page.lock_version

      CMS.update_page!(other, %{title: "Renamed"}, actor: ctx.admin)
      click(lv, "#special-date-apply")
      assert has_element?(lv, "#special-date-summary", "3 locations changed.")
      assert has_element?(lv, "#special-date-result-#{other.id}", "Someone else just changed")
      assert stored(other, ctx.admin).custom_fields == other.custom_fields
      assert [%{"closed" => true} = entry] = hull_special(ctx)
      refute entry["note"]

      click(lv, "#special-date-undo")
      assert has_element?(lv, "#special-date-summary", "Undone at 3 locations.")
      assert stored(ctx.page, ctx.admin).custom_fields == ctx.page.custom_fields
    end

    test "what was pressed while the dates were written does not hide the report", ctx do
      lv = open(ctx.conn, ctx.admin, ~p"/editor")
      tick(lv, ctx.page)
      click(lv, "#bulk-special-date")
      preview(lv, %{"date" => "2026-12-25"})

      assert has_element?(lv, "#special-date-apply")

      # In the mailbox behind the run, as from someone who sees it take long.
      :sys.suspend(lv.pid)
      send(lv.pid, {KilnCMSWeb.SpecialDateDialog, :apply})

      send(lv.pid, %Phoenix.Socket.Message{
        topic: "lv:" <> lv.id,
        event: "event",
        ref: "waiting",
        payload: %{"type" => "hook", "event" => "special_date_close", "value" => %{}}
      })

      :sys.resume(lv.pid)

      assert has_element?(lv, "#special-date-summary", "2 locations changed.")
      click(lv, "#special-date-done")
      refute has_element?(lv, "#special-date")
    end

    test "an undo that could not check a record can be pressed again", ctx do
      editor = authed_user(:editor)
      lv = open(ctx.conn, editor, ~p"/editor")
      tick(lv, ctx.page)
      click(lv, "#bulk-special-date")
      add(lv, %{"date" => "2026-12-25"})

      assert has_element?(lv, "#special-date-undo")

      unchecked = fn ->
        click(lv, "#special-date-undo")
        has_element?(lv, "#special-date-report", "could not be checked just now")
      end

      # The undo's own read of the record, not one of a list that is refreshing.
      undoing? = fn ->
        {:current_stacktrace, stack} = Process.info(self(), :current_stacktrace)
        Enum.any?(stack, &match?({KilnCMS.CMS.SpecialDates, _name, _arity, _at}, &1))
      end

      assert error_reads(:page, unchecked, if: undoing?)
      click(lv, "#special-date-undo")
      assert has_element?(lv, "#special-date-summary", "Undone at 2 locations.")
      assert stored(ctx.page, ctx.admin).custom_fields == ctx.page.custom_fields
    end

    test "is not offered for rows whose type has no business hours", ctx do
      post =
        CMS.create_post!(
          %{title: "Plain", slug: "sdd-post-#{System.unique_integer([:positive])}"},
          actor: ctx.admin
        )

      lv = open(ctx.conn, ctx.admin, ~p"/editor")
      lv |> element(~s(input[phx-value-key="post:#{post.id}"])) |> render_click()
      refute has_element?(lv, "#bulk-special-date")
      render_hook(lv, "special_date_open", %{})
      refute has_element?(lv, "#special-date")
    end
  end
end
