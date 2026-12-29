defmodule KilnCMS.Forms.StepsTest do
  @moduledoc """
  Multi-step forms (#2266) below the web layer: how page breaks group a form's
  fields into steps, what a page break refuses, that no condition can use one,
  and that the readers of a form's answers (the submission pipeline, the
  autoresponder's tokens, the entry limits) never see one.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Logic
  alias KilnCMS.Types.UnknownAtom

  import KilnCMS.FormFixtures, only: [admin: 0, form!: 0, form!: 1]

  defp f(name, type \\ :string, extra \\ %{}),
    do: Map.merge(%{name: name, label: String.upcase(name), field_type: type}, extra)

  defp break(name, label, help \\ nil),
    do: %{name: name, label: label, help_text: help, field_type: :page_break}

  defp step_names(steps),
    do: Enum.map(steps, &{&1.title, Enum.map(&1.fields, fn x -> x.name end)})

  describe "Logic.steps/1" do
    test "a form with no page break is one untitled step" do
      assert step_names(Logic.steps([f("a"), f("b")])) == [{nil, ["a", "b"]}]
    end

    test "each page break opens a step titled by its label and described by its help text" do
      steps = Logic.steps([f("a"), break("step_1", "About you", "Who you are"), f("b"), f("c")])

      assert step_names(steps) == [{nil, ["a"]}, {"About you", ["b", "c"]}]
      assert Enum.at(steps, 1).description == "Who you are"
      assert hd(steps).description == nil
    end

    test "a break at the start titles the first step; one at the end or after another adds nothing" do
      fields = [
        break("step_1", "Start"),
        f("a"),
        break("step_2", "Empty"),
        break("step_3", "Second"),
        f("b"),
        break("step_4", "Trailing")
      ]

      assert step_names(Logic.steps(fields)) == [{"Start", ["a"]}, {"Second", ["b"]}]
    end

    test "a step of hidden fields only joins the step before, or the next at the start" do
      fields = [
        break("step_1", "Intro"),
        f("utm", :hidden),
        break("step_2", "Contact"),
        f("name"),
        break("step_3", "Tracking"),
        f("ref", :hidden)
      ]

      assert step_names(Logic.steps(fields)) == [{"Contact", ["utm", "name", "ref"]}]
      assert step_names(Logic.steps([f("utm", :hidden)])) == [{nil, ["utm"]}]
    end

    test "a blank title or description reads as none" do
      [_, step] = Logic.steps([f("a"), break("step_1", "  ", ""), f("b")])
      assert step.title == nil
      assert step.description == nil
    end

    test "no input field means no step, and unknown types are skipped" do
      assert Logic.steps([]) == []
      assert Logic.steps([break("step_1", "Only")]) == []

      unknown = %{name: "later", label: "Later", field_type: %UnknownAtom{value: "signature"}}
      assert step_names(Logic.steps([f("a"), unknown])) == [{nil, ["a"]}]
    end
  end

  describe "Logic.input_fields/1" do
    test "leaves out page breaks and unknown types, in order" do
      unknown = %{name: "later", field_type: %UnknownAtom{value: "signature"}}
      fields = [f("a"), break("step_1", "Two"), unknown, f("b")]

      assert Enum.map(Logic.input_fields(fields), & &1.name) == ["a", "b"]
      # `known_fields/1` still keeps the break: the renderer needs it.
      assert Enum.map(Logic.known_fields(fields), & &1.name) == ["a", "step_1", "b"]
    end

    test "a page break never takes a condition and is never a field a rule may name" do
      refute Logic.conditionable?(:page_break)
      refute Logic.op_allowed?("eq", :page_break)
      refute Logic.op_allowed?("not_empty", :page_break)

      # A stored rule naming a break (written by hand) is not applied: the
      # field stays shown, with no condition.
      rule = %{"field" => "step_1", "op" => "empty"}

      pairs =
        Logic.effective_all([
          f("a"),
          break("step_1", "Two"),
          f("b", :string, %{condition: %{action: :hide, rule: rule}})
        ])

      assert Enum.map(pairs, &elem(&1, 1)) == [nil, nil, nil]
    end
  end

  describe "a page break row" do
    setup do
      %{actor: admin(), form: form!()}
    end

    defp create(form, attrs, actor),
      do: CMS.create_form_field(Map.merge(%{form_id: form.id, position: 5}, attrs), actor: actor)

    defp message(error), do: Exception.message(error)

    test "saves with a title and a description", %{form: form, actor: actor} do
      assert {:ok, field} = create(form, break("step_1", "About you", "A few questions"), actor)
      assert field.field_type == :page_break
    end

    test "refuses required, options, placeholder, default, a range and a condition",
         %{form: form, actor: actor} do
      for {extra, text} <- [
            {%{required: true}, "a page break can't be required"},
            {%{options: ["A"]}, "a page break has no options"},
            {%{placeholder: "x"}, "a page break has no placeholder"},
            {%{default_value: "x"}, "a page break has no default value"},
            {%{min_value: 1.0}, "a page break has no range"},
            {%{condition: %{action: :show, rule: %{"field" => "email", "op" => "not_empty"}}},
             "a page break can't have a condition"}
          ] do
        assert {:error, error} = create(form, Map.merge(break("step_1", "Two"), extra), actor)
        assert message(error) =~ text
      end
    end

    test "is never retyped into a field, nor a field into one", %{form: form, actor: actor} do
      {:ok, pb} = create(form, break("step_1", "Two"), actor)
      {:ok, note} = create(form, f("note", :string, %{position: 6}), actor)

      for {field, type} <- [{pb, :string}, {note, :page_break}] do
        assert {:error, error} = CMS.update_form_field(field, %{field_type: type}, actor: actor)
        assert message(error) =~ "can't be changed into each other"
      end

      assert {:ok, _} = CMS.update_form_field(pb, %{label: "Renamed", position: 9}, actor: actor)
    end

    test "keeps the machine-name rules", %{form: form, actor: actor} do
      assert {:ok, _} = create(form, break("step_1", "Two"), actor)
      assert {:error, _} = create(form, break("step_1", "Again"), actor)
      assert {:error, _} = create(form, break("Step 1", "Bad name"), actor)
    end

    test "no condition can name one", %{form: form, actor: actor} do
      {:ok, _} = create(form, break("step_1", "Two"), actor)

      rule = %{"field" => "step_1", "op" => "not_empty"}

      assert {:error, error} =
               create(
                 form,
                 f("later", :string, %{position: 9, condition: %{action: :show, rule: rule}}),
                 actor
               )

      assert message(error) =~ "which is a page break"
    end

    test "a field another field's condition names can't become one", %{form: form, actor: actor} do
      {:ok, topic} = create(form, f("topic", :string, %{position: 1}), actor)
      rule = %{"field" => "topic", "op" => "not_empty"}

      {:ok, _} =
        create(
          form,
          f("later", :string, %{position: 9, condition: %{action: :show, rule: rule}}),
          actor
        )

      # Refused either way: no field becomes a page break.
      assert {:error, _} = CMS.update_form_field(topic, %{field_type: :page_break}, actor: actor)
      refute Logic.op_allowed?("not_empty", :page_break)
    end
  end

  describe "readers of a form's answers" do
    setup do
      actor = admin()
      form = form!(%{max_entries_per_email: 1})

      {:ok, _} =
        CMS.create_form_field(
          Map.merge(break("step_1", "More"), %{form_id: form.id, position: 5}),
          actor: actor
        )

      {:ok, _} =
        CMS.create_form_field(
          %{form_id: form.id, name: "note", label: "Note", field_type: :string, position: 6},
          actor: actor
        )

      %{form: Forms.get_active(form.slug)}
    end

    test "a submission stores the answers and nothing under the page break's name", %{form: form} do
      assert {:ok, submission} =
               Forms.submit(form, %{"email" => "a@example.com", "note" => "hi", "step_1" => "x"})

      assert submission.data == %{"email" => "a@example.com", "note" => "hi"}
    end

    test "the per-email limit still finds the email field across steps", %{form: form} do
      assert {:ok, _} = Forms.submit(form, %{"email" => "b@example.com", "note" => "1"})
      assert {:error, %{"email" => _}} = Forms.submit(form, %{"email" => "b@example.com"})
    end

    test "the autoresponder has no token for a page break", %{form: form} do
      names =
        form.fields |> Forms.Autoresponder.definitions("Contact", false) |> Kiln.Tokens.names()

      assert "field:email" in names
      refute "field:step_1" in names
    end

    test "a form with page breaks and no condition is not conditional", %{form: form} do
      refute Forms.conditional?(form)
    end

    test "an autoresponder template can't name a page break", %{form: form} do
      assert {:error, error} =
               CMS.update_form(
                 form,
                 %{
                   autoresponder_enabled: true,
                   autoresponder_subject: "Thanks",
                   autoresponder_body: "Hi [field:step_1]"
                 },
                 actor: admin()
               )

      assert Exception.message(error) =~ "step_1"
    end

    test "duplicating the form keeps its page breaks in place", %{form: form} do
      {:ok, %{copy: copy}} = Forms.Duplicate.run(form, actor: admin())

      # Past policies: what the copy stored, not who may read it.
      types =
        copy.id |> CMS.form_fields_for!(authorize?: false) |> Enum.map(&{&1.name, &1.field_type})

      assert types == [{"email", :email}, {"step_1", :page_break}, {"note", :string}]
    end
  end
end
