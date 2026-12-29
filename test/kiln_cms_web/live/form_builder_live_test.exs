defmodule KilnCMSWeb.FormBuilderLiveTest do
  @moduledoc """
  The visual form builder (`/editor/forms/:id`, admin-only): palette → canvas
  → options panel, drag reorder persisting `position`, duplicate, settings
  tabs, and the entries viewer.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Forms.DateLimits

  @password "password123456"

  defp authed_user(role) do
    email = "fb-#{System.unique_integer([:positive])}@example.com"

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

  # Creates a form (and optionally fields) FIRST, then mounts the builder —
  # the LiveView only sees fields that exist at mount (or that it creates).
  defp builder(conn, admin, form_attrs \\ %{}, fields \\ []) do
    slug = "fb-#{System.unique_integer([:positive])}"
    attrs = Map.merge(%{name: "Contact", slug: slug}, form_attrs)
    form = CMS.create_form!(attrs, actor: admin)

    created =
      for field_attrs <- fields do
        CMS.create_form_field!(Map.put(field_attrs, :form_id, form.id), actor: admin)
      end

    {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    {form, created, lv, html}
  end

  test "editors are redirected away", %{conn: conn} do
    admin = authed_user(:admin)
    form = CMS.create_form!(%{name: "Contact", slug: "fb-tier"}, actor: admin)

    assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
             conn |> log_in(authed_user(:editor)) |> live(~p"/editor/forms/#{form.id}")
  end

  test "an unknown form id bounces back to the index", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/editor/forms"}}} =
             conn
             |> log_in(authed_user(:admin))
             |> live(~p"/editor/forms/#{Ash.UUID.generate()}")
  end

  test "clicking a palette type adds a field and selects it", %{conn: conn} do
    {form, [], lv, html} = builder(conn, authed_user(:admin))
    assert html =~ "No fields yet"

    html =
      lv
      |> element(~s(button[phx-click="add_field"][phx-value-type="email"]))
      |> render_click()

    assert [field] = CMS.form_fields_for!(form.id, authorize?: false)
    assert field.field_type == :email
    assert field.name == "email"
    # The new field is selected — its settings form is on screen.
    assert html =~ "field-settings-#{field.id}"
    # Saved on change, so a reconnect must not replay it (#2782).
    assert has_element?(lv, ~s(#field-settings-#{field.id}[phx-auto-recover="ignore"]))

    # Adding a second field of the same type uniquifies the machine name.
    lv
    |> element(~s(button[phx-click="add_field"][phx-value-type="email"]))
    |> render_click()

    names = form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name)
    assert Enum.sort(names) == ["email", "email_2"]
  end

  test "a dropdown field arrives with starter options", %{conn: conn} do
    {form, [], lv, _html} = builder(conn, authed_user(:admin))

    lv
    |> element(~s(button[phx-click="add_field"][phx-value-type="select"]))
    |> render_click()

    assert [field] = CMS.form_fields_for!(form.id, authorize?: false)
    assert field.field_type == :select
    assert length(field.options) == 2
  end

  test "the options panel edits the selected field live", %{conn: conn} do
    admin = authed_user(:admin)

    {form, [field], lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "email", label: "Email", field_type: :email}
      ])

    lv
    |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
    |> render_click()

    html =
      lv
      |> form("#field-settings-#{field.id}", %{
        field: %{
          label: "Work email",
          name: "email",
          field_type: "email",
          width: "half",
          required: "true",
          placeholder: "you@company.com",
          default_value: "",
          help_text: "We reply within a day."
        }
      })
      |> render_change()

    updated = CMS.form_fields_for!(form.id, authorize?: false) |> hd()
    assert updated.label == "Work email"
    assert updated.width == :half
    assert updated.required
    assert updated.placeholder == "you@company.com"
    assert updated.help_text == "We reply within a day."

    # The canvas re-renders the public markup with the changes.
    assert html =~ "Work email"
    assert html =~ "you@company.com"
    assert html =~ "sm:col-span-3"
  end

  test "switching a field to dropdown seeds options so it stays valid", %{conn: conn} do
    admin = authed_user(:admin)

    {form, [field], lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "topic", label: "Topic", field_type: :string}
      ])

    lv
    |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
    |> render_click()

    lv
    |> form("#field-settings-#{field.id}", %{
      field: %{label: "Topic", name: "topic", field_type: "select"}
    })
    |> render_change()

    updated = CMS.form_fields_for!(form.id, authorize?: false) |> hd()
    assert updated.field_type == :select
    assert updated.options != []
  end

  describe "richer field types (#2261)" do
    test "every new type can be added from the palette, valid on arrival", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))

      for type <- ~w(radio checkboxes phone url number rating hidden time datetime) do
        lv
        |> element(~s(button[phx-click="add_field"][phx-value-type="#{type}"]))
        |> render_click()
      end

      fields = CMS.form_fields_for!(form.id, authorize?: false)

      assert Enum.map(fields, & &1.name) ==
               ~w(radio checkboxes phone url number rating hidden time datetime)

      for f <- fields, f.field_type in [:radio, :checkboxes] do
        assert length(f.options) == 2
      end
    end

    test "the settings panel shows only the controls the type uses", %{conn: conn} do
      admin = authed_user(:admin)

      {_form, fields, lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "n", label: "N", field_type: :number, position: 0},
          %{name: "r", label: "R", field_type: :rating, position: 1},
          %{name: "c", label: "C", field_type: :checkboxes, options: ["a"], position: 2},
          %{name: "h", label: "H", field_type: :hidden, position: 3}
        ])

      panel = fn f ->
        lv
        |> element(~s(button[phx-click="select_field"][phx-value-id="#{f.id}"]))
        |> render_click()
      end

      [n, r, c, h] = fields

      html = panel.(n)
      assert html =~ ~s(name="field[min_value]")
      assert html =~ ~s(name="field[step]")
      assert html =~ ~s(id="fs-placeholder")

      html = panel.(r)
      assert html =~ ~s(id="fs-stars")
      refute html =~ ~s(name="field[min_value]")
      refute html =~ ~s(id="fs-placeholder")

      html = panel.(c)
      assert html =~ ~s(id="fs-options")
      refute html =~ ~s(id="fs-placeholder")

      html = panel.(h)
      refute html =~ ~s(id="fs-options")
      refute html =~ ~s(id="fs-placeholder")
    end

    test "min, max and step save on a number; stars save on a rating", %{conn: conn} do
      admin = authed_user(:admin)

      {form, [n, r], lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "n", label: "N", field_type: :number, position: 0},
          %{name: "r", label: "R", field_type: :rating, position: 1}
        ])

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{n.id}"]))
      |> render_click()

      lv
      |> form("#field-settings-#{n.id}", %{
        field: %{min_value: "1", max_value: "10.5", step: "0.5"}
      })
      |> render_change()

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{r.id}"]))
      |> render_click()

      lv |> form("#field-settings-#{r.id}", %{field: %{max_value: "7"}}) |> render_change()

      by_name = form.id |> CMS.form_fields_for!(authorize?: false) |> Map.new(&{&1.name, &1})

      assert {by_name["n"].min_value, by_name["n"].max_value, by_name["n"].step} ==
               {1.0, 10.5, 0.5}

      assert by_name["r"].max_value == 7.0
    end

    test "switching number -> rating clears the range so it saves", %{conn: conn} do
      admin = authed_user(:admin)

      {form, [n], lv, _html} =
        builder(conn, admin, %{}, [
          %{
            name: "n",
            label: "N",
            field_type: :number,
            min_value: 1.0,
            max_value: 1000.0,
            step: 5.0,
            placeholder: "p",
            default_value: "10"
          }
        ])

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{n.id}"]))
      |> render_click()

      lv
      |> form("#field-settings-#{n.id}", %{
        field: %{field_type: "rating", min_value: "1", max_value: "1000", step: "5"}
      })
      |> render_change()

      updated = form.id |> CMS.form_fields_for!(authorize?: false) |> hd()
      assert updated.field_type == :rating
      assert {updated.min_value, updated.max_value, updated.step} == {nil, nil, nil}
      assert updated.default_value == nil
      assert updated.placeholder == nil
    end

    test "switching select -> text keeps the options and drops the default; text -> checkboxes restores them",
         %{
           conn: conn
         } do
      admin = authed_user(:admin)

      {form, [f], lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "t", label: "T", field_type: :select, options: ["x", "y"], default_value: "x"}
        ])

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{f.id}"]))
      |> render_click()

      lv
      |> form("#field-settings-#{f.id}", %{field: %{field_type: "string", options: "x\ny"}})
      |> render_change()

      updated = form.id |> CMS.form_fields_for!(authorize?: false) |> hd()
      assert updated.field_type == :string
      assert updated.options == ["x", "y"]
      assert updated.default_value == nil

      lv
      |> form("#field-settings-#{f.id}", %{field: %{field_type: "checkboxes"}})
      |> render_change()

      updated = form.id |> CMS.form_fields_for!(authorize?: false) |> hd()
      assert updated.field_type == :checkboxes
      assert updated.options == ["x", "y"]
    end

    test "switching a required field to hidden drops required", %{conn: conn} do
      admin = authed_user(:admin)

      {form, [f], lv, _html} =
        builder(conn, admin, %{}, [%{name: "t", label: "T", field_type: :string, required: true}])

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{f.id}"]))
      |> render_click()

      lv
      |> form("#field-settings-#{f.id}", %{field: %{field_type: "hidden", required: "true"}})
      |> render_change()

      updated = form.id |> CMS.form_fields_for!(authorize?: false) |> hd()
      assert updated.field_type == :hidden
      refute updated.required
    end

    test "duplicating a field copies its range", %{conn: conn} do
      admin = authed_user(:admin)

      {form, [n], lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "n", label: "N", field_type: :number, min_value: 1.0, max_value: 9.0, step: 2.0}
        ])

      lv
      |> element(~s(button[phx-click="duplicate_field"][phx-value-id="#{n.id}"]))
      |> render_click()

      copy = form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.find(&(&1.name == "n_2"))
      assert {copy.min_value, copy.max_value, copy.step} == {1.0, 9.0, 2.0}
    end
  end

  describe "date and time limits" do
    defp open_field(lv, field) do
      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
      |> render_click()
    end

    defp limits(form) do
      [field | _] = CMS.form_fields_for!(form.id, authorize?: false)
      Map.take(field, DateLimits.attributes())
    end

    test "each type shows only the limits it takes", %{conn: conn} do
      {_form, fields, lv, _html} =
        builder(conn, authed_user(:admin), %{time_zone: "Europe/London"}, [
          %{name: "d", label: "D", field_type: :date, position: 0},
          %{name: "t", label: "T", field_type: :time, position: 1},
          %{name: "dt", label: "DT", field_type: :datetime, position: 2},
          %{name: "s", label: "S", field_type: :string, position: 3}
        ])

      for field <- fields do
        open_field(lv, field)

        for name <- DateLimits.attributes() do
          assert has_element?(lv, "#fs-#{name}") ==
                   name in DateLimits.attributes(field.field_type),
                 "#{field.field_type} #{name}"
        end

        assert has_element?(lv, "#fs-no_past-hint", "Europe/London") ==
                 field.field_type in [:date, :datetime]
      end
    end

    test "they save, show on the preview, and can be cleared", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "dt", label: "DT", field_type: :datetime}
        ])

      open_field(lv, field)

      set = %{
        no_past: "true",
        earliest_date: "2099-01-01",
        latest_date: "2099-12-31",
        earliest_time: "09:00",
        latest_time: "17:00",
        slot_minutes: "30"
      }

      lv |> form("#field-settings-#{field.id}", %{field: set}) |> render_change()

      assert limits(form) == %{
               no_past: true,
               earliest_date: ~D[2099-01-01],
               latest_date: ~D[2099-12-31],
               earliest_time: ~T[09:00:00],
               latest_time: ~T[17:00:00],
               slot_minutes: 30
             }

      assert has_element?(lv, ~s(#fs-earliest_time[value="09:00"]))

      assert has_element?(
               lv,
               ~s(input[type="datetime-local"][min="2099-01-01T09:00"][max="2099-12-31T17:00"][step="1800"])
             )

      cleared = Map.new(set, fn {key, _value} -> {key, ""} end)

      lv
      |> form("#field-settings-#{field.id}", %{field: %{cleared | no_past: "false"}})
      |> render_change()

      assert limits(form) == %{
               no_past: false,
               earliest_date: nil,
               latest_date: nil,
               earliest_time: nil,
               latest_time: nil,
               slot_minutes: nil
             }
    end

    test "a refused limit is explained beside its input and not saved", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "t", label: "T", field_type: :time, earliest_time: ~T[09:00:00]}
        ])

      open_field(lv, field)

      for {name, value} <- [{"slot_minutes", "50"}, {"latest_time", "08:00"}] do
        render_change(lv, "update_field", %{
          "_target" => ["field", name],
          "field" => %{"id" => field.id, name => value}
        })

        assert has_element?(lv, "#fs-#{name}-error")
        assert has_element?(lv, ~s(#fs-#{name}[value="#{value}"][aria-invalid="true"]))
      end

      assert %{slot_minutes: nil, latest_time: nil} = limits(form)
    end

    # The first end is refused against the stored other end, and stays on
    # screen; the second must not save without it.
    test "a range moved past its old end is saved as shown", %{conn: conn} do
      for {type, stored, first, second} <- [
            {:time, %{earliest_time: ~T[09:00:00], latest_time: ~T[17:00:00]},
             {"earliest_time", "18:00"}, {"latest_time", "20:00"}},
            {:date, %{earliest_date: ~D[2099-06-01], latest_date: ~D[2099-06-30]},
             {"latest_date", "2099-01-31"}, {"earliest_date", "2099-01-01"}}
          ] do
        {form, [field], lv, _html} =
          builder(conn, authed_user(:admin), %{}, [
            Map.merge(%{name: "f", label: "F", field_type: type}, stored)
          ])

        open_field(lv, field)

        for {name, value} <- [first, second] do
          render_change(lv, "update_field", %{
            "_target" => ["field", name],
            "field" => %{"id" => field.id, name => value}
          })
        end

        for {name, value} <- [first, second] do
          assert DateLimits.text(limits(form)[String.to_existing_atom(name)]) == value
          assert has_element?(lv, ~s(#fs-#{name}[value="#{value}"]))
          refute has_element?(lv, "#fs-#{name}-error")
        end
      end
    end

    test "limits save on leaving the input, not while it is typed", %{conn: conn} do
      {_form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "dt", label: "DT", field_type: :datetime}
        ])

      open_field(lv, field)

      for name <- DateLimits.attributes() -- [:no_past],
          do: assert(has_element?(lv, ~s(#fs-#{name}[phx-debounce="blur"])))
    end

    test "changing the type clears them", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{
            name: "dt",
            label: "DT",
            field_type: :datetime,
            no_past: true,
            earliest_date: ~D[2099-01-01],
            earliest_time: ~T[09:00:00],
            slot_minutes: 30
          }
        ])

      open_field(lv, field)

      lv
      |> form("#field-settings-#{field.id}", %{field: %{field_type: "time"}})
      |> render_change()

      assert [%{field_type: :time}] = CMS.form_fields_for!(form.id, authorize?: false)
      assert Enum.all?(Map.values(limits(form)), &(&1 in [nil, false]))
    end

    test "duplicating a field keeps them", %{conn: conn} do
      attrs = %{no_past: true, earliest_time: ~T[09:00:00], slot_minutes: 30}

      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          Map.merge(%{name: "dt", label: "DT", field_type: :datetime}, attrs)
        ])

      lv
      |> element(~s(button[phx-click="duplicate_field"][phx-value-id="#{field.id}"]))
      |> render_click()

      copy = form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.find(&(&1.name == "dt_2"))
      assert Map.take(copy, Map.keys(attrs)) == attrs
    end

    test "the general tab sets the form's time zone and refuses an unknown one", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()

      save = fn zone ->
        lv
        |> form("section form[phx-submit=save_form]", %{form: %{time_zone: zone}})
        |> render_submit()
      end

      assert save.("Europe/London") =~ "Saved."
      assert CMS.get_form!(form.id, authorize?: false).time_zone == "Europe/London"

      assert save.("London") =~ "Time zone: is not a known time zone"
      assert CMS.get_form!(form.id, authorize?: false).time_zone == "Europe/London"

      save.("")
      assert CMS.get_form!(form.id, authorize?: false).time_zone == nil
    end
  end

  test "drag reorder persists positions", %{conn: conn} do
    admin = authed_user(:admin)

    {form, [a, b, c], lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "one", label: "one", position: 0},
        %{name: "two", label: "two", position: 1},
        %{name: "three", label: "three", position: 2}
      ])

    render_hook(lv, "reorder", %{"order" => [c.id, a.id, b.id]})

    names = form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name)
    assert names == ["three", "one", "two"]
  end

  test "duplicating a field slots the copy right after the original", %{conn: conn} do
    admin = authed_user(:admin)

    {form, [a, _b], lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "email", label: "email", position: 0},
        %{name: "message", label: "message", position: 1}
      ])

    lv
    |> element(~s(button[phx-click="duplicate_field"][phx-value-id="#{a.id}"]))
    |> render_click()

    fields = CMS.form_fields_for!(form.id, authorize?: false)
    assert Enum.map(fields, & &1.name) == ["email", "email_2", "message"]
    # Each its own slot: the copy was created at its original's position, and
    # the order used to leave it there, tied with the original.
    assert Enum.map(fields, &{&1.name, &1.position}) ==
             [{"email", 0}, {"email_2", 1}, {"message", 2}]
  end

  test "deleting a field removes it from the canvas", %{conn: conn} do
    admin = authed_user(:admin)

    {form, [field], lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "email", label: "Email", field_type: :email}
      ])

    lv
    |> element(~s(button[phx-click="delete_field"][phx-value-id="#{field.id}"]))
    |> render_click()

    assert CMS.form_fields_for!(form.id, authorize?: false) == []
  end

  test "the general tab saves form settings, including the submit label", %{conn: conn} do
    {form, [], lv, _html} = builder(conn, authed_user(:admin))

    lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()

    html =
      lv
      |> form("section form[phx-submit=save_form]", %{
        form: %{
          name: "Contact us",
          slug: form.slug,
          description: "Say hi.",
          submit_label: "Send it",
          active: "true"
        }
      })
      |> render_submit()

    assert html =~ "Saved."
    updated = CMS.get_form!(form.id, authorize?: false)
    assert updated.name == "Contact us"
    assert updated.submit_label == "Send it"
    assert updated.description == "Say hi."
  end

  defp save_general(lv, attrs) do
    lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()

    lv
    |> form("section form[phx-submit=save_form]", %{form: attrs})
    |> render_submit()
  end

  describe "changing the slug (#2339)" do
    test "the slug input carries the no-redirect hint", %{conn: conn} do
      {_form, [], lv, _html} = builder(conn, authed_user(:admin))
      lv |> element(~s(#form-builder-tabs button[phx-value-tab="general"])) |> render_click()

      assert has_element?(lv, ~s(#gf-slug[aria-describedby="gf-slug-hint"]))

      assert lv |> element("#gf-slug-hint") |> render() =~
               "Links and embeds that use the old slug stop working"
    end

    test "on an active form, the save names the address that stopped answering",
         %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      new = form.slug <> "-new"

      html = save_general(lv, %{name: form.name, slug: new, active: "true"})

      assert html =~ "Saved. The form&#39;s address is now /forms/#{new}."
      assert html =~ "use /forms/#{form.slug} no longer work"
      assert CMS.get_form!(form.id, authorize?: false).slug == new
    end

    test "deactivating in the same save names only the old address", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      new = form.slug <> "-off"

      html = save_general(lv, %{name: form.name, slug: new, active: "false"})

      assert html =~ "Saved. Links and embed code that use /forms/#{form.slug} no longer work"
      refute html =~ "address is now"
    end

    # An inactive form with a closed message answers at its address (#2264),
    # so its rename breaks links as an active form's does (#3894).
    test "on an inactive form with a closed message, the save names both addresses",
         %{conn: conn} do
      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{active: false, closed_message: "Back in May."})

      new = form.slug <> "-new"
      assert conn |> get("/forms/#{form.slug}") |> html_response(200) =~ "Back in May."

      html = save_general(lv, %{slug: new, active: "false"})

      assert html =~ "Saved. The form&#39;s address is now /forms/#{new}."
      assert html =~ "use /forms/#{form.slug} no longer work"
      assert conn |> get("/forms/#{new}") |> html_response(200) =~ "Back in May."
      assert conn |> get("/forms/#{form.slug}") |> response(404)
    end

    test "clearing the closed message in the same save names only the old address",
         %{conn: conn} do
      # Blank is no message: the save stores nil, and the new address is a 404.
      for blank <- ["", "  \n "] do
        {form, [], lv, _html} =
          builder(conn, authed_user(:admin), %{active: false, closed_message: "Back in May."})

        new = form.slug <> "-new"
        html = save_general(lv, %{slug: new, active: "false", closed_message: blank})

        assert html =~ "Saved. Links and embed code that use /forms/#{form.slug} no longer work"
        refute html =~ "address is now"
        assert conn |> get("/forms/#{new}") |> response(404)
      end
    end

    test "activating a form with a closed message in the same save names both addresses",
         %{conn: conn} do
      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{active: false, closed_message: "Back in May."})

      new = form.slug <> "-new"
      html = save_general(lv, %{slug: new, active: "true"})

      assert html =~ "Saved. The form&#39;s address is now /forms/#{new}."
      assert html =~ "use /forms/#{form.slug} no longer work"
    end

    test "deactivating a form with a closed message in the same save names both addresses",
         %{conn: conn} do
      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{closed_message: "Back in May."})

      new = form.slug <> "-off"
      html = save_general(lv, %{slug: new, active: "false"})

      assert html =~ "Saved. The form&#39;s address is now /forms/#{new}."
      assert html =~ "use /forms/#{form.slug} no longer work"
    end

    test "a form that did not answer before the save breaks no links by gaining an address",
         %{conn: conn} do
      # A whitespace-only message is stored as none, so the form had no page.
      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{active: false, closed_message: "   "})

      assert form.closed_message == nil
      assert conn |> get("/forms/#{form.slug}") |> response(404)

      html = save_general(lv, %{slug: form.slug <> "-on", active: "true"})
      assert html =~ "Saved."
      refute html =~ "no longer work"
    end

    test "on an inactive form without a closed message, or without a slug change, the save just says Saved.",
         %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin), %{active: false})

      html = save_general(lv, %{name: form.name, slug: form.slug <> "-x", active: "false"})
      assert html =~ "Saved."
      refute html =~ "no longer work"

      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      html = save_general(lv, %{name: "Renamed", slug: form.slug, active: "true"})
      assert html =~ "Saved."
      refute html =~ "no longer work"

      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{active: false, closed_message: "Back in May."})

      html = save_general(lv, %{name: "Renamed", slug: form.slug, active: "false"})
      assert html =~ "Saved."
      refute html =~ "no longer work"
    end
  end

  test "the confirmations tab saves the autoresponder settings", %{conn: conn} do
    {form, [field], lv, _html} =
      builder(conn, authed_user(:admin), %{}, [
        %{name: "email", label: "Email", field_type: :email}
      ])

    lv |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"])) |> render_click()

    html = lv |> element("section") |> render()
    assert html =~ "[field:#{field.name}]"
    assert html =~ "[form-name]"

    html =
      lv
      |> form("section form[phx-submit=save_form]", %{
        form: %{
          success_message: "Thanks!",
          autoresponder_enabled: "true",
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "<p>We got it, from [form-name].</p>"
        }
      })
      |> render_submit()

    assert html =~ "Saved."
    updated = CMS.get_form!(form.id, authorize?: false)
    assert updated.autoresponder_enabled == true
    assert updated.autoresponder_subject == "Thanks, [field:email]!"
    assert updated.autoresponder_body == "<p>We got it, from [form-name].</p>"
  end

  test "the confirmations tab lists only the tokens it may repeat, and says why",
       %{conn: conn} do
    {form, _fields, lv, _html} =
      builder(conn, authed_user(:admin), %{}, [
        %{name: "email", label: "Email", field_type: :email},
        %{name: "message", label: "Message", field_type: :text},
        %{name: "topic", label: "Topic", field_type: :select, options: ["a"]}
      ])

    lv |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"])) |> render_click()

    tokens = lv |> element("#cf-ar-tokens") |> render()
    assert tokens =~ "[form-name], [field:email], [field:topic]"
    refute tokens =~ "field:message"

    assert lv |> element("#cf-ar-tokens-why") |> render() =~
             "Text a visitor typed is never repeated"

    refute has_element?(lv, "#cf-ar-withheld")
    assert has_element?(lv, "#cf-ar-email-token")

    html =
      lv
      |> form("section form[phx-submit=save_form]", %{
        form: %{
          autoresponder_enabled: "true",
          autoresponder_subject: "Thanks",
          autoresponder_body: "You wrote [field:message]"
        }
      })
      |> render_submit()

    assert html =~ "[field:message] can&#39;t be used"
    refute html =~ "unknown token"
    refute CMS.get_form!(form.id, authorize?: false).autoresponder_enabled
  end

  test "the confirmations tab names a saved token that is now sent empty", %{conn: conn} do
    admin = authed_user(:admin)

    {form, _fields, _lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "email", label: "Email", field_type: :email},
        %{name: "message", label: "Message", field_type: :text}
      ])

    # Saved by a release that still accepted the token.
    Ash.Seed.update!(form, %{
      autoresponder_enabled: true,
      autoresponder_subject: "Thanks",
      autoresponder_body: "To [field:email]: [field:message]"
    })

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    lv |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"])) |> render_click()

    notice = lv |> element("#cf-ar-withheld") |> render()
    assert notice =~ "uses [field:message]"
    refute notice =~ "field:email"

    lv
    |> form("section form[phx-submit=save_form]", %{
      form: %{autoresponder_body: "To [field:email]"}
    })
    |> render_submit()

    refute has_element?(lv, "#cf-ar-withheld")
  end

  test "an email field dragged before the one the confirmation names goes back, saying why",
       %{conn: conn} do
    admin = authed_user(:admin)

    {form, [email, work], _lv, _html} =
      builder(conn, admin, %{}, [
        %{name: "email", label: "Email", field_type: :email, position: 0},
        %{name: "work", label: "Work", field_type: :email, position: 1}
      ])

    CMS.update_form!(
      form,
      %{
        autoresponder_enabled: true,
        autoresponder_subject: "Thanks",
        autoresponder_body: "To [field:email]"
      },
      actor: admin
    )

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    html = render_hook(lv, "reorder", %{"order" => [work.id, email.id]})

    assert html =~ "Couldn&#39;t save the new order, so nothing was moved"
    assert html =~ "the autoresponder uses [field:email], and only the form&#39;s first email"

    # The canvas is a new node, showing the saved order.
    assert {at_email, _} = :binary.match(html, "canvas-field-name-#{email.id}")
    assert {at_work, _} = :binary.match(html, "canvas-field-name-#{work.id}")
    assert at_email < at_work

    assert Enum.map(CMS.form_fields_for!(form.id, authorize?: false), & &1.name) ==
             ["email", "work"]
  end

  test "the confirmations tab rejects an unknown token", %{conn: conn} do
    {form, [], lv, _html} = builder(conn, authed_user(:admin))

    lv |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"])) |> render_click()

    html =
      lv
      |> form("section form[phx-submit=save_form]", %{
        form: %{
          autoresponder_enabled: "true",
          autoresponder_subject: "Hi [field:nope]",
          autoresponder_body: "body"
        }
      })
      |> render_submit()

    assert html =~ "unknown token"
    updated = CMS.get_form!(form.id, authorize?: false)
    assert updated.autoresponder_enabled == false
  end

  describe "the public address in the header (#2138)" do
    test "an active form links its public page, and Preview opens it", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      url = KilnCMSWeb.Tenant.base_url(nil) <> "/forms/#{form.slug}"

      assert has_element?(lv, ~s(a#form-public-url[href="#{url}"][target="_blank"]), url)
      assert has_element?(lv, ~s(a.btn[href="#{url}"]), "Preview")
      refute render(lv) =~ "/forms/#{form.slug}/embed"

      # The address it shows is one that answers.
      assert build_conn() |> get(URI.parse(url).path) |> html_response(200) =~ "Contact"
    end

    test "an inactive form shows no address and says why", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin), %{active: false})

      assert has_element?(lv, "p#form-public-url", "Not public while inactive.")
      refute has_element?(lv, "a#form-public-url")
      refute has_element?(lv, "a.btn", "Preview")
      refute render(lv) =~ "/forms/#{form.slug}"
    end
  end

  test "the embed tab shows a copyable snippet", %{conn: conn} do
    {form, [], lv, _html} = builder(conn, authed_user(:admin))

    html = lv |> element(~s(#form-builder-tabs button[phx-value-tab="embed"])) |> render_click()

    assert html =~ "/embed.js"
    assert html =~ "data-kiln-form=&quot;#{form.slug}&quot;"
    assert lv |> render_hook("copied", %{}) =~ "Embed code copied to clipboard."

    # `config/test.exs` configures an allowlist, so the panel names it and the
    # closed-default warning stays hidden. Pins the polarity of the `:if` — an
    # inverted guard would otherwise tell every correctly-configured operator
    # that cross-site embedding is off (#562).
    assert html =~ "https://embedder.test"
    refute html =~ "Cross-site embedding is off"
  end

  describe "what the Embed tab says an inactive form's embed shows (#3984)" do
    @not_found "#form-embed-not-found"
    @closed_message "#form-embed-closed-message"

    test "nothing for an active form", %{conn: conn} do
      {_form, [], lv, _html} = builder(conn, authed_user(:admin), %{closed_message: "Back soon."})
      open_embed_tab(lv)

      refute has_element?(lv, @not_found)
      refute has_element?(lv, @closed_message)
    end

    test "“Form not found” without a closed message, as the embed does", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin), %{active: false})
      open_embed_tab(lv)

      assert has_element?(lv, @not_found, "the embed shows “Form not found”")
      refute has_element?(lv, @closed_message)

      assert build_conn() |> get("/forms/#{form.slug}/embed") |> html_response(404) =~
               "Form not found"
    end

    test "the closed message when it has one, as the embed does", %{conn: conn} do
      {form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{active: false, closed_message: "Back in spring."})

      open_embed_tab(lv)

      assert has_element?(
               lv,
               @closed_message,
               "This form is inactive — the embed shows your message while closed."
             )

      refute has_element?(lv, @not_found)

      assert build_conn() |> get("/forms/#{form.slug}/embed") |> html_response(200) =~
               "Back in spring."
    end

    test "in French", %{conn: conn} do
      {_form, [], lv, _html} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{"locale" => "fr"})
        |> builder(authed_user(:admin), %{active: false})

      open_embed_tab(lv)
      assert has_element?(lv, @not_found, "Ce formulaire est inactif")
    end

    defp open_embed_tab(lv),
      do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="embed"])) |> render_click()
  end

  test "the embed snippet points at the org's own host on a tenant subdomain (#557)",
       %{conn: conn} do
    admin = authed_user(:admin)

    org =
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Embed Org",
        slug: "embed-org-#{System.unique_integer([:positive])}",
        status: :active
      })

    slug = "fb-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(%{name: "Contact", slug: slug}, actor: admin, tenant: org)

    host = "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"

    {:ok, lv, _html} =
      %{conn | host: host} |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")

    html = lv |> element(~s(#form-builder-tabs button[phx-value-tab="embed"])) |> render_click()

    # The snippet renders inside a `value="..."` attribute, so `<`/`"` are
    # HTML-entity-escaped (matches the sibling "copyable snippet" test above).
    base_url = KilnCMSWeb.Tenant.base_url(org)
    assert html =~ "src=&quot;#{base_url}/embed.js&quot;"
    refute html =~ "src=&quot;http://localhost:4000/embed.js&quot;"
  end

  test "the entries tab lists and deletes submissions", %{conn: conn} do
    admin = authed_user(:admin)
    {form, [], lv, _html} = builder(conn, admin)

    submission =
      CMS.create_form_submission!(
        %{form_id: form.id, data: %{"email" => "visitor@example.com"}},
        authorize?: false
      )

    html = lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
    assert html =~ "visitor@example.com"

    lv
    |> element(~s(button[phx-click="delete_submission"][phx-value-id="#{submission.id}"]))
    |> render_click()

    assert CMS.recent_form_submissions!(form.id, authorize?: false) == []
  end

  test "the entries tab shows a checkboxes list and a decimal as text (#2261)", %{conn: conn} do
    admin = authed_user(:admin)
    {form, [], lv, _html} = builder(conn, admin)

    CMS.create_form_submission!(
      %{form_id: form.id, data: %{"topics" => ["red", "blue"], "amount" => 2.5}},
      authorize?: false
    )

    html = lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
    assert html =~ "red, blue"
    assert html =~ "2.5"
  end

  describe "entries moderation (#477)" do
    test "shows a status badge and score, and can filter by status", %{conn: conn} do
      admin = authed_user(:admin)
      {form, [], lv, _html} = builder(conn, admin)

      CMS.create_form_submission!(
        %{form_id: form.id, data: %{"message" => "Hi there"}},
        authorize?: false
      )

      spam =
        CMS.create_form_submission!(
          %{
            form_id: form.id,
            data: %{"message" => "Buy now http://a.co http://b.co http://c.co"},
            fill_time_ms: 100
          },
          authorize?: false
        )

      html =
        lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

      assert html =~ "Hi there"
      assert html =~ "Buy now"
      assert html =~ "Spam"

      filtered = render_click(lv, "filter_status", %{"status" => "spam"})
      refute filtered =~ "Hi there"
      assert filtered =~ "Buy now"

      # And the other direction: filtering to "new" hides the spam one.
      filtered_new = render_click(lv, "filter_status", %{"status" => "new"})
      assert filtered_new =~ "Hi there"
      refute filtered_new =~ "Buy now"

      reloaded = CMS.get_form_submission!(spam.id, authorize?: false)
      assert reloaded.status == :spam
    end

    test "mark as spam / mark as reviewed flip status from the entry itself", %{conn: conn} do
      admin = authed_user(:admin)
      {form, [], lv, _html} = builder(conn, admin)

      submission =
        CMS.create_form_submission!(
          %{form_id: form.id, data: %{"message" => "Hi there"}},
          authorize?: false
        )

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

      html =
        lv
        |> element(~s(button[phx-click="mark_submission_spam"][phx-value-id="#{submission.id}"]))
        |> render_click()

      assert html =~ "Spam"
      assert CMS.get_form_submission!(submission.id, authorize?: false).status == :spam

      html =
        lv
        |> element(
          ~s(button[phx-click="mark_submission_reviewed"][phx-value-id="#{submission.id}"])
        )
        |> render_click()

      assert html =~ "Reviewed"
      assert CMS.get_form_submission!(submission.id, authorize?: false).status == :reviewed
    end

    test "bulk-marking the selected submissions as reviewed", %{conn: conn} do
      admin = authed_user(:admin)
      {form, [], lv, _html} = builder(conn, admin)

      s1 =
        CMS.create_form_submission!(%{form_id: form.id, data: %{"a" => "1"}}, authorize?: false)

      s2 =
        CMS.create_form_submission!(%{form_id: form.id, data: %{"a" => "2"}}, authorize?: false)

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
      selected_html = render_click(lv, "select_all_visible", %{})
      assert selected_html =~ "2 selected"

      html = render_click(lv, "bulk_mark_reviewed", %{})

      refute html =~ "2 selected"
      refute html =~ ~s(phx-click="bulk_mark_reviewed")
      assert CMS.get_form_submission!(s1.id, authorize?: false).status == :reviewed
      assert CMS.get_form_submission!(s2.id, authorize?: false).status == :reviewed
    end

    test "the CSV export link is present and admin-gated at the controller", %{conn: conn} do
      admin = authed_user(:admin)
      {form, [], lv, _html} = builder(conn, admin)

      html =
        lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

      assert html =~ ~s(/editor/forms/#{form.id}/entries/export.csv)
    end

    test "deleting a selected row drops it from the selection instead of leaving it stale", %{
      conn: conn
    } do
      admin = authed_user(:admin)
      {form, [], lv, _html} = builder(conn, admin)

      s1 =
        CMS.create_form_submission!(%{form_id: form.id, data: %{"a" => "1"}}, authorize?: false)

      CMS.create_form_submission!(%{form_id: form.id, data: %{"a" => "2"}}, authorize?: false)

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
      selected_html = render_click(lv, "select_all_visible", %{})
      assert selected_html =~ "2 selected"

      html =
        lv
        |> element(~s(button[phx-click="delete_submission"][phx-value-id="#{s1.id}"]))
        |> render_click()

      # One selected row is gone: the count drops rather than staying stale,
      # and a bulk action afterward can't silently target the deleted id.
      assert html =~ "1 selected"
      refute html =~ "2 selected"
    end
  end

  test "the public form renders placeholder, default, width and submit label", %{conn: conn} do
    admin = authed_user(:admin)

    form =
      CMS.create_form!(
        %{name: "Contact", slug: "fb-public", submit_label: "Send it"},
        actor: admin
      )

    CMS.create_form_field!(
      %{
        form_id: form.id,
        name: "email",
        label: "Email",
        field_type: :email,
        placeholder: "you@company.com",
        default_value: "hi@example.com",
        width: :half
      },
      actor: admin
    )

    html =
      conn
      |> get("/forms/#{form.slug}/embed")
      |> html_response(200)

    assert html =~ ~s(placeholder="you@company.com")
    assert html =~ ~s(value="hi@example.com")
    assert html =~ "sm:col-span-3"
    assert html =~ "Send it"
  end

  describe "renaming a field and refused edits (#2139)" do
    # Opens the options panel for `field`, returning the panel's form selector.
    defp open_settings(lv, field) do
      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
      |> render_click()

      "#field-settings-#{field.id}"
    end

    # A browser's change event: the whole panel's values, plus the one input
    # that changed in `_target`.
    defp change(lv, selector, field, overrides, target) do
      values =
        Map.merge(
          %{"label" => field.label, "name" => field.name, "field_type" => "string"},
          overrides
        )

      lv
      |> form(selector, %{field: values})
      |> render_change(%{"_target" => ["field", target]})
    end

    defp reload(form), do: form.id |> CMS.form_fields_for!(authorize?: false) |> hd()

    test "a rename saves, shows on the canvas, and says Saved", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      selector = open_settings(lv, field)
      html = change(lv, selector, field, %{"name" => "name"}, "name")

      assert reload(form).name == "name"
      assert lv |> element("#canvas-field-name-#{field.id}") |> render() =~ "name"
      refute lv |> element("#canvas-field-name-#{field.id}") |> render() =~ "string"
      assert lv |> element("#fs-name") |> render() =~ ~s(value="name")
      assert html =~ ~r/id="field-settings-status"[^>]*>\s*<span[^>]*>Saved\./

      # No entries yet, so there is nothing to say about stranded ones.
      refute lv |> element("#field-settings-status") |> render() =~ "already received"
    end

    test "the Save button (and Enter) saves the whole panel", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      selector = open_settings(lv, field)
      assert lv |> element("#{selector} button[type=submit]") |> has_element?()

      html =
        lv
        |> form(selector, %{
          field: %{label: "Your name", name: "name", field_type: "string", width: "half"}
        })
        |> render_submit()

      updated = reload(form)
      assert updated.name == "name"
      assert updated.label == "Your name"
      assert updated.width == :half
      assert html =~ "Saved."
    end

    test "an invalid name is refused inline and the typed value stays", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "Bad Name!"}, "name")

      assert reload(form).name == "string"

      input = lv |> element("#fs-name") |> render()
      assert input =~ ~s(value="Bad Name!")
      assert input =~ ~s(aria-invalid="true")
      assert input =~ ~s(aria-describedby="fs-name-hint fs-name-error")

      assert lv |> element("#fs-name-error") |> render() =~
               "must be lowercase letters, digits and underscores"

      # The refusal is inline, not a flash the admin has to notice.
      refute render(lv) =~ ~s(id="flash-error")
      refute lv |> element("#field-settings-status") |> render() =~ "Saved."

      # Another input still saves while the name error stands.
      change(lv, selector, field, %{"name" => "Bad Name!", "label" => "Full name"}, "label")

      updated = reload(form)
      assert updated.label == "Full name"
      assert updated.name == "string"
      assert lv |> element("#fs-name") |> render() =~ ~s(value="Bad Name!")
      assert lv |> element("#fs-name-error") |> has_element?()
      assert lv |> element("#field-settings-status") |> render() =~ "Saved."

      # Fixing the name clears the error.
      change(lv, selector, field, %{"name" => "full_name", "label" => "Full name"}, "name")

      assert reload(form).name == "full_name"
      refute lv |> element("#fs-name-error") |> has_element?()
      refute lv |> element("#fs-name") |> render() =~ "aria-invalid"
    end

    test "a name another field already uses is refused inline", %{conn: conn} do
      {form, [field, _email], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string, position: 0},
          %{name: "email", label: "Email", field_type: :email, position: 1}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "email"}, "name")

      assert form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name) ==
               ["string", "email"]

      assert lv |> element("#fs-name") |> render() =~ ~s(value="email")
      assert lv |> element("#fs-name-error") |> render() =~ "has already been taken"
    end

    test "selecting another field drops the refused value and its error", %{conn: conn} do
      {_form, [field, other], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string, position: 0},
          %{name: "email", label: "Email", field_type: :email, position: 1}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "Bad Name!"}, "name")
      assert lv |> element("#fs-name-error") |> has_element?()

      open_settings(lv, other)
      refute lv |> element("#fs-name-error") |> has_element?()
      assert lv |> element("#fs-name") |> render() =~ ~s(value="email")

      open_settings(lv, field)
      assert lv |> element("#fs-name") |> render() =~ ~s(value="string")
      refute lv |> element("#fs-name-error") |> has_element?()
    end

    test "a held options error does not outlive a type switch", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "topic", label: "Topic", field_type: :select, options: ["a", "b"]}
        ])

      selector = open_settings(lv, field)
      base = %{"field_type" => "select"}

      html = change(lv, selector, field, Map.put(base, "options", ""), "options")
      assert html =~ "a select field must list at least one option"

      change(lv, selector, field, %{"field_type" => "string"}, "field_type")
      html = change(lv, selector, field, base, "field_type")

      refute html =~ "a select field must list at least one option"
      assert reload(form).options == ["a", "b"]
      assert lv |> element("#fs-options") |> render() =~ "a\nb"
    end

    test "an error on an input with no error slot still reaches the admin", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "topic", label: "Topic", field_type: :string}
        ])

      selector = open_settings(lv, field)

      # A tampered whole-panel save: `width` is a select whose values the
      # browser limits, so it has no error slot; the bad name has one. The
      # name error shows inline, and the width error must not be dropped.
      lv
      |> form(selector, %{
        field: %{"label" => "Topic", "name" => "Bad Name!", "field_type" => "string"}
      })
      |> render_submit(%{"field" => %{"width" => "huge"}})

      html = render(lv)
      assert html =~ ~s(id="fs-name-error")
      assert html =~ ~s(id="flash-error")
      assert reload(form).width == :full
      assert reload(form).name == "topic"
    end

    # `count` submissions of `form` whose data carries `key`.
    defp entries!(form, count, key, opts \\ []) do
      for n <- 1..count//1 do
        CMS.create_form_submission!(
          %{form_id: form.id, data: %{key => "value #{n}"}},
          Keyword.put(opts, :authorize?, false)
        )
      end
    end

    defp status(lv), do: lv |> element("#field-settings-status") |> render()

    test "renaming a field with entries counts those that keep the old key, and Entries flags it",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 3, "string")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")

      assert status(lv) =~ "3 entries already received keep the old key “string”."

      CMS.create_form_submission!(%{form_id: form.id, data: %{"name" => "Linus"}},
        authorize?: false
      )

      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

      [new_one | old_ones] = CMS.recent_form_submissions!(form.id, authorize?: false)
      assert new_one.data == %{"name" => "Linus"}

      # The new entry sits under the field's current label and name …
      refute has_element?(lv, "#submission-#{new_one.id}-orphaned")

      # … the old ones under "renamed or removed", by their raw key.
      for old <- old_ones do
        orphaned = lv |> element("#submission-#{old.id}-orphaned") |> render()
        assert orphaned =~ "From a renamed or removed field"
        assert orphaned =~ "string"
      end

      html = render(lv)
      assert html =~ "value 1"
      assert html =~ "Linus"
    end

    test "the entries can be renamed too, on request (#2344)", %{conn: conn} do
      admin = authed_user(:admin)

      {form, [field], lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 2, "string")

      CMS.create_form_submission!(
        %{form_id: form.id, data: %{"string" => "kept", "name" => "x"}},
        authorize?: false
      )

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")

      button = element(lv, ~s(#rename-entry-keys button[phx-click="rename_entry_keys"]))
      assert render(button) =~ "Rename the key in these 3 entries too"

      render_click(button)

      assert status(lv) =~ "Renamed the key “string” to “name” in 2 entries."
      assert status(lv) =~ "1 entry already had a value under “name” and keeps “string”."
      refute has_element?(lv, "#rename-entry-keys")

      data = form.id |> CMS.recent_form_submissions!(authorize?: false) |> Enum.map(& &1.data)

      assert Enum.count(data, &(&1 == %{"name" => "value 1"} or &1 == %{"name" => "value 2"})) ==
               2

      assert %{"string" => "kept", "name" => "x"} in data

      assert [event] =
               KilnCMS.Security.list_events!(%{type: :org_setting_changed, actor_id: admin.id},
                 authorize?: false
               )

      assert event.metadata == %{
               "setting" => "form_entries",
               "updated" => 2,
               "from" => "string",
               "to" => "name"
             }
    end

    test "when every entry already holds the new key, nothing is said to be renamed (#2344)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      CMS.create_form_submission!(
        %{form_id: form.id, data: %{"string" => "kept", "name" => "x"}},
        authorize?: false
      )

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")
      lv |> element(~s(#rename-entry-keys button)) |> render_click()

      refute status(lv) =~ "Renamed the key"
      assert status(lv) =~ "1 entry already had a value under “name” and keeps “string”."
    end

    test "no rename button without entries under the old key, nor after another save (#2344)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")
      refute has_element?(lv, "#rename-entry-keys")

      entries!(form, 1, "name")
      change(lv, selector, reload(form), %{"name" => "title"}, "name")
      assert has_element?(lv, "#rename-entry-keys")

      change(lv, selector, reload(form), %{"label" => "Title"}, "label")
      refute has_element?(lv, "#rename-entry-keys")
    end

    test "a rename that no longer stands is refused and rewrites nothing (#2344)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 1, "string")
      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")

      # Another admin renames the field again before the click.
      CMS.update_form_field!(reload(form), %{name: "other"}, authorize?: false)

      lv |> element(~s(#rename-entry-keys button)) |> render_click()

      assert render(lv) =~ "The entries were not changed"
      refute has_element?(lv, "#rename-entry-keys")

      assert [%{data: %{"string" => "value 1"}}] =
               CMS.recent_form_submissions!(form.id, authorize?: false)
    end

    test "entries received before the field existed are not said to keep its old key (#2345)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 2, "message")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")

      assert status(lv) =~ "Saved."
      refute status(lv) =~ "already received"
    end

    test "one entry under the old key is counted in the singular (#2345)", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 1, "string")
      entries!(form, 1, "message")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")

      assert status(lv) =~ "1 entry already received keeps the old key “string”."
    end

    test "the next save that changes something clears the notice; one that changes nothing keeps it (#2345)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 1, "string")

      selector = open_settings(lv, field)
      renamed = %{field | name: "name"}
      change(lv, selector, field, %{"name" => "name"}, "name")
      assert status(lv) =~ "1 entry already received"

      # A debounce resending the name already stored is not a change.
      change(lv, selector, renamed, %{}, "name")
      assert status(lv) =~ "1 entry already received keeps the old key “string”."

      change(lv, selector, renamed, %{"label" => "Your name"}, "label")
      assert reload(form).label == "Your name"
      assert status(lv) =~ "Saved."
      refute status(lv) =~ "already received"
    end

    test "renaming back says nothing about entries under the name it leaves (#2345)",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Single line text", field_type: :string}
        ])

      entries!(form, 2, "string")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")
      assert status(lv) =~ "2 entries already received keep the old key “string”."

      change(lv, selector, %{field | name: "name"}, %{"name" => "string"}, "name")
      assert reload(form).name == "string"
      assert status(lv) =~ "Saved."
      refute status(lv) =~ "already received"
    end

    test "a refused save keeps the notice (#2345)", %{conn: conn} do
      org = KilnCMS.OrgFixtures.org("fb-rename-refused")
      user = authed_user(:editor)

      membership =
        Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
          user_id: user.id,
          organization_id: org.id,
          role: :admin
        })

      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-rr-#{System.unique_integer([:positive])}"},
          actor: user,
          tenant: org
        )

      field =
        CMS.create_form_field!(
          %{form_id: form.id, name: "string", label: "Text", field_type: :string},
          actor: user,
          tenant: org
        )

      entries!(form, 1, "string", tenant: org)

      {:ok, lv, _html} =
        conn |> org_conn(org) |> log_in(user) |> live(~p"/editor/forms/#{form.id}")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")
      assert status(lv) =~ "1 entry already received keeps the old key “string”."

      Ash.Seed.update!(membership, %{role: :editor})

      html = change(lv, selector, %{field | name: "name"}, %{"label" => "Your name"}, "label")
      assert html =~ "You don&#39;t have permission to edit form fields."
      assert status(lv) =~ "1 entry already received keeps the old key “string”."
    end

    test "a condition save clears the notice (#2345)", %{conn: conn} do
      {form, [_topic, field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "topic", label: "Topic", field_type: :select, options: ["a", "b"], position: 0},
          %{name: "string", label: "Text", field_type: :string, position: 1}
        ])

      entries!(form, 1, "string")

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "name"}, "name")
      assert status(lv) =~ "1 entry already received"

      lv |> element("#field-condition-#{field.id} button", "Add a condition") |> render_click()

      assert Enum.find(CMS.form_fields_for!(form.id, authorize?: false), &(&1.id == field.id)).condition
      refute status(lv) =~ "already received"
    end

    test "the machine-name hint links to how renaming works (#2345)", %{conn: conn} do
      {_form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "string", label: "Text", field_type: :string}
        ])

      open_settings(lv, field)
      link = lv |> element("#fs-name-hint a#fs-name-docs") |> render()

      assert link =~
               ~s(href="#{KilnCMSWeb.CoreComponents.docs_url("forms.md#edit-and-rename-form-fields")}")

      assert link =~ ~s(target="_blank")
      assert link =~ ~s(rel="noopener")
      assert link =~ "How renaming works"
    end

    test "an editor cannot update a form field", %{conn: _conn} do
      admin = authed_user(:admin)

      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-ed-#{System.unique_integer()}"},
          actor: admin
        )

      field =
        CMS.create_form_field!(
          %{form_id: form.id, name: "string", label: "Text", field_type: :string},
          actor: admin
        )

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.update_form_field(field, %{name: "name"}, actor: authed_user(:editor))

      assert reload(form).name == "string"
    end

    # The builder over a form whose autoresponder is already set up: the
    # template may only name fields that exist, so the fields come first.
    defp autoresponder_builder(conn, admin, names, autoresponder) do
      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-ar-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      fields =
        for {name, position} <- Enum.with_index(names) do
          type = if position == 0, do: :email, else: :string

          CMS.create_form_field!(
            %{form_id: form.id, name: name, label: name, field_type: type, position: position},
            actor: admin
          )
        end

      form = CMS.update_form!(form, autoresponder, actor: admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
      {form, fields, lv}
    end

    test "a rename carries the autoresponder's tokens, and the Confirmations tab shows it (#2343)",
         %{conn: conn} do
      {form, [field], lv} =
        autoresponder_builder(conn, authed_user(:admin), ["email"], %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "<p>Sent to [field:email].</p>"
        })

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "address", "field_type" => "email"}, "name")

      status = lv |> element("#field-settings-status") |> render()
      assert status =~ "The autoresponder now uses [field:address] where it used [field:email]."
      # No entries, so nothing about stranded keys.
      refute status =~ "already received"

      stored = CMS.get_form!(form.id, authorize?: false)
      assert stored.autoresponder_subject == "Thanks, [field:address]!"
      assert stored.autoresponder_body == "<p>Sent to [field:address].</p>"

      lv
      |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"]))
      |> render_click()

      assert lv |> element(~s(input[name="form[autoresponder_subject]"])) |> render() =~
               ~s(value="Thanks, [field:address]!")

      body = lv |> element(~s(textarea[name="form[autoresponder_body]"])) |> render()
      assert body =~ "[field:address]"
      refute body =~ "[field:email]"
    end

    test "a rename the autoresponder does not use says nothing about it", %{conn: conn} do
      {_form, [_email, field], lv} =
        autoresponder_builder(conn, authed_user(:admin), ["email", "message"], %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "b"
        })

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "note"}, "name")

      status = lv |> element("#field-settings-status") |> render()
      assert status =~ "Saved."
      refute status =~ "autoresponder"
    end

    test "deleting a field the autoresponder uses is refused with the reason (#2343)",
         %{conn: conn} do
      {form, [field], lv} =
        autoresponder_builder(conn, authed_user(:admin), ["email"], %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "b"
        })

      html =
        lv
        |> element(~s(button[phx-click="delete_field"][phx-value-id="#{field.id}"]))
        |> render_click()

      assert html =~
               "The autoresponder uses [field:email]: remove it from the Confirmations template first."

      assert has_element?(lv, "#canvas-field-name-#{field.id}")

      assert form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name) == [
               "email"
             ]
    end

    test "a French admin is told why the delete was refused in French (#2561)",
         %{conn: conn} do
      {_form, [field], lv} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{"locale" => "fr"})
        |> autoresponder_builder(authed_user(:admin), ["email"], %{
          autoresponder_enabled: true,
          autoresponder_subject: "Merci, [field:email] !",
          autoresponder_body: "b"
        })

      html =
        lv
        |> element(~s(button[phx-click="delete_field"][phx-value-id="#{field.id}"]))
        |> render_click()

      assert html =~
               "La réponse automatique utilise [field:email] : retirez-le d’abord du modèle de l’onglet Confirmations."

      refute html =~ "remove it from the Confirmations template"
      assert has_element?(lv, "#canvas-field-name-#{field.id}")
    end

    test "the Confirmations tab says what renames and deletes do to its tokens (#2561)",
         %{conn: conn} do
      {_form, _fields, lv} =
        autoresponder_builder(conn, authed_user(:admin), ["email"], %{
          autoresponder_enabled: false
        })

      lv
      |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"]))
      |> render_click()

      assert lv |> element("#cf-ar-token-hint") |> render() =~
               "Renaming a field updates its token here; a field used here can&#39;t be deleted while confirmations are on."
    end

    test "a Spanish admin's refused Confirmations save is in Spanish (#2561)", %{conn: conn} do
      {form, _fields, lv} =
        conn
        |> Phoenix.ConnTest.init_test_session(%{"locale" => "es"})
        |> autoresponder_builder(authed_user(:admin), ["email"], %{autoresponder_enabled: false})

      lv
      |> element(~s(#form-builder-tabs button[phx-value-tab="confirmations"]))
      |> render_click()

      assert lv |> element("#cf-ar-token-hint") |> render() =~
               "Renombrar un campo actualiza su token aquí"

      html =
        lv
        |> form("section form[phx-submit=save_form]", %{
          form: %{
            autoresponder_enabled: "true",
            autoresponder_subject: "Hola [field:nope]",
            autoresponder_body: "b"
          }
        })
        |> render_submit()

      assert html =~
               "token(s) desconocido(s) [field:nope] — admitidos: [form-name], [field:email]"

      refute html =~ "unknown token"
      # Without Ash's English prefix and raw attribute name (#3859).
      refute html =~ "Invalid value provided"
      refute html =~ "autoresponder_subject:"
      refute CMS.get_form!(form.id, authorize?: false).autoresponder_enabled
    end
  end

  describe "a default that pre-selects nothing (#2718)" do
    # A field an older release saved with a default that matches none of its
    # options (the actions refuse it now, so it is seeded).
    defp unmatched_builder(conn, admin, attrs) do
      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-dv-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      field =
        Ash.Seed.seed!(
          KilnCMS.CMS.FormField,
          Map.merge(
            %{
              form_id: form.id,
              name: "colour",
              label: "Colour",
              field_type: :select,
              options: ["red", "blue"],
              default_value: "Red",
              position: 0
            },
            attrs
          )
        )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
      {form, field, lv}
    end

    test "is flagged in the field's settings until fixed", %{conn: conn} do
      {form, field, lv} = unmatched_builder(conn, authed_user(:admin), %{})

      selector = open_settings(lv, field)

      assert lv |> element("#fs-default-unmatched") |> render() =~
               "Default matches no option: “Red” pre-selects nothing."

      assert lv |> element("#fs-default") |> render() =~
               ~s(aria-describedby="fs-default-unmatched fs-default-hint")

      html =
        change(
          lv,
          selector,
          field,
          %{"field_type" => "select", "options" => "red\nblue", "default_value" => "red"},
          "default_value"
        )

      assert html =~ "Saved."
      assert reload(form).default_value == "red"
      refute has_element?(lv, "#fs-default-unmatched")
    end

    test "a rating says which star counts it takes", %{conn: conn} do
      {_form, field, lv} =
        unmatched_builder(conn, authed_user(:admin), %{
          field_type: :rating,
          options: [],
          max_value: 4.0,
          default_value: "7"
        })

      open_settings(lv, field)

      assert lv |> element("#fs-default-unmatched") |> render() =~
               "Default matches no rating: “7” pre-selects nothing. Use a whole number of stars from 1 to 4, or clear it."
    end

    test "a label edit still saves", %{conn: conn} do
      {form, field, lv} = unmatched_builder(conn, authed_user(:admin), %{})

      selector = open_settings(lv, field)

      html =
        change(
          lv,
          selector,
          field,
          %{
            "field_type" => "select",
            "options" => "red\nblue",
            "default_value" => "Red",
            "label" => "Color"
          },
          "label"
        )

      assert html =~ "Saved."
      assert %{label: "Color", default_value: "Red"} = reload(form)
    end

    test "a new default that matches no option is refused inline, the stored one kept",
         %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "size", label: "Size", field_type: :radio, options: ["S", "M"]}
        ])

      selector = open_settings(lv, field)

      change(
        lv,
        selector,
        field,
        %{"field_type" => "radio", "options" => "S\nM", "default_value" => "m"},
        "default_value"
      )

      assert lv |> element("#fs-default_value-error") |> render() =~
               "must match one of the options exactly"

      assert reload(form).default_value == nil
      refute has_element?(lv, "#fs-default-unmatched")
    end

    test "a copy of the field goes without the default, saying so", %{conn: conn} do
      {form, field, lv} = unmatched_builder(conn, authed_user(:admin), %{})

      html =
        lv
        |> element(~s(button[phx-click="duplicate_field"][phx-value-id="#{field.id}"]))
        |> render_click()

      assert html =~
               "The copy was made without the default value “Red”, which pre-selects nothing."

      assert [%{name: "colour", default_value: "Red"}, %{name: "colour_2", default_value: nil}] =
               CMS.form_fields_for!(form.id, authorize?: false)
    end
  end

  describe "a legacy field named like the honeypot (#2267)" do
    # The builder over a form that has a `website` field from before the name
    # was reserved (the create action refuses it now, so it is seeded), after
    # an ordinary one.
    defp legacy_builder(conn, admin, name \\ "website") do
      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-hp-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      email =
        CMS.create_form_field!(
          %{form_id: form.id, name: "email", label: "Email", field_type: :email, position: 0},
          actor: admin
        )

      legacy =
        Ash.Seed.seed!(KilnCMS.CMS.FormField, %{
          form_id: form.id,
          name: name,
          label: "Legacy",
          field_type: :string,
          position: 1
        })

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
      {form, email, legacy, lv}
    end

    defp names(form),
      do: form.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(& &1.name)

    test "is flagged on the canvas and in its settings, until renamed", %{conn: conn} do
      {form, email, legacy, lv} = legacy_builder(conn, authed_user(:admin))

      assert lv |> element("#canvas-field-reserved-#{legacy.id}") |> render() =~ "Reserved name"
      refute has_element?(lv, "#canvas-field-reserved-#{email.id}")

      selector = open_settings(lv, legacy)

      assert lv |> element("#fs-name-reserved") |> render() =~
               "is reserved for spam protection: a visitor who fills this field"

      assert lv |> element("#fs-name") |> render() =~
               ~s(aria-describedby="fs-name-reserved fs-name-hint")

      change(lv, selector, legacy, %{"name" => "site_url"}, "name")

      assert names(form) == ["email", "site_url"]
      refute has_element?(lv, "#canvas-field-reserved-#{legacy.id}")
      refute has_element?(lv, "#fs-name-reserved")
      assert lv |> element("#fs-name") |> render() =~ ~s(aria-describedby="fs-name-hint")
    end

    test "a label edit saves", %{conn: conn} do
      {form, _email, legacy, lv} = legacy_builder(conn, authed_user(:admin))

      selector = open_settings(lv, legacy)
      html = change(lv, selector, legacy, %{"label" => "Homepage"}, "label")

      assert html =~ "Saved."

      assert [_email, %{name: "website", label: "Homepage"}] =
               CMS.form_fields_for!(form.id, authorize?: false)
    end

    test "a reorder persists every position", %{conn: conn} do
      {form, email, legacy, lv} = legacy_builder(conn, authed_user(:admin))

      render_hook(lv, "reorder", %{"order" => [legacy.id, email.id]})

      assert names(form) == ["website", "email"]
    end

    test "typing the name into a field is refused inline, the draft kept", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "url", label: "Website", field_type: :url}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "website", "field_type" => "url"}, "name")

      assert names(form) == ["url"]
      assert lv |> element("#fs-name") |> render() =~ ~s(value="website")
      assert lv |> element("#fs-name-error") |> render() =~ "is reserved for spam protection"
      # Only a stored name is flagged, not a refused draft.
      refute has_element?(lv, "#fs-name-reserved")
    end
  end

  describe "a legacy field named locale (#2716)" do
    test "is flagged on the canvas and in its settings, saying why", %{conn: conn} do
      {form, email, legacy, lv} = legacy_builder(conn, authed_user(:admin), "locale")

      assert lv |> element("#canvas-field-reserved-#{legacy.id}") |> render() =~ "Reserved name"
      refute has_element?(lv, "#canvas-field-reserved-#{email.id}")

      selector = open_settings(lv, legacy)
      note = lv |> element("#fs-name-reserved") |> render()

      assert note =~ "is reserved for the submission&#39;s language"
      refute note =~ "spam protection"

      change(lv, selector, legacy, %{"name" => "language"}, "name")

      assert names(form) == ["email", "language"]
      refute has_element?(lv, "#canvas-field-reserved-#{legacy.id}")
      refute has_element?(lv, "#fs-name-reserved")
    end

    test "a retype is refused inline, saying why", %{conn: conn} do
      {form, _email, legacy, lv} = legacy_builder(conn, authed_user(:admin), "locale")

      selector = open_settings(lv, legacy)
      change(lv, selector, legacy, %{"name" => "locale", "field_type" => "text"}, "field_type")

      assert [_email, %{name: "locale", field_type: :string}] =
               CMS.form_fields_for!(form.id, authorize?: false)

      assert lv |> element("#fs-name-error") |> render() =~
               "is reserved for the submission&#39;s language"
    end

    test "typing the name into a field is refused inline, saying why", %{conn: conn} do
      {form, [field], lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "language", label: "Language", field_type: :string}
        ])

      selector = open_settings(lv, field)
      change(lv, selector, field, %{"name" => "locale"}, "name")

      assert names(form) == ["language"]
      assert lv |> element("#fs-name") |> render() =~ ~s(value="locale")

      error = lv |> element("#fs-name-error") |> render()
      assert error =~ "is reserved for the submission&#39;s language"
      refute error =~ "spam protection"
      refute has_element?(lv, "#fs-name-reserved")
    end
  end

  describe "default value hints (#2269)" do
    test "choice types and rating say what a default does, wired to the input",
         %{conn: conn} do
      {_form, fields, lv, _html} =
        builder(conn, authed_user(:admin), %{}, [
          %{name: "sel", label: "Sel", field_type: :select, options: ["a"], position: 0},
          %{name: "rad", label: "Rad", field_type: :radio, options: ["a"], position: 1},
          %{name: "box", label: "Box", field_type: :checkboxes, options: ["a"], position: 2},
          %{name: "stars", label: "Stars", field_type: :rating, position: 3},
          %{name: "yes", label: "Yes", field_type: :boolean, position: 4},
          %{name: "at", label: "At", field_type: :time, position: 5},
          %{name: "slot", label: "Slot", field_type: :datetime, position: 6},
          %{name: "str", label: "Str", field_type: :string, position: 7}
        ])

      [sel, rad, box, stars, yes, at, slot, str] = fields

      for {field, hint} <- [
            {sel, "Must match one of the options exactly to pre-select it."},
            {rad, "Must match one of the options exactly to pre-select it."},
            {box, "Must match one of the options exactly; that one box starts checked."},
            {stars, "A whole number of stars, from 1 to the maximum, to pre-select that rating."},
            {yes, "Use &quot;true&quot; to pre-check the box."},
            {at, "A 24-hour time, like 14:30"},
            {slot, "like 2026-12-01T14:30"}
          ] do
        lv
        |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
        |> render_click()

        assert lv |> element("#fs-default-hint") |> render() =~ hint, field.name
        assert has_element?(lv, ~s(#fs-default[aria-describedby="fs-default-hint"])), field.name
      end

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{str.id}"]))
      |> render_click()

      refute has_element?(lv, "#fs-default-hint")
      refute has_element?(lv, "#fs-default[aria-describedby]")
    end
  end

  describe "messages and hints (#3275)" do
    test "a refused embed origin is one sentence naming it, ending in a single period",
         %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      lv |> element(~s(#form-builder-tabs button[phx-value-tab="embed"])) |> render_click()

      lv
      |> form(~s(section form[phx-submit="save_form"]), %{
        "form" => %{"embed_mode" => "list", "embed_origins" => "https://ok.test, *"}
      })
      |> render_submit()

      flash = lv |> element("#flash-error") |> render()

      assert flash =~ "&quot;*&quot; is not an allowed CSP source."
      assert flash =~ "the policy this list extends."
      refute flash =~ "the policy this list extends.."
      # The shared formatter: no "; " join and no Splode bread crumbs.
      [_, text] = Regex.run(~r{<p>(.*?)</p>}s, flash)
      refute text |> String.replace(["&quot;", "&#39;"], "'") =~ "; "
      refute flash =~ "Error returned from"
      assert CMS.get_form!(form.id, authorize?: false).embed_origins == nil
    end

    test "a refused field write says the admin may not edit form fields", %{conn: conn} do
      org = KilnCMS.OrgFixtures.org("fb-demoted")
      user = authed_user(:editor)

      membership =
        Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
          user_id: user.id,
          organization_id: org.id,
          role: :admin
        })

      form =
        CMS.create_form!(%{name: "Contact", slug: "fb-dm-#{System.unique_integer([:positive])}"},
          actor: user,
          tenant: org
        )

      {:ok, lv, _html} =
        conn |> org_conn(org) |> log_in(user) |> live(~p"/editor/forms/#{form.id}")

      Ash.Seed.update!(membership, %{role: :editor})

      html =
        lv
        |> element(~s(button[phx-click="add_field"][phx-value-type="string"]))
        |> render_click()

      assert html =~ "You don&#39;t have permission to edit form fields."
      assert CMS.form_fields_for!(form.id, authorize?: false, tenant: org) == []
    end

    test "the canvas says a drop saves the order, once there are two fields to order",
         %{conn: conn} do
      admin = authed_user(:admin)
      {_form, [], lv, _html} = builder(conn, admin)
      refute has_element?(lv, "#canvas-drag-hint")

      {_form, [_one], lv, _html} =
        builder(conn, admin, %{}, [%{name: "one", label: "One", position: 0}])

      refute has_element?(lv, "#canvas-drag-hint")

      {_form, [_one, _two], lv, _html} =
        builder(conn, admin, %{}, [
          %{name: "one", label: "One", position: 0},
          %{name: "two", label: "Two", position: 1}
        ])

      assert lv |> element("#canvas-drag-hint") |> render() =~
               "Drag a field by its arrows to reorder; the order saves as you drop."
    end
  end

  describe "the Entries mail hint (#3027)" do
    defp entries(lv) do
      lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()
    end

    defp submit!(form) do
      CMS.create_form_submission!(%{form_id: form.id, data: %{"message" => "Hi"}},
        authorize?: false
      )
    end

    test "says marking spam or deleting cancels pending mail on a form that sends it",
         %{conn: conn} do
      admin = authed_user(:admin)
      slug = "fb-#{System.unique_integer([:positive])}"

      form =
        CMS.create_form!(%{name: "Contact", slug: slug, notify_email: "team@example.com"},
          actor: admin
        )

      submit!(form)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
      entries(lv)

      hint = lv |> element("#entries-mail-hint") |> render()
      assert hint =~ ~s(role="note")

      assert hint =~
               "Marking an entry spam, or deleting it, before its notification or " <>
                 "confirmation email is sent cancels that email."
    end

    test "is not shown on a form that sends no mail", %{conn: conn} do
      {form, [], lv, _html} = builder(conn, authed_user(:admin))
      submit!(form)
      entries(lv)

      refute has_element?(lv, "#entries-mail-hint")
    end

    test "is not shown before there are entries", %{conn: conn} do
      {_form, [], lv, _html} =
        builder(conn, authed_user(:admin), %{notify_email: "team@example.com"})

      entries(lv)

      refute has_element?(lv, "#entries-mail-hint")
    end
  end
end
