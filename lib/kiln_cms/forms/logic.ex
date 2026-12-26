defmodule KilnCMS.Forms.Logic do
  @moduledoc """
  Which fields of a public form apply to a submission (#2262): the fields
  this release knows, and which of them are shown given the answers so far.

  ## Known fields

  `KilnCMS.CMS.FormField.field_type` is a `KilnCMS.Types.KnownAtom`, so a
  row a newer release wrote with a type this one lacks loads as a
  `KilnCMS.Types.UnknownAtom`. `known_fields/1` leaves such a row out, and
  every reader of a form's fields goes through it: the submission pipeline,
  the renderer, the headless schema, the CSV export, the autoresponder and
  the builder.

  ## Input fields and steps

  A `:page_break` row (#2266) is a known type but not an input: it splits the
  form into steps. `input_fields/1` is `known_fields/1` without page breaks,
  and is what every reader of a form's *answers* goes through: the
  submission pipeline, the autoresponder, the entry limits, the CSV export,
  the Entries tab and the condition editor. A page break takes no condition
  and can never be named by one. `steps/1` groups the input fields under
  their page breaks for the public form and the headless schema.

  ## Conditions

  A field may carry a `KilnCMS.CMS.FormFieldCondition`: show (or hide) it
  while a `KilnCMS.CMS.Conditions` rule holds. The rule is evaluated by that
  module, the one custom fields use, and in the browser by its twin
  (`assets/js/conditions.js`, through `assets/js/form_logic.js`). This module
  only adds the ordering layer, held to
  `test/support/fixtures/form_visibility_cases.json` on both sides:

    1. Fields are evaluated in form order (`position`, then `name`).
    2. A rule may name only strictly earlier fields, so there is no cycle.
    3. The values a rule sees are those of earlier **shown** fields only: a
       hidden field's value is dropped, so a rule naming it sees it empty.
       That is what makes chains work.
    4. `:show` shows the field while the rule holds; `:hide` hides it while
       the rule holds.
    5. **Fail shown.** A condition this release can't apply leaves its field
       shown, with its own `required`: a rule with a broken shape, one that
       names a field that is missing or not earlier, an action it doesn't
       know, or a condition on a field type that takes none (`:hidden`).
       `effective/2` answers `nil` for it, so it is never rendered or put
       in the schema either.

  A field hidden by its condition is not required, and its value is never
  stored, sent to the webhook or shown to the spam checks.
  """

  alias KilnCMS.CMS.Conditions
  alias KilnCMS.CMS.FormField
  alias KilnCMS.Types.UnknownAtom

  @type condition :: %{action: :show | :hide, rule: Conditions.rule()}

  # A condition decides whether the visitor is asked at all, so a field the
  # visitor never sees (`:hidden`) takes none. It may still be named by one.
  @unconditional_types [:hidden, :page_break]

  # Which operators each field type's value can meaningfully be tested with
  # (`op_allowed?/2`). `eq`, `neq`, `empty` and `not_empty` fit every type.
  # `:time` and `:datetime` take only those four: `Conditions` (and its
  # browser twin) orders neither a time of day nor a datetime without
  # seconds, so `gt`/`lt` on them would never hold. `:file` (#2263) takes only
  # `empty` and `not_empty`: a rule may ask whether a file was chosen, and
  # nothing about it.
  @ordered_types [:integer, :number, :rating, :date]
  @text_types [:string, :text, :email, :phone, :url, :select, :radio, :checkboxes, :hidden]
  @in_types [:select, :radio, :checkboxes, :integer, :rating]
  @choice_types [:select, :radio, :checkboxes]

  @doc "Whether this release knows `field`'s type."
  @spec known?(map()) :: boolean()
  def known?(%{field_type: %UnknownAtom{}}), do: false
  def known?(%{field_type: type}) when is_atom(type), do: type in FormField.field_types()
  def known?(_field), do: false

  @doc """
  `fields` without the ones whose type this release doesn't know, in the
  order given.
  """
  @spec known_fields([map()]) :: [map()]
  def known_fields(fields) when is_list(fields), do: Enum.filter(fields, &known?/1)

  @doc "Whether `field` is a page break (#2266), which splits the form into steps."
  @spec page_break?(map()) :: boolean()
  def page_break?(%{field_type: :page_break}), do: true
  def page_break?(_field), do: false

  @doc """
  `fields` without page breaks and without the rows whose type this release
  doesn't know: the fields a visitor answers, in the order given.
  """
  @spec input_fields([map()]) :: [map()]
  def input_fields(fields) when is_list(fields),
    do: Enum.filter(fields, &(known?(&1) and not page_break?(&1)))

  @typedoc "One step of a form: its page break's title and description, and its fields."
  @type step :: %{title: String.t() | nil, description: String.t() | nil, fields: [map()]}

  @doc """
  The steps of a form whose `fields` (in form order) are split by page breaks
  (#2266).

  The fields before the first page break are the first step, with no title.
  Each page break opens a step, titled by its `label` and described by its
  `help_text`. A step with no field the visitor sees is left out, so a page
  break at the very start titles the first step, and one at the end, or right
  after another, adds nothing. A `:hidden` field is never seen: one in a step
  with nothing else joins the step before it (or the next, at the start), so
  every step has something to show and every field still belongs to one. A
  form with no page break is one step; one with no input field has none. Rows
  this release doesn't know are skipped.
  """
  @spec steps([map()]) :: [step()]
  def steps(fields) when is_list(fields) do
    first = %{title: nil, description: nil, fields: []}

    {done, current} =
      fields
      |> known_fields()
      |> Enum.reduce({[], first}, fn
        %{field_type: :page_break} = break, {done, current} ->
          {[current | done],
           %{
             title: blank_nil(break.label),
             description: blank_nil(Map.get(break, :help_text)),
             fields: []
           }}

        field, {done, current} ->
          {done, %{current | fields: [field | current.fields]}}
      end)

    [current | done]
    |> Enum.reverse()
    |> Enum.map(&%{&1 | fields: Enum.reverse(&1.fields)})
    |> fold_unseen()
  end

  # Steps with no field the visitor sees give their (hidden) fields to the
  # step before, or, before the first seen step, to the next one.
  defp fold_unseen(steps) do
    {kept, carried} =
      Enum.reduce(steps, {[], []}, fn step, {kept, carried} ->
        cond do
          Enum.any?(step.fields, &(&1.field_type != :hidden)) ->
            {[%{step | fields: carried ++ step.fields} | kept], []}

          kept == [] ->
            {kept, carried ++ step.fields}

          true ->
            [last | rest] = kept
            {[%{last | fields: last.fields ++ step.fields} | rest], carried}
        end
      end)

    case {Enum.reverse(kept), carried} do
      # Only hidden fields: one untitled step still holds them.
      {[], [_ | _]} -> [%{title: nil, description: nil, fields: carried}]
      {steps, _none} -> steps
    end
  end

  defp blank_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_nil(_value), do: nil

  @doc "Whether a field of `type` may carry a condition."
  @spec conditionable?(term()) :: boolean()
  def conditionable?(type),
    do: type in FormField.field_types() and type not in @unconditional_types

  @doc """
  Whether operator `op` (a string) can test the value of a field of `type`:
  `gt`/`lt` need a number, rating or date; the text operators a text or
  choice field; `in` a choice or whole-number field. A file field (#2263)
  can only be tested for `empty` and `not_empty`.
  """
  @spec op_allowed?(String.t(), term()) :: boolean()
  def op_allowed?(_op, :page_break), do: false
  def op_allowed?(op, :file), do: op in ["empty", "not_empty"]
  def op_allowed?(op, type) when op in ["gt", "lt"], do: type in @ordered_types
  def op_allowed?("in", type), do: type in @in_types

  def op_allowed?(op, type) when is_binary(op) do
    if op in Conditions.text_ops(),
      do: type in @text_types,
      else: op in Conditions.ops() and type in FormField.field_types()
  end

  def op_allowed?(_op, _type), do: false

  @doc """
  `field`'s condition as `%{action, rule}` (rule normalized), or `nil` when it
  has none. Read from a `KilnCMS.CMS.FormFieldCondition` or a plain map with
  atom or string keys. An action this release doesn't know comes back as
  `:unknown`.
  """
  @spec stored(map()) :: %{action: :show | :hide | :unknown, rule: term()} | nil
  def stored(%{condition: condition}) when is_map(condition) do
    %{
      action: action(fetch(condition, :action)),
      rule: Conditions.normalize(fetch(condition, :rule))
    }
  end

  def stored(_field), do: nil

  defp fetch(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp action(action) when action in [:show, "show"], do: :show
  defp action(action) when action in [:hide, "hide"], do: :hide
  defp action(_unknown), do: :unknown

  @doc """
  The condition this release applies to `field`, given the names of the
  known fields before it (`earlier`, a `MapSet`), or `nil` for none: no
  condition, or one it can't apply (rule 5 above).
  """
  @spec effective(map(), MapSet.t(String.t())) :: condition() | nil
  def effective(field, earlier) do
    with %{action: action, rule: rule} when action in [:show, :hide] <- stored(field),
         true <- conditionable?(Map.get(field, :field_type, :string)),
         :ok <- Conditions.check_shape(rule),
         true <- Enum.all?(Conditions.references(rule), &MapSet.member?(earlier, &1)) do
      %{action: action, rule: rule}
    else
      _none_or_unusable -> nil
    end
  end

  @doc """
  `effective/2` for each of `fields` (known fields, in form order), as
  `[{field, condition | nil}]`. A page break (#2266) never has one, and is
  never among the fields a later rule may name.
  """
  @spec effective_all([map()]) :: [{map(), condition() | nil}]
  def effective_all(fields) do
    {pairs, _earlier} =
      Enum.map_reduce(fields, MapSet.new(), fn
        %{field_type: :page_break} = field, earlier ->
          {{field, nil}, earlier}

        field, earlier ->
          {{field, effective(field, earlier)}, MapSet.put(earlier, field.name)}
      end)

    pairs
  end

  @doc "Whether any of `fields` has a condition this release applies."
  @spec conditional?([map()]) :: boolean()
  def conditional?(fields), do: Enum.any?(effective_all(fields), &(elem(&1, 1) != nil))

  @doc """
  Whether a field with `condition` (from `effective/2`) is shown, given
  `scope`: the values of the earlier shown fields.
  """
  @spec shown?(condition() | nil, Conditions.scope()) :: boolean()
  def shown?(nil, _scope), do: true
  def shown?(%{action: :show, rule: rule}, scope), do: Conditions.evaluate(rule, scope)
  def shown?(%{action: :hide, rule: rule}, scope), do: not Conditions.evaluate(rule, scope)

  @doc """
  Which of `fields` (known fields, in form order) are shown for `values` (a
  map of field name to the value sent): `%{name => shown?}`. A hidden field's
  value is left out of what later rules see.
  """
  @spec visibility([map()], map()) :: %{String.t() => boolean()}
  def visibility(fields, values) do
    {shown, _scope} =
      fields
      |> effective_all()
      |> Enum.reduce({%{}, %{}}, fn {field, condition}, {shown, scope} ->
        visible? = shown?(condition, scope)

        scope =
          if visible?, do: Map.put(scope, field.name, Map.get(values, field.name)), else: scope

        {Map.put(shown, field.name, visible?), scope}
      end)

    shown
  end

  @doc """
  Every way `fields`, laid out in the order given (unknown types included),
  would break the earlier-only rule: `[{field, target}]` for each field whose
  condition names `target`, a field of the form that does not come before it
  (itself included), in order.

  A name the form doesn't have is not this check's concern: such a rule
  already leaves its field shown, and must not stop a reorder.
  """
  @spec order_violations([map()]) :: [{map(), map()}]
  def order_violations(fields) do
    by_name = Map.new(fields, &{&1.name, &1})

    {violations, _earlier} =
      Enum.flat_map_reduce(fields, MapSet.new(), fn field, earlier ->
        {violations_of(field, earlier, by_name), MapSet.put(earlier, field.name)}
      end)

    violations
  end

  defp violations_of(field, earlier, by_name) do
    case stored(field) do
      %{rule: rule} ->
        for name <- Conditions.references(rule),
            Map.has_key?(by_name, name),
            not MapSet.member?(earlier, name),
            do: {field, by_name[name]}

      nil ->
        []
    end
  end

  @doc """
  The values `field`'s condition tests that a choice field it names no
  longer offers (#3484), as `[{target, value}]` in rule order: one for each
  test on a select, radio or checkboxes field among `targets` that no
  current option can satisfy. `eq` and `neq` compare by
  `Conditions.value_matches?/2` (case kept), `in` checks each of its values
  that way, and a text operator matches as the runtime does (case ignored;
  `not_contains` is read as `contains`). Such a test is always false, or for
  `neq` and `not_contains` always true.

  `[]` when the condition is one this release doesn't apply (`effective/2`,
  with `targets` as the fields before `field`): the field is then always
  shown, and that is the warning that counts.
  """
  @spec missing_options(map(), [map()]) :: [{map(), term()}]
  def missing_options(field, targets) do
    case effective(field, MapSet.new(targets, & &1.name)) do
      %{rule: rule} ->
        by_name = Map.new(targets, &{&1.name, &1})

        for %{"field" => name} = leaf <- value_leaves(rule),
            target = Map.fetch!(by_name, name),
            target.field_type in @choice_types,
            value <- missing_values(leaf, target.options || []),
            do: {target, value}

      nil ->
        []
    end
  end

  defp value_leaves(%{"all" => children}), do: Enum.flat_map(children, &value_leaves/1)
  defp value_leaves(%{"any" => children}), do: Enum.flat_map(children, &value_leaves/1)
  defp value_leaves(%{"field" => _} = leaf), do: [leaf]

  defp missing_values(%{"op" => op, "value" => value}, options) when op in ["eq", "neq"],
    do: if(offered?(options, value), do: [], else: [value])

  defp missing_values(%{"op" => "in", "value" => values}, options),
    do: Enum.reject(values, &offered?(options, &1))

  defp missing_values(%{"op" => op, "value" => value}, options) when is_binary(op) do
    if op in Conditions.text_ops() do
      test = %{"field" => "option", "op" => positive(op), "value" => value}

      if Enum.any?(options, &Conditions.evaluate(test, %{"option" => &1})),
        do: [],
        else: [value]
    else
      []
    end
  end

  defp missing_values(_leaf, _options), do: []

  defp offered?(options, value), do: Enum.any?(options, &Conditions.value_matches?(&1, value))

  defp positive("not_contains"), do: "contains"
  defp positive(op), do: op

  @doc "`fields` in form order: `position`, then `name`."
  @spec sort([map()]) :: [map()]
  def sort(fields), do: Enum.sort_by(fields, &{&1.position, &1.name})
end
