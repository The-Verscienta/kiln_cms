defmodule KilnCMS.Forms.DateLimitsTest do
  @moduledoc """
  The limits on date, time and datetime form fields: what the server refuses,
  which settings a field can have, the time zone "no past dates" uses, and
  what the browser's inputs are given.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.FormFixtures, only: [admin: 0]

  alias KilnCMS.CMS
  alias KilnCMS.Events
  alias KilnCMS.Forms
  alias KilnCMS.Forms.DateLimits
  alias KilnCMS.Forms.Duplicate

  # 03:30 on December 2 in UTC is 22:30 on December 1 in New York.
  @now ~U[2026-12-02 03:30:45Z]

  defp create_form!(attrs, actor) do
    %{name: "T", slug: "dl-#{System.unique_integer([:positive])}"}
    |> Map.merge(attrs)
    |> CMS.create_form!(actor: actor)
  end

  defp form!(field, form_attrs \\ %{}) do
    actor = admin()
    form = create_form!(form_attrs, actor)

    CMS.create_form_field!(Map.merge(%{form_id: form.id, name: "f", label: "F"}, field),
      actor: actor
    )

    Forms.get_active(form.slug)
  end

  # The stored value, or the refusal.
  defp send_value(form, value) do
    case Forms.submit(form, %{"f" => value}, now: @now) do
      {:ok, submission} -> submission.data["f"]
      {:error, %{"f" => message}} -> {:error, message}
    end
  end

  describe "submit/3 enforces" do
    test "the date range on a date, ends included" do
      form =
        form!(%{
          field_type: :date,
          earliest_date: ~D[2026-12-10],
          latest_date: ~D[2026-12-20]
        })

      assert send_value(form, "2026-12-10") == "2026-12-10"
      assert send_value(form, "2026-12-20") == "2026-12-20"
      assert send_value(form, "2026-12-09") == {:error, "must be on or after 2026-12-10"}
      assert send_value(form, "2026-12-21") == {:error, "must be on or before 2026-12-20"}
      assert send_value(form, "soon") == {:error, "must be a date (YYYY-MM-DD)"}
    end

    test "the hours and slots on a time, counted from the earliest time" do
      form =
        form!(%{
          field_type: :time,
          earliest_time: ~T[09:15:00],
          latest_time: ~T[17:00:00],
          slot_minutes: 30
        })

      assert send_value(form, "09:15") == "09:15"
      assert send_value(form, "16:45:00") == "16:45"
      assert send_value(form, "09:14") == {:error, "must be no earlier than 09:15"}
      assert send_value(form, "17:01") == {:error, "must be no later than 17:00"}
      assert send_value(form, "10:00") == {:error, "must be a time every 30 minutes from 09:15"}
    end

    test "slots count from midnight with no earliest time" do
      form = form!(%{field_type: :time, slot_minutes: 45})

      assert send_value(form, "00:45") == "00:45"
      assert send_value(form, "01:00") == {:error, "must be a time every 45 minutes from 00:00"}
    end

    test "a datetime's dates, and its hours and slots on every day" do
      form =
        form!(%{
          field_type: :datetime,
          earliest_date: ~D[2026-12-10],
          latest_date: ~D[2026-12-12],
          earliest_time: ~T[09:00:00],
          latest_time: ~T[17:00:00],
          slot_minutes: 30
        })

      for ok <- ~w(2026-12-10T09:00 2026-12-11T13:30 2026-12-12T17:00),
          do: assert(send_value(form, ok) == ok)

      assert send_value(form, "2026-12-09T10:00") == {:error, "must be on or after 2026-12-10"}
      assert send_value(form, "2026-12-13T10:00") == {:error, "must be on or before 2026-12-12"}
      # Inside the date range, outside the day's hours.
      assert send_value(form, "2026-12-11T08:30") == {:error, "must be no earlier than 09:00"}
      assert send_value(form, "2026-12-11T17:30") == {:error, "must be no later than 17:00"}

      assert send_value(form, "2026-12-11T13:31") ==
               {:error, "must be a time every 30 minutes from 09:00"}
    end

    test "nothing on a field with no limits" do
      for {type, value} <- [date: "1999-01-01", time: "03:07", datetime: "1999-01-01T03:07"],
          do: assert(send_value(form!(%{field_type: type}), value) == value)
    end

    test "no limit on a field its condition hides" do
      actor = admin()
      form = create_form!(%{}, actor)

      CMS.create_form_field!(%{form_id: form.id, name: "a", label: "A", position: 0},
        actor: actor
      )

      CMS.create_form_field!(
        %{
          form_id: form.id,
          name: "f",
          label: "F",
          position: 1,
          field_type: :date,
          no_past: true,
          condition: %{action: :show, rule: %{"field" => "a", "op" => "eq", "value" => "yes"}}
        },
        actor: actor
      )

      form = Forms.get_active(form.slug)

      assert {:ok, submission} =
               Forms.submit(form, %{"a" => "no", "f" => "1999-01-01"}, now: @now)

      refute Map.has_key?(submission.data, "f")

      assert {:error, %{"f" => "must not be in the past"}} =
               Forms.submit(form, %{"a" => "yes", "f" => "1999-01-01"}, now: @now)
    end
  end

  describe "no_past" do
    test "a date uses the form's time zone, not UTC" do
      new_york = form!(%{field_type: :date, no_past: true}, %{time_zone: "America/New_York"})
      assert send_value(new_york, "2026-12-01") == "2026-12-01"
      assert send_value(new_york, "2026-11-30") == {:error, "must not be in the past"}

      # With no zone of its own, the form uses the deployment's: UTC in tests.
      assert Events.default_time_zone() == "Etc/UTC"
      default = form!(%{field_type: :date, no_past: true})
      assert send_value(default, "2026-12-01") == {:error, "must not be in the past"}
      assert send_value(default, "2026-12-02") == "2026-12-02"
    end

    test "a datetime is compared to the minute, the current one allowed" do
      form = form!(%{field_type: :datetime, no_past: true}, %{time_zone: "America/New_York"})

      assert send_value(form, "2026-12-01T22:29") == {:error, "must not be in the past"}
      assert send_value(form, "2026-12-01T22:30") == "2026-12-01T22:30"
    end

    test "it and the earliest date both apply" do
      form = form!(%{field_type: :date, no_past: true, earliest_date: ~D[2026-12-10]})
      assert send_value(form, "2026-12-05") == {:error, "must be on or after 2026-12-10"}

      form = form!(%{field_type: :date, no_past: true, earliest_date: ~D[2026-01-01]})
      assert send_value(form, "2026-12-01") == {:error, "must not be in the past"}
    end

    test "a zone the database no longer knows falls back to the deployment's" do
      assert DateLimits.time_zone(%{time_zone: "Atlantis/Capital"}) == Events.default_time_zone()

      assert DateLimits.local_now(%{time_zone: "Atlantis/Capital"}, @now) ==
               ~N[2026-12-02 03:30:00]

      assert DateLimits.local_now(nil, @now) == ~N[2026-12-02 03:30:00]
    end
  end

  describe "a form's time zone" do
    test "must be one the database knows; empty is the deployment's" do
      actor = admin()
      form = create_form!(%{time_zone: "Europe/London"}, actor)

      assert {:error, %Ash.Error.Invalid{errors: [%{field: :time_zone}]}} =
               CMS.update_form(form, %{time_zone: "London"}, actor: actor)

      assert {:ok, %{time_zone: nil}} = CMS.update_form(form, %{time_zone: ""}, actor: actor)
    end

    test "a stored one that is no longer known doesn't block other changes" do
      actor = admin()
      form = Ash.Seed.update!(create_form!(%{}, actor), %{time_zone: "Atlantis/Capital"})
      assert {:ok, %{name: "Renamed"}} = CMS.update_form(form, %{name: "Renamed"}, actor: actor)
      # Nor a duplicate, which uses the deployment's zone as the original does.
      assert {:ok, %{copy: %{time_zone: nil}}} = Duplicate.run(form, actor: actor)
    end
  end

  describe "the field's settings" do
    defp create(attrs) do
      actor = admin()
      form = create_form!(%{}, actor)

      CMS.create_form_field(Map.merge(%{form_id: form.id, name: "f", label: "F"}, attrs),
        actor: actor
      )
    end

    defp refused_on({:error, %Ash.Error.Invalid{errors: [%{field: field}]}}), do: field
    defp refused_on({:ok, _field}), do: nil

    test "each limit is refused on a type that doesn't take it" do
      values = %{
        no_past: true,
        earliest_date: ~D[2026-01-01],
        latest_date: ~D[2026-01-01],
        earliest_time: ~T[09:00:00],
        latest_time: ~T[09:00:00],
        slot_minutes: 30
      }

      assert Enum.sort(Map.keys(values)) == Enum.sort(DateLimits.attributes())

      for type <- [:date, :time, :datetime, :string, :number, :hidden],
          {name, value} <- values do
        expected = if name in DateLimits.attributes(type), do: nil, else: name
        assert refused_on(create(%{:field_type => type, name => value})) == expected
      end
    end

    test "the earliest can't be after the latest" do
      for {type, earliest, latest, from, to} <- [
            {:date, :earliest_date, :latest_date, ~D[2026-12-02], ~D[2026-12-01]},
            # Hours can't cross midnight.
            {:time, :earliest_time, :latest_time, ~T[22:00:00], ~T[02:00:00]}
          ] do
        base = %{field_type: type}
        assert refused_on(create(Map.merge(base, %{earliest => from, latest => to}))) == earliest
        assert refused_on(create(Map.merge(base, %{earliest => to, latest => to}))) == nil

        # Reported on the end that changed.
        {:ok, field} = create(Map.put(base, earliest, from))
        assert refused_on(CMS.update_form_field(field, %{latest => to}, actor: admin())) == latest
      end
    end

    test "a slot divides a day, and hours are whole minutes" do
      for ok <- [1, 15, 30, 45, 60, 90, 1440],
          do: assert(refused_on(create(%{field_type: :time, slot_minutes: ok})) == nil)

      for bad <- [-30, 0, 50, 1441, 2880],
          do: assert(refused_on(create(%{field_type: :time, slot_minutes: bad})) == :slot_minutes)

      assert refused_on(create(%{field_type: :time, earliest_time: ~T[09:00:30]})) ==
               :earliest_time
    end

    # An older release changes the type without clearing limits it can't see.
    test "a limit left over from another type has no effect and blocks nothing" do
      actor = admin()
      form = create_form!(%{}, actor)

      field =
        %{form_id: form.id, name: "f", label: "F", field_type: :date, no_past: true}
        |> CMS.create_form_field!(actor: actor)
        |> Ash.Seed.update!(%{earliest_time: ~T[22:00:00], latest_time: ~T[02:00:00]})

      assert {:ok, field} = CMS.update_form_field(field, %{position: 4}, actor: actor)
      assert send_value(Forms.get_active(form.slug), "2026-12-02") == "2026-12-02"

      assert refused_on(
               CMS.update_form_field(field, %{earliest_time: ~T[09:00:00]}, actor: actor)
             ) == :earliest_time

      assert refused_on(CMS.update_form_field(field, %{field_type: :string}, actor: actor)) ==
               :no_past

      assert {:ok, %{copy: copy}} = Duplicate.run(form, actor: actor)

      assert [%{no_past: true, earliest_time: nil, latest_time: nil}] =
               CMS.form_fields_for!(copy.id, actor: actor)
    end

    test "duplicating a form keeps every limit and the time zone" do
      actor = admin()
      form = create_form!(%{time_zone: "Europe/London"}, actor)

      limits = %{
        no_past: true,
        earliest_date: ~D[2026-12-10],
        latest_date: ~D[2026-12-20],
        earliest_time: ~T[09:00:00],
        latest_time: ~T[17:00:00],
        slot_minutes: 30
      }

      %{form_id: form.id, name: "f", label: "F", field_type: :datetime}
      |> Map.merge(limits)
      |> CMS.create_form_field!(actor: actor)

      assert {:ok, %{copy: copy}} = Duplicate.run(form, actor: actor)
      assert copy.time_zone == "Europe/London"
      assert [field] = CMS.form_fields_for!(copy.id, actor: actor)
      assert Map.take(field, DateLimits.attributes()) == limits
    end
  end

  test "error_detail/1 reads back every refusal" do
    for {message, detail} <- [
          {"must not be in the past", :in_past},
          {"must be on or after 2026-12-10", {:date_min, "2026-12-10"}},
          {"must be on or before 2026-12-10", {:date_max, "2026-12-10"}},
          {"must be no earlier than 09:00", {:time_min, "09:00"}},
          {"must be no later than 17:00", {:time_max, "17:00"}},
          {"must be a time every 30 minutes from 09:00", {:slot, "30", "09:00"}},
          {"must be a time every now and then", {:message, "must be a time every now and then"}},
          # Still a number's.
          {"must be at least 3", {:min, "3"}}
        ],
        do: assert(Forms.error_detail(message) == detail)
  end

  describe "input_attrs/2" do
    defp attrs(type, limits) do
      field = Map.merge(%{field_type: type}, Map.new(limits))
      %{min: min, max: max, step: step} = DateLimits.input_attrs(field, ~N[2026-12-01 22:30:00])
      {min, max, step}
    end

    test "nothing without limits, or for a type that takes none" do
      for type <- [:date, :time, :datetime, :string, :number],
          do: assert(attrs(type, []) == {nil, nil, nil})

      assert attrs(:string, no_past: true, slot_minutes: 30) == {nil, nil, nil}
      # Only the limits its type takes.
      assert attrs(:date, slot_minutes: 30) == {nil, nil, nil}
      assert attrs(:time, no_past: true) == {nil, nil, nil}
    end

    test "a date: the later of today and the earliest date" do
      assert attrs(:date, no_past: true) == {"2026-12-01", nil, nil}

      assert attrs(:date,
               no_past: true,
               earliest_date: ~D[2026-12-10],
               latest_date: ~D[2026-12-20]
             ) == {"2026-12-10", "2026-12-20", nil}

      assert attrs(:date, no_past: true, earliest_date: ~D[2026-01-31]) ==
               {"2026-12-01", nil, nil}
    end

    test "a time: slots always have a min to count from" do
      assert attrs(:time, earliest_time: ~T[09:00:00], latest_time: ~T[17:00:00]) ==
               {"09:00", "17:00", nil}

      assert attrs(:time, slot_minutes: 30) == {"00:00", nil, 1800}
      assert attrs(:time, earliest_time: ~T[09:15:00], slot_minutes: 30) == {"09:15", nil, 1800}
    end

    test "a datetime: the outer edges, from the start of today, never this minute" do
      assert attrs(:datetime, no_past: true) == {"2026-12-01T00:00", nil, nil}

      assert attrs(:datetime, no_past: true, earliest_time: ~T[09:00:00], slot_minutes: 30) ==
               {"2026-12-01T09:00", nil, 1800}

      assert attrs(:datetime, latest_date: ~D[2026-12-20]) == {nil, "2026-12-20T23:59", nil}

      assert attrs(:datetime, latest_date: ~D[2026-12-20], latest_time: ~T[17:00:00]) ==
               {nil, "2026-12-20T17:00", nil}

      # Daily hours alone have no edge to give it; slots need a `min`.
      assert attrs(:datetime, earliest_time: ~T[09:00:00]) == {nil, nil, nil}

      assert attrs(:datetime, earliest_time: ~T[09:00:00], slot_minutes: 30) ==
               {"0001-01-01T09:00", nil, 1800}
    end
  end
end
