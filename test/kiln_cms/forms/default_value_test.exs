defmodule KilnCMS.Forms.DefaultValueTest do
  @moduledoc """
  A choice or rating field's `default_value` (#2718): the public form only
  pre-selects an exact option, or a star count from 1 to the field's stars, so
  `KilnCMS.CMS.Validations.FormFieldConfig` refuses any other default whenever
  the default, the options, the type or the star count changes. A row an older
  release saved with such a default is flagged, not refused: its other edits
  still save, and a copy of it goes without the default.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormField
  alias KilnCMS.CMS.Validations.FormFieldConfig
  alias KilnCMS.Forms

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "dv-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form!(actor) do
    CMS.create_form!(%{name: "T", slug: "dv-#{System.unique_integer([:positive])}"}, actor: actor)
  end

  defp create(actor, attrs) do
    form = form!(actor)

    CMS.create_form_field(
      Map.merge(%{form_id: form.id, name: "f", label: "F", position: 0}, attrs),
      actor: actor
    )
  end

  defp field!(actor, attrs) do
    assert {:ok, field} = create(actor, attrs)
    field
  end

  # A row from before the rule, written underneath the actions.
  defp legacy!(attrs) do
    form = form!(admin())

    Ash.Seed.seed!(
      FormField,
      Map.merge(%{form_id: form.id, name: "f", label: "F", position: 0}, attrs)
    )
  end

  defp refusal({:error, %Ash.Error.Invalid{errors: errors}}) do
    assert [%{field: :default_value} = error] = errors
    Exception.message(error)
  end

  defp reload(field), do: field.form_id |> CMS.form_fields_for!(authorize?: false) |> hd()

  describe "a choice field's default" do
    for type <- [:select, :radio, :checkboxes] do
      @type_under_test type

      test "#{type}: must be one of the options, spelled exactly" do
        actor = admin()
        base = %{field_type: @type_under_test, options: ["Red", "Green", "a, b"]}

        assert {:ok, %{default_value: "Green"}} =
                 create(actor, Map.put(base, :default_value, "Green"))

        assert {:ok, %{default_value: "a, b"}} =
                 create(actor, Map.put(base, :default_value, "a, b"))

        for bad <- ["green", "Gree", "Red, Green", "Purple"] do
          assert refusal(create(actor, Map.put(base, :default_value, bad))) =~
                   "must match one of the options exactly"
        end
      end

      test "#{type}: a blank default is always allowed" do
        actor = admin()
        base = %{field_type: @type_under_test, options: ["Red"]}

        assert {:ok, %{default_value: nil}} = create(actor, base)
        assert {:ok, %{default_value: nil}} = create(actor, Map.put(base, :default_value, ""))
      end
    end
  end

  describe "a rating's default" do
    test "is a whole number of stars from 1 to five when the stars are unset" do
      actor = admin()

      for good <- ~w(1 3 5) do
        assert {:ok, %{default_value: ^good}} =
                 create(actor, %{field_type: :rating, default_value: good})
      end

      for bad <- ~w(0 6 3.5 03 three -1) do
        assert refusal(create(actor, %{field_type: :rating, default_value: bad})) =~
                 "must be a whole number from 1 to 5"
      end
    end

    test "counts to the field's own stars" do
      actor = admin()

      assert {:ok, _} = create(actor, %{field_type: :rating, max_value: 7.0, default_value: "7"})

      assert refusal(create(actor, %{field_type: :rating, max_value: 3.0, default_value: "4"})) =~
               "must be a whole number from 1 to 3"
    end
  end

  test "other types take any default" do
    actor = admin()

    assert {:ok, _} = create(actor, %{field_type: :string, default_value: "anything"})
    assert {:ok, _} = create(actor, %{field_type: :boolean, default_value: "maybe"})
  end

  describe "a change that would leave the default matching nothing is refused" do
    test "removing or respelling the option it names" do
      actor = admin()

      field =
        field!(actor, %{field_type: :select, options: ["Red", "Green"], default_value: "Red"})

      assert refusal(CMS.update_form_field(field, %{options: ["Green"]}, actor: actor)) =~
               "must match one of the options exactly"

      assert refusal(CMS.update_form_field(field, %{options: ["red", "Green"]}, actor: actor)) =~
               "must match one of the options exactly"

      assert %{options: ["Red", "Green"], default_value: "Red"} = reload(field)
    end

    test "editing the default itself" do
      actor = admin()
      field = field!(actor, %{field_type: :radio, options: ["Red"]})

      assert refusal(CMS.update_form_field(field, %{default_value: "Blue"}, actor: actor)) =~
               "must match one of the options exactly"

      assert {:ok, %{default_value: "Red"}} =
               CMS.update_form_field(field, %{default_value: "Red"}, actor: actor)
    end

    test "lowering a rating's stars below it" do
      actor = admin()
      field = field!(actor, %{field_type: :rating, max_value: 8.0, default_value: "7"})

      assert refusal(CMS.update_form_field(field, %{max_value: 5.0}, actor: actor)) =~
               "must be a whole number from 1 to 5"

      assert %{max_value: 8.0, default_value: "7"} = reload(field)
    end

    test "retyping a text field whose default is no option, never clearing it" do
      actor = admin()
      field = field!(actor, %{field_type: :string, options: ["Red"], default_value: "hello"})

      assert refusal(CMS.update_form_field(field, %{field_type: :select}, actor: actor)) =~
               "must match one of the options exactly"

      assert %{field_type: :string, default_value: "hello"} = reload(field)

      assert {:ok, %{field_type: :select, default_value: nil}} =
               CMS.update_form_field(field, %{field_type: :select, default_value: nil},
                 actor: actor
               )
    end
  end

  describe "a default an older release saved" do
    test "is flagged by default_value_matches?/1" do
      refute FormFieldConfig.default_value_matches?(
               legacy!(%{field_type: :select, options: ["red"], default_value: "Red"})
             )

      refute FormFieldConfig.default_value_matches?(
               legacy!(%{field_type: :rating, default_value: "9"})
             )

      assert FormFieldConfig.default_value_matches?(
               legacy!(%{field_type: :select, options: ["red"], default_value: "red"})
             )

      assert FormFieldConfig.default_value_matches?(
               legacy!(%{field_type: :string, default_value: "anything"})
             )

      assert FormFieldConfig.default_value_matches?(
               legacy!(%{field_type: :select, options: ["red"]})
             )
    end

    test "doesn't block a label edit, a required toggle or a reorder" do
      actor = admin()
      field = legacy!(%{field_type: :select, options: ["red", "blue"], default_value: "Red"})

      assert {:ok, field} = CMS.update_form_field(field, %{label: "Colour"}, actor: actor)
      assert {:ok, field} = CMS.update_form_field(field, %{required: true}, actor: actor)
      assert {:ok, field} = CMS.update_form_field(field, %{position: 3}, actor: actor)

      assert %{label: "Colour", required: true, position: 3, default_value: "Red"} = reload(field)
    end

    test "is checked again once its options change" do
      actor = admin()
      field = legacy!(%{field_type: :select, options: ["red", "blue"], default_value: "Red"})

      assert refusal(CMS.update_form_field(field, %{options: ["red", "green"]}, actor: actor)) =~
               "must match one of the options exactly"

      assert {:ok, %{options: ["Red", "green"]}} =
               CMS.update_form_field(field, %{options: ["Red", "green"]}, actor: actor)
    end

    test "is left out of a copy's attributes" do
      legacy = legacy!(%{field_type: :select, options: ["red"], default_value: "Red"})
      assert %{default_value: nil, options: ["red"]} = Forms.copyable_field_attrs(legacy)

      good = legacy!(%{field_type: :select, options: ["red"], default_value: "red"})
      assert %{default_value: "red"} = Forms.copyable_field_attrs(good)
    end
  end
end
