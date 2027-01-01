defmodule KilnCMS.CMS.SpecialDatesTest do
  @moduledoc """
  One special date put into many business hours: where hours are found in a
  record, what each place answers, and the write across records as the editor:
  a draft's row, a live page's working copy, and what policies and grants refuse.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.FailingReads

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.SpecialDates
  alias KilnCMS.CMS.WorkingCopy

  @week %{"mon_opens" => "09:00", "mon_closes" => "17:00"}
  @closed %{"date" => "2026-12-25", "closed" => true, "note" => "Christmas Day"}
  @short %{"date" => "2026-12-25", "opens" => "10:00", "closes" => "12:00"}

  defp user(role, extra \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "special-dates-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )
  end

  defp field!(admin, attrs) do
    attrs = Map.put_new(attrs, :label, String.capitalize(attrs.name))
    CMS.create_field_definition!(attrs, actor: admin)
  end

  setup do
    admin = user(:admin)
    field!(admin, %{content_type: :page, name: "sd_hours", field_type: :business_hours})

    group =
      field!(admin, %{content_type: :page, name: "sd_places", field_type: :group, multiple: true})

    field!(admin, %{group_of_id: group.id, name: "city", field_type: :string, position: 0})
    field!(admin, %{group_of_id: group.id, name: "hours", field_type: :business_hours})

    flexible = field!(admin, %{content_type: :page, name: "sd_flex", field_type: :flexible})
    type = field!(admin, %{flex_of_id: flexible.id, name: "branch", field_type: :group})
    field!(admin, %{group_of_id: type.id, name: "hours", field_type: :business_hours})

    %{admin: admin, org: KilnCMS.Accounts.default_org_id()}
  end

  defp page!(admin, fields) do
    CMS.create_page!(
      %{title: "Places #{System.unique_integer([:positive])}", custom_fields: fields},
      actor: admin
    )
  end

  defp publish!(page, admin) do
    CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    reload(page)
  end

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp definitions(org), do: ApplyCustomFields.definitions(Page, nil, org)

  defp run(page, entry, actor, opts \\ []) do
    SpecialDates.add_to_record(
      "page",
      page.id,
      entry,
      [actor: actor, tenant: page.org_id] ++ opts
    )
  end

  defp outcomes(%{places: places}), do: Enum.map(places, & &1.outcome)

  describe "BusinessHours.put_special/3" do
    test "keeps date order, and a date still blank in a form at the end" do
      value =
        Map.put(@week, "special", [%{"date" => "2027-01-01", "closed" => true}, %{"date" => ""}])

      assert {:ok, :added, %{"special" => [@closed, %{"date" => "2027-01-01"}, %{"date" => ""}]}} =
               BusinessHours.put_special(value, @closed, false)
    end

    test "leaves an entry for the date unless told to replace it" do
      value = Map.put(@week, "special", [@closed])
      assert {:error, :present} = BusinessHours.put_special(value, @short, false)

      assert {:ok, :replaced, %{"special" => [@short]}} =
               BusinessHours.put_special(value, @short, true)

      # Replacing it with itself is no change.
      assert {:error, :present} = BusinessHours.put_special(value, @closed, true)
    end

    test "a range from the same day is another entry, and stays with the time zone" do
      range = %{"date" => "2026-12-25", "through" => "2027-01-02", "closed" => true}
      value = Map.merge(@week, %{"special" => [range], "time_zone" => "Europe/London"})

      for replace? <- [false, true] do
        assert {:ok, :added, changed} = BusinessHours.put_special(value, @short, replace?)
        assert Enum.sort(changed["special"]) == Enum.sort([range, @short])
        assert Map.delete(changed, "special") == Map.delete(value, "special")
      end

      both = Map.put(value, "special", [@closed, range])
      assert {:error, :present} = BusinessHours.put_special(both, @short, false)

      assert {:ok, :replaced, %{"special" => special}} =
               BusinessHours.put_special(both, @short, true)

      assert Enum.sort(special) == Enum.sort([range, @short])

      assert {:error, :no_hours} =
               BusinessHours.put_special(%{"time_zone" => "Europe/London"}, @closed, false)
    end

    test "a range whose last day is still to be filled in is not that one day" do
      open = Map.put(@closed, "through", "")
      value = Map.put(@week, "special", [open])

      assert {:ok, :added, changed} = BusinessHours.put_special(value, @short, true)
      assert Enum.sort(changed["special"]) == Enum.sort([open, @short])
      assert BusinessHours.special_on(value, open["date"]) == nil
      assert BusinessHours.take_special(changed, @short, nil) == {:ok, value}
    end

    test "leaves a form that has the date twice, whose second would be lost" do
      value = Map.put(@week, "special", [@closed, @short])
      new = %{"date" => "2026-12-25", "closed" => true}
      assert {:error, :present} = BusinessHours.put_special(value, new, true)
    end

    test "refuses a 61st date, and still replaces one of 60" do
      full =
        for day <- 0..59,
            do: %{"date" => to_string(Date.add(~D[2026-12-25], day)), "closed" => true}

      value = Map.put(@week, "special", full)
      assert length(full) == BusinessHours.special_max()
      new = %{"date" => "2030-01-01", "closed" => true}
      assert {:error, :full} = BusinessHours.put_special(value, new, false)
      assert {:error, :full} = BusinessHours.put_special(value, new, true)

      assert {:ok, :replaced, %{"special" => special}} =
               BusinessHours.put_special(value, @short, true)

      assert length(special) == 60
    end

    test "gives no hours to a value that says nothing" do
      for blank <- [
            nil,
            "",
            %{},
            %{"mon_opens" => "", "by_appointment" => "false", "note" => " "}
          ],
          do: assert({:error, :no_hours} = BusinessHours.put_special(blank, @closed, true))

      assert {:ok, :added, _value} =
               BusinessHours.put_special(%{"by_appointment" => true}, @closed, false)
    end
  end

  test "finds the hours of a field, of each row and of each item, and names them", ctx do
    fields = %{
      "sd_hours" => @week,
      "sd_places" => [%{"city" => " Leeds ", "hours" => @week}, %{"hours" => nil}],
      "sd_flex" => [%{"_id" => "a1", "_type" => "branch", "hours" => @week}, %{"_type" => "gone"}]
    }

    places = SpecialDates.places(fields, definitions(ctx.org))

    assert %{
             "sd_hours" => %{label: "Sd_hours", name: nil, path: ["sd_hours"], hours?: true},
             "sd_places/0/hours" => %{name: "Leeds", position: 1, path: ["sd_places", "hours"]},
             "sd_places/1/hours" => %{name: nil, position: 2, hours?: false},
             "sd_flex/a1/hours" => %{path: ["sd_flex", "branch"], hours?: true}
           } = Map.new(places, &{&1.key, &1})

    assert length(places) == 4

    assert {changed, [%{outcome: :added, place: %{name: "Leeds"}}]} =
             SpecialDates.add(fields, definitions(ctx.org), @closed, only: ["sd_places/0/hours"])

    assert Map.delete(changed, "sd_places") == Map.delete(fields, "sd_places")
    assert [%{"hours" => %{"special" => [@closed]}}, %{"hours" => nil}] = changed["sd_places"]
  end

  test "hours under a condition that does not hold are not a place", ctx do
    field!(ctx.admin, %{content_type: :page, name: "sd_open", field_type: :boolean})

    field!(ctx.admin, %{
      content_type: :page,
      name: "sd_late",
      field_type: :business_hours,
      visible_when: %{"field" => "sd_open", "op" => "eq", "value" => true}
    })

    keys = fn fields ->
      fields |> SpecialDates.places(definitions(ctx.org)) |> Enum.map(& &1.key)
    end

    assert "sd_late" in keys.(%{"sd_open" => true, "sd_late" => @week})
    refute "sd_late" in keys.(%{"sd_open" => false, "sd_late" => @week})
  end

  describe "add_to_record/4" do
    test "writes a draft, leaves its other fields alone and reports each place", ctx do
      page =
        page!(ctx.admin, %{
          "sd_hours" => Map.put(@week, "special", [@closed]),
          "sd_places" => [%{"city" => "Leeds", "hours" => @week}, %{"city" => "York"}]
        })

      result = run(page, @short, ctx.admin)
      assert %{status: :saved, title: title} = result
      assert title == page.title
      assert Enum.sort(outcomes(result)) == [:added, :no_hours, :present]

      stored = reload(page).custom_fields
      assert stored["sd_hours"]["special"] == [@closed]

      assert [%{"hours" => %{"special" => [@short]}}, %{"city" => "York"} = york] =
               stored["sd_places"]

      refute Map.has_key?(york, "hours")
    end

    test "writes nothing when no place takes the date", ctx do
      page = page!(ctx.admin, %{"sd_hours" => Map.put(@week, "special", [@closed])})
      assert %{status: :unchanged} = run(page, @short, ctx.admin)
      assert reload(page).lock_version == page.lock_version

      assert %{status: :saved} = result = run(page, @short, ctx.admin, replace?: true)
      assert outcomes(result) == [:replaced]
      assert reload(page).custom_fields["sd_hours"]["special"] == [@short]
    end

    test "holds a live page's date in the working copy, over what is held there", ctx do
      page = ctx.admin |> page!(%{"sd_hours" => @week}) |> publish!(ctx.admin)
      new_year = %{"date" => "2027-01-01", "closed" => true}

      assert %{status: :held} = run(page, @closed, ctx.admin)
      assert %{status: :held} = run(page, new_year, ctx.admin)

      stored = reload(page)
      assert stored.custom_fields["sd_hours"] == @week
      assert WorkingCopy.view(stored).custom_fields["sd_hours"]["special"] == [@closed, new_year]
    end

    test "records a version as the editor who did it", ctx do
      editor = user(:editor)
      page = page!(ctx.admin, %{"sd_hours" => @week})
      before = length(CMS.ContentTypes.list_versions!(:page, versions_of(page, ctx.admin)))
      assert %{status: :saved} = run(page, @closed, editor)

      versions = CMS.ContentTypes.list_versions!(:page, versions_of(page, ctx.admin))
      assert length(versions) == before + 1
      assert Enum.any?(versions, &(&1.user_id == editor.id))
    end

    test "a viewer and an editor of other types are refused, and nothing is written", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})

      assert %{status: :refused, reason: :forbidden} =
               run(page, @closed, user(:editor, %{editable_types: ["post"]}))

      # A viewer cannot read a draft at all.
      assert %{status: :gone, title: nil, places: []} = run(page, @closed, user(:viewer))

      live = publish!(page, ctx.admin)
      assert %{status: :refused} = run(live, @closed, user(:viewer))
      assert reload(page).custom_fields["sd_hours"] == @week
      refute WorkingCopy.pending?(reload(page))
    end

    test "a field outside the editor's grant is refused, the others change", ctx do
      editor = user(:editor, %{field_grants: %{"page" => ["custom_fields.sd_places"]}})

      page =
        page!(ctx.admin, %{
          "sd_hours" => @week,
          "sd_places" => [%{"city" => "Leeds", "hours" => @week}]
        })

      result = run(page, @closed, editor)
      assert %{status: :saved} = result

      assert Map.new(result.places, &{&1.place.field, &1.outcome}) ==
               %{"sd_hours" => :not_allowed, "sd_places" => :added}

      stored = reload(page).custom_fields
      assert stored["sd_hours"] == @week
      assert [%{"hours" => %{"special" => [@closed]}}] = stored["sd_places"]

      none = user(:editor, %{field_grants: %{"page" => ["title"]}})
      assert %{status: :unchanged} = result = run(page, @short, none)
      assert :not_allowed in outcomes(result)
    end

    test "a field a translation shares is the source's to change", ctx do
      field!(ctx.admin, %{
        content_type: :page,
        name: "sd_shared",
        field_type: :business_hours,
        localization: :shared
      })

      slug = "sd-shared-#{System.unique_integer([:positive])}"
      attrs = %{title: "Shared", slug: slug, custom_fields: %{"sd_shared" => @week}}
      source = CMS.create_page!(attrs, actor: ctx.admin)
      translation = CMS.create_page!(Map.put(attrs, :locale, "es"), actor: ctx.admin)

      assert %{status: :unchanged} = result = run(translation, @closed, ctx.admin)
      assert :shared in outcomes(result)
      assert %{status: :saved} = run(source, @closed, ctx.admin)
    end

    test "a value the save refuses is reported with its message", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})

      field!(ctx.admin, %{
        content_type: :page,
        name: "sd_must",
        field_type: :string,
        required: true
      })

      assert %{status: :refused, reason: [_ | _] = errors} = run(page, @closed, ctx.admin)
      assert Enum.any?(errors, &(Exception.message(&1) =~ "required"))
      assert reload(page).custom_fields["sd_hours"] == @week
    end

    test "nobody who may not write it is told of unpublished changes", ctx do
      live = ctx.admin |> page!(%{"sd_hours" => @week}) |> publish!(ctx.admin)
      assert %{status: :held, record: held} = run(live, @closed, ctx.admin)
      # Every place has the date already, so no write would have refused them.
      other = user(:editor, %{editable_types: ["post"], readable_types: ["post"]})

      assert %{status: :refused, reason: :forbidden, places: []} = run(held, @closed, other)
    end

    test "a membership that can't be read is said, not raised, and nothing is written", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})
      editor = user(:editor)

      assert %{status: :refused, reason: :unreadable, places: []} =
               fail_reads(:org_membership, fn -> run(page, @closed, editor) end)

      assert reload(page).custom_fields["sd_hours"] == @week
    end

    test "a date that was stored is told, whatever can't be read after it", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})
      editor = user(:editor)
      after_store = [if: fn -> Process.get({SpecialDates, :stored}) != nil end]

      written = fail_reads(:org_membership, fn -> run(page, @closed, editor) end, after_store)
      assert %{status: :saved, version: version} = written
      assert %{lock_version: ^version} = stored = reload(page)
      assert stored.custom_fields["sd_hours"]["special"] == [@closed]

      opts = [actor: editor, tenant: ctx.org]
      assert %{status: :saved} = SpecialDates.undo_in_record(written, @closed, opts)
      assert reload(page).custom_fields == page.custom_fields
    end

    test "a record whose read failed is not called gone", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})

      assert %{status: :refused, reason: :unreadable} =
               error_reads(:page, fn -> run(page, @closed, ctx.admin) end)
    end

    test "a preview says what would happen, and writes nothing", ctx do
      page = page!(ctx.admin, %{"sd_hours" => Map.put(@week, "special", [@closed])})
      result = run(page, @short, ctx.admin, preview?: true, replace?: true)

      assert %{status: :ready, record: nil, version: version} = result
      assert [%{outcome: :replaced, was: @closed}] = result.places
      assert version == page.lock_version
      assert reload(page).custom_fields == page.custom_fields
      assert reload(page).lock_version == version

      # Not the record it was made of any more.
      CMS.update_page!(page, %{title: "Renamed"}, actor: ctx.admin)
      assert %{status: :refused, reason: :stale} = run(page, @short, ctx.admin, version: version)
      assert reload(page).custom_fields == page.custom_fields
    end

    test "undo restores a draft, and leaves a live page with no unpublished change", ctx do
      places = [%{"city" => "Leeds", "hours" => Map.put(@week, "special", [@closed])}]
      page = page!(ctx.admin, %{"sd_hours" => @week, "sd_places" => places})
      opts = [actor: ctx.admin, tenant: ctx.org]

      written = run(page, @short, ctx.admin, replace?: true)
      assert outcomes(written) |> Enum.sort() == [:added, :replaced]
      assert %{status: :saved} = SpecialDates.undo_in_record(written, @short, opts)
      assert reload(page).custom_fields == page.custom_fields

      live = publish!(reload(page), ctx.admin)
      written = run(live, @short, ctx.admin, replace?: true)
      assert %{status: :held} = written
      assert WorkingCopy.pending?(reload(live))
      assert %{status: :held} = SpecialDates.undo_in_record(written, @short, opts)
      refute WorkingCopy.pending?(reload(live))
    end

    test "a range and a time zone stay through preview, replace and undo", ctx do
      range = %{"date" => "2026-12-25", "through" => "2027-01-02", "closed" => true}
      hours = Map.merge(@week, %{"special" => [@closed, range], "time_zone" => "Europe/London"})
      page = page!(ctx.admin, %{"sd_hours" => hours})
      assert page.custom_fields["sd_hours"] == hours

      shown = run(page, @short, ctx.admin, preview?: true, replace?: true)
      assert [%{outcome: :replaced, was: @closed}] = shown.places

      written = run(page, @short, ctx.admin, replace?: true)
      assert reload(page).custom_fields["sd_hours"] == %{hours | "special" => [@short, range]}

      opts = [actor: ctx.admin, tenant: ctx.org]
      assert %{status: :saved} = SpecialDates.undo_in_record(written, @short, opts)
      assert reload(page).custom_fields["sd_hours"] == hours

      # With the range alone, the date is a new entry beside it.
      only = page!(ctx.admin, %{"sd_hours" => %{hours | "special" => [range]}})
      assert %{places: [%{outcome: :added, was: nil}]} = written = run(only, @short, ctx.admin)
      assert %{status: :saved} = SpecialDates.undo_in_record(written, @short, opts)
      assert reload(only).custom_fields["sd_hours"]["special"] == [range]
    end

    test "undo is refused once the record changed, or to one who may not write it", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})
      written = run(page, @closed, ctx.admin)

      reader = [actor: user(:editor, %{editable_types: ["post"]}), tenant: ctx.org]

      assert %{status: :refused, reason: :forbidden} =
               SpecialDates.undo_in_record(written, @closed, reader)

      CMS.update_page!(reload(page), %{title: "Renamed"}, actor: ctx.admin)
      opts = [actor: ctx.admin, tenant: ctx.org]

      assert %{status: :refused, reason: :stale} =
               SpecialDates.undo_in_record(written, @closed, opts)

      assert reload(page).custom_fields["sd_hours"]["special"] == [@closed]
    end

    test "a record that is gone, and a type that does not exist", ctx do
      page = page!(ctx.admin, %{"sd_hours" => @week})
      :ok = CMS.destroy_page(page, actor: ctx.admin)
      assert %{status: :gone} = run(page, @closed, ctx.admin)

      opts = [actor: ctx.admin, tenant: ctx.org]
      assert %{status: :gone} = SpecialDates.add_to_record("nope", page.id, @closed, opts)
      assert %{status: :gone} = SpecialDates.add_to_record("page", "not-an-id", @closed, opts)
    end
  end

  defp versions_of(page, admin),
    do: [actor: admin, tenant: page.org_id, query: [filter: [version_source_id: page.id]]]
end
