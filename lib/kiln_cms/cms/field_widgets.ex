defmodule KilnCMS.CMS.FieldWidgets do
  @moduledoc """
  Which **editor input** (widget) a custom field may use (#2284), and which
  one it does.

  A widget is an editor-only choice: a single `:select` as a dropdown, radio
  buttons or a row of buttons; several terms as tags or checkboxes; plain text
  on several lines or one. Storage, coercion and delivery never read it. Each
  field offers a short allow-list worked out from its own settings, and the
  first entry is the type's default, which is today's input:

  | Field                                   | Widgets                               |
  | --------------------------------------- | ------------------------------------- |
  | `:select`, single                       | `dropdown`, `radios`, `buttons`       |
  | `:select`, `multiple`                   | `tags`, `checkboxes` (not with `allow_custom`) |
  | `:text`, `format: :plain`               | `textarea`, `single_line`             |
  | `:reference`, single                    | `autocomplete`, `dropdown`            |
  | `:integer` / `:float`, single           | `number`, plus `slider` while `validation` has both a `min` and a `max` |
  | a `Kiln.FieldType` with `c:Kiln.FieldType.widgets/1` | what it declares         |
  | a `multiple` number                     | none (every item is a number input)   |
  | anything else (rich `:text` included)   | none                                  |

  A **sub-field** (`group_of_id`: a `:group` field's row, or a flexible item
  type's, #2673) is drawn inside its row by the same inputs, so it offers the
  same choice where the row can draw it:

  | Sub-field                               | Widgets                               |
  | --------------------------------------- | ------------------------------------- |
  | `:select`                               | `dropdown`, `radios`, `buttons`       |
  | `:text`, `format: :plain`               | `textarea`, `single_line`             |
  | `:integer` / `:float`                   | `number`, plus `slider` while `validation` has both a `min` and a `max` |
  | `:reference` (an item type's only)      | `autocomplete`, `dropdown`            |
  | anything else, a `multiple` one included | none                                 |

  A sub-field is never `multiple` (`KilnCMS.CMS.Changes.ClearMultiple`), so
  tags and checkboxes do not arise. Plugin types cannot be sub-fields
  (`FieldDefinition.link_field_types/0`, `item_field_types/0`).

  A **link field** (`link_of_id`, #3944) is a small input on a connection's row:

  | Link field                              | Widgets                               |
  | --------------------------------------- | ------------------------------------- |
  | `:select`                               | `dropdown`, `radios`, `buttons`       |
  | `:text`, `format: :plain`               | `single_line`, `textarea`             |
  | anything else                           | none                                  |

  Its text starts on one line, the reverse of every other field's, because one
  line is what a connection's row has always drawn. A number there stays a
  number input: a slider's "Set a value" and "Clear" are edits of the content
  form, and a connection's row is also drawn outside it
  (`KilnCMSWeb.ContentEditor.ReverseField`).

  An item type itself (`flex_of_id`) offers none.

  Names are strings, as `FieldDefinition.widget` stores them: a plugin's
  widget is a name the registry answers today, and an atom column would fail
  every read of a definition whose plugin later dropped one.

  A stored widget is a preference, not a promise. `resolve/1` answers the
  stored widget only while the field still offers it, and the type's default
  otherwise; `effective/1` is what the editor renders, which also falls back
  to the default when a radios, buttons or checkboxes field lists more than
  `option_cap/0` options.

  Every function takes a `FieldDefinition` or any map with its keys
  (`:field_type`, `:multiple`, `:allow_custom`, `:format`, `:options`,
  `:link_of_id`, `:group_of_id`, `:flex_of_id`, `:widget`, and `:validation`
  for the numbers' slider); a missing key reads as the attribute's default, so
  a map without `:validation` has no bounds and a number offers no slider.
  Labels for the core widgets are translated in the web layer; a plugin's own
  labels come from `plugin_labels/1`.
  """

  alias KilnCMS.CMS.{FieldConstraints, FieldDefinition, FieldTypes}

  @single_select ["dropdown", "radios", "buttons"]
  @multiple_select ["tags", "checkboxes"]
  @plain_text ["textarea", "single_line"]
  @link_plain_text ["single_line", "textarea"]
  @single_reference ["autocomplete", "dropdown"]
  @number_types [:integer, :float]

  # One input per option: past this many, the editor keeps the default.
  @option_cap 50
  @per_option ["radios", "buttons", "checkboxes"]

  @name ~r/\A[a-z][a-z0-9_]*\z/

  @doc "The widgets `definition` may use, its default first; `[]` when it has no choice."
  @spec allowed(map()) :: [String.t()]
  def allowed(definition), do: definition |> entries() |> Enum.map(&elem(&1, 0))

  @doc "The widget `definition` uses when none is stored, or nil when it has no choice."
  @spec default(map()) :: String.t() | nil
  def default(definition), do: definition |> allowed() |> List.first()

  @doc """
  The widget `definition` uses: its stored `widget` while the field still
  offers it, else the default (nil when the field has no choice).
  """
  @spec resolve(map()) :: String.t() | nil
  def resolve(definition) do
    allowed = allowed(definition)
    widget = Map.get(definition, :widget)

    if widget in allowed, do: widget, else: List.first(allowed)
  end

  @doc """
  The widget the editor renders: `resolve/1`, except that a widget drawing
  one input per option (radios, buttons, checkboxes) falls back to the
  default on a field listing more than `option_cap/0` options.
  """
  @spec effective(map()) :: String.t() | nil
  def effective(definition) do
    widget = resolve(definition)

    if widget in @per_option and too_many_options?(definition),
      do: default(definition),
      else: widget
  end

  @doc "How many options a radios, buttons or checkboxes widget renders before the editor falls back."
  @spec option_cap() :: pos_integer()
  def option_cap, do: @option_cap

  @doc "Whether `widget` draws one input per option, and so is subject to `option_cap/0`."
  @spec per_option?(String.t() | nil) :: boolean()
  def per_option?(widget), do: widget in @per_option

  @doc "Whether `definition` lists more options than a per-option widget renders."
  @spec too_many_options?(map()) :: boolean()
  def too_many_options?(definition),
    do: length(Map.get(definition, :options) || []) > @option_cap

  @doc """
  The labels a plugin field type gave its widgets (`{:stars, "Stars"}`), by
  widget name. Widgets it named without a label, and every core widget, are
  absent.
  """
  @spec plugin_labels(map()) :: %{String.t() => String.t()}
  def plugin_labels(definition) do
    for {name, label} <- entries(definition), is_binary(label), into: %{}, do: {name, label}
  end

  # A top-level field offers what its type and settings do. A sub-field of a
  # group or an item type (#2673) offers what its row input draws
  # (`row_entries/2`), and a link field what a connection's row does
  # (`link_entries/2`). An item type is a `:group` row of its own: none.
  defp entries(definition) do
    type = Map.get(definition, :field_type)

    cond do
      FieldDefinition.top_level?(definition) -> entries(type, definition)
      row_cell?(definition) -> row_entries(type, definition)
      link_cell?(definition) -> link_entries(type, definition)
      true -> []
    end
  end

  # A row cell (`InspectorComponents.group_cell_input/1`) draws a select, a
  # plain text and a number through the top-level inputs, and an item's
  # reference is the top-level picker, so they keep their choice. A sub-field
  # is never `multiple` (`ClearMultiple`); a map saying so gets no choice
  # rather than a list input's. Every other type (a media cell, a boolean) has
  # none.
  defp row_entries(type, definition)
       when type in [:select, :text, :reference] or type in @number_types do
    if Map.get(definition, :multiple) == true, do: [], else: entries(type, definition)
  end

  defp row_entries(_type, _definition), do: []

  # A connection's row (`ReferencePicker.link_inputs/1`). Its plain text is one
  # line unless the admin says otherwise, as it was before it had a choice.
  defp link_entries(:select, %{multiple: true}), do: []
  defp link_entries(:select, definition), do: entries(:select, definition)

  defp link_entries(:text, definition) do
    if Map.get(definition, :format) == :plain, do: bare(@link_plain_text), else: []
  end

  defp link_entries(_type, _definition), do: []

  defp entries(:select, definition) do
    cond do
      Map.get(definition, :multiple) != true -> bare(@single_select)
      Map.get(definition, :allow_custom) == true -> bare(@multiple_select -- ["checkboxes"])
      true -> bare(@multiple_select)
    end
  end

  defp entries(:text, definition) do
    if Map.get(definition, :format) == :plain, do: bare(@plain_text), else: []
  end

  defp entries(:reference, definition) do
    if Map.get(definition, :multiple) == true, do: [], else: bare(@single_reference)
  end

  # A slider needs both ends (`validation` min and max) to be a range at all;
  # until then the number input is the only one, so there is no choice to show.
  # A `multiple` number is a list of inputs, never a slider.
  defp entries(type, definition) when type in @number_types do
    cond do
      Map.get(definition, :multiple) == true -> []
      bounded?(Map.get(definition, :validation)) -> bare(["number", "slider"])
      true -> bare(["number"])
    end
  end

  # A `multiple` field of a `Kiln.FieldType` (#2680) is the generic list
  # input, which no widget of the type's single input shapes.
  defp entries(type, definition) when is_atom(type) and not is_nil(type) do
    if Map.get(definition, :multiple) == true,
      do: [],
      else: type |> FieldTypes.get() |> plugin_entries(definition)
  end

  defp entries(_type, _definition), do: []

  defp bounded?(validation) do
    validation = FieldConstraints.normalize(validation)
    is_number(validation["min"]) and is_number(validation["max"])
  end

  defp plugin_entries(nil, _definition), do: []
  defp plugin_entries(module, definition), do: plugin_widgets(module, definition)

  @doc false
  # `{name, label | nil}` for each well-formed widget `module` offers for
  # `definition`. Public so tests can reach a module outside the compiled
  # registry; the host reads it through `allowed/1`.
  @spec plugin_widgets(module(), map()) :: [{String.t(), String.t() | nil}]
  def plugin_widgets(module, definition) do
    if Code.ensure_loaded?(module) and function_exported?(module, :widgets, 1) do
      definition |> module.widgets() |> normalize()
    else
      []
    end
  rescue
    # A plugin's widget list is third-party code: a raise means it offers no
    # choice here, not a failed save or editor. `mix kiln.plugins.doctor`
    # reports it.
    _exception -> []
  end

  # Entries the SDK allows (`name` or `{name, label}`, a machine-name atom);
  # anything else is dropped here and named by the doctor.
  defp normalize(widgets) when is_list(widgets) do
    widgets
    |> Enum.flat_map(&entry/1)
    |> Enum.uniq_by(&elem(&1, 0))
  end

  defp normalize(_widgets), do: []

  defp entry({name, label}) when is_atom(name) and is_binary(label), do: named(name, label)
  defp entry(name) when is_atom(name), do: named(name, nil)
  defp entry(_other), do: []

  defp named(name, _label) when name in [nil, true, false], do: []

  defp named(name, label) do
    name = Atom.to_string(name)
    if Regex.match?(@name, name), do: [{name, label}], else: []
  end

  defp bare(names), do: Enum.map(names, &{&1, nil})

  defp row_cell?(definition),
    do:
      not is_nil(Map.get(definition, :group_of_id)) and is_nil(Map.get(definition, :link_of_id)) and
        is_nil(Map.get(definition, :flex_of_id))

  defp link_cell?(definition),
    do:
      not is_nil(Map.get(definition, :link_of_id)) and is_nil(Map.get(definition, :group_of_id)) and
        is_nil(Map.get(definition, :flex_of_id))
end
