defmodule KilnCMS.CMS.Validations.FormFieldConfig do
  @moduledoc """
  The per-type configuration rules of a `KilnCMS.CMS.FormField` (#2261):

    * `:select`, `:radio` and `:checkboxes` list at least one option; options
      are non-blank, unique and at most `KilnCMS.Limits.line/0` long, and a
      `:checkboxes` field has at most 50 of them;
    * `min_value`/`max_value`/`step` belong to `:number` (all three) and
      `:rating` (`max_value` only) and are `nil` on every other type; for a
      number `min_value <= max_value` and `step > 0`; a rating's `max_value`
      is a whole number from 1 to 10;
    * the date and time limits belong to `:date`, `:time` and `:datetime`
      (`KilnCMS.Forms.DateLimits` says which to which). The earliest is never
      after the latest, so daily hours can't cross midnight; times are whole
      minutes, and `slot_minutes` divides a day;
    * a `:select`, `:radio` or `:checkboxes` field's `default_value` is one
      of its options, spelled exactly (no case folding, no trimming; a
      checkboxes default is exactly one option), and a `:rating` field's is a
      whole number of stars from 1 to its `max_value` (5 when unset), written
      as the public form compares it (`"3"`, not `"03"` or `"3.0"`). A blank
      default is always allowed. See "Default values" below;
    * a `:hidden` field is never `required` (the visitor never sees it, and
      its value is whatever the client sends);
    * a field is never retyped to or from `:page_break`, and a `:page_break` (#2266) asks nothing: it is never `required` and has
      no options, placeholder, default value, range or condition. Its label
      is the step's title and its help text the step's description;
    * a `:file` field (#2263) has no options, placeholder, default value or
      range, and a field is never retyped to or from `:file`: the answers
      already stored for it would be read as the other kind, and a text
      answer names no stored file.

  ## Default values

  The public form pre-selects a choice or rating only on an exact match
  (`KilnCMSWeb.BlockComponents.public_form_field/1`), so a default that
  matches nothing was saved and then pre-selected nothing (#2718). The rule
  runs when the default, the options, the type or the star count changes, so a
  change that would leave the default matching nothing is refused, with the
  error on `default_value`; the default is never cleared behind the admin's
  back. A row an older release saved with such a default still saves any
  other change (a label, a reorder's `position`): the builder flags it
  (`default_value_matches?/1`), and a copy of it is made without the default
  (`KilnCMS.Forms.copyable_field_attrs/1`).

  The honeypot-name rule is `KilnCMS.CMS.Validations.ReservedFieldName`'s
  (#2267), for every type.

  Kept apart from `KilnCMS.CMS.Validations.SelectOptions`, which
  `FieldDefinition` reuses with its own `allow_custom` semantics.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Forms.DateLimits

  @choice_types [:select, :radio, :checkboxes]
  @max_checkbox_options 50
  @max_rating 10

  @doc "The most options a `:checkboxes` field may list."
  @spec max_checkbox_options() :: pos_integer()
  def max_checkbox_options, do: @max_checkbox_options

  @doc "The most stars a `:rating` field may have."
  @spec max_rating() :: pos_integer()
  def max_rating, do: @max_rating

  @doc """
  Whether `field`'s stored `default_value` is one the public form pre-selects
  (see "Default values" above). A blank default, and any default of a type
  other than a choice or a rating, always is. The builder flags a field that
  fails it, and a copy of that field leaves its default out.
  """
  @spec default_value_matches?(map()) :: boolean()
  def default_value_matches?(field) do
    is_nil(
      default_value_error(
        Map.get(field, :field_type),
        Map.get(field, :default_value),
        Map.get(field, :options) || [],
        Map.get(field, :max_value)
      )
    )
  end

  @doc """
  The most stars a `:rating` field with this `max_value` shows: the public
  form's own count, 5 when unset.
  """
  @spec rating_stars(number() | nil) :: pos_integer()
  def rating_stars(max) when is_number(max), do: max(trunc(max), 1)
  def rating_stars(_max), do: 5

  @impl true
  def validate(changeset, _opts, _context) do
    type = Ash.Changeset.get_attribute(changeset, :field_type)

    attrs = %{
      type: type,
      options: Ash.Changeset.get_attribute(changeset, :options) || [],
      required: Ash.Changeset.get_attribute(changeset, :required),
      retyped_from: retyped_from(changeset, type),
      placeholder: Ash.Changeset.get_attribute(changeset, :placeholder),
      default_value: Ash.Changeset.get_attribute(changeset, :default_value),
      condition: Ash.Changeset.get_attribute(changeset, :condition),
      min: Ash.Changeset.get_attribute(changeset, :min_value),
      max: Ash.Changeset.get_attribute(changeset, :max_value),
      step: Ash.Changeset.get_attribute(changeset, :step),
      limits: Map.new(DateLimits.attributes(), &{&1, Ash.Changeset.get_attribute(changeset, &1)}),
      changing:
        Enum.filter(
          [:field_type, :default_value, :options, :max_value | DateLimits.attributes()],
          &changing?(changeset, &1)
        )
    }

    Enum.find_value(
      [&page_break/1, &file/1, &options/1, &range/1, &default_value/1, &date_limits/1, &hidden/1],
      :ok,
      fn check ->
        case check.(attrs) do
          :ok -> nil
          error -> error
        end
      end
    )
  end

  # The stored type, on an update that changes it.
  defp retyped_from(%{action_type: :update, data: %{field_type: from}}, to) when from != to,
    do: from

  defp retyped_from(_changeset, _type), do: nil

  defp changing?(changeset, name), do: Ash.Changeset.changing_attribute?(changeset, name)

  defp error(field, message),
    do: {:error, InvalidAttribute.exception(field: field, message: message)}

  # --- options ----------------------------------------------------------------

  defp options(%{type: type, options: []}) when type in @choice_types do
    error(:options, choice_message(type))
  end

  defp options(%{type: type, options: options}) when type in @choice_types do
    cond do
      Enum.any?(options, &(String.trim(&1) == "")) ->
        error(:options, gettext("options can't be blank"))

      Enum.any?(options, &(String.length(&1) > KilnCMS.Limits.line())) ->
        error(
          :options,
          gettext("each option must be at most %{max} characters", max: KilnCMS.Limits.line())
        )

      length(Enum.uniq(options)) != length(options) ->
        error(:options, gettext("options must be unique"))

      type == :checkboxes and length(options) > @max_checkbox_options ->
        error(
          :options,
          gettext("a checkboxes field can have at most %{max} options",
            max: @max_checkbox_options
          )
        )

      true ->
        :ok
    end
  end

  defp options(_attrs), do: :ok

  defp choice_message(:select), do: gettext("a select field must list at least one option")
  defp choice_message(:radio), do: gettext("a radio field must list at least one option")

  defp choice_message(:checkboxes),
    do: gettext("a checkboxes field must list at least one option")

  # --- range ------------------------------------------------------------------

  defp range(%{type: :number, min: min, max: max, step: step}) do
    cond do
      is_number(min) and is_number(max) and min > max ->
        error(:min_value, gettext("can't be more than the maximum (%{max})", max: max))

      is_number(step) and step <= 0 ->
        error(:step, gettext("must be greater than zero"))

      true ->
        :ok
    end
  end

  defp range(%{type: :rating, min: nil, step: nil, max: max}) do
    if is_nil(max) or (max == trunc(max) and max >= 1 and max <= @max_rating),
      do: :ok,
      else:
        error(:max_value, gettext("must be a whole number from 1 to %{max}", max: @max_rating))
  end

  defp range(%{type: :rating}) do
    error(:max_value, gettext("a rating only has a star count"))
  end

  defp range(%{min: nil, max: nil, step: nil}), do: :ok

  defp range(_attrs) do
    error(:min_value, gettext("only a number or rating field takes a range"))
  end

  # --- default value ------------------------------------------------------------

  # Only when something it depends on changes: a stored default that already
  # matches nothing (an older release let it through) doesn't block a label
  # edit or a reorder's `position` write.
  defp default_value(%{changing: changing} = attrs) do
    if Enum.any?([:default_value, :options, :field_type, :max_value], &(&1 in changing)) do
      case default_value_error(attrs.type, attrs.default_value, attrs.options, attrs.max) do
        nil -> :ok
        message -> error(:default_value, message)
      end
    else
      :ok
    end
  end

  defp default_value_error(_type, default, _options, _max) when default in [nil, ""], do: nil

  defp default_value_error(type, default, options, _max) when type in @choice_types do
    if default in options, do: nil, else: gettext("must match one of the options exactly")
  end

  defp default_value_error(:rating, default, _options, max) do
    stars = rating_stars(max)

    # The public form checks the star whose `to_string(n)` equals the default.
    if default in Enum.map(1..stars, &Integer.to_string/1),
      do: nil,
      else: gettext("must be a whole number from 1 to %{max}", max: stars)
  end

  defp default_value_error(_type, _default, _options, _max), do: nil

  # --- date and time limits -----------------------------------------------------

  # A limit the type doesn't take is refused when it or the type changes. One
  # that is already stored (the type was changed by a release without these
  # columns, during a deploy or after a rollback) has no effect, so it doesn't
  # block other edits or a reorder.
  defp date_limits(%{type: type, limits: stored, changing: changing} = attrs) do
    taken = DateLimits.attributes(type)
    limits = Map.new(stored, fn {name, value} -> {name, if(name in taken, do: value)} end)
    attrs = %{attrs | limits: limits}

    misplaced =
      Enum.find(DateLimits.attributes() -- taken, fn name ->
        stored[name] not in [nil, false] and (name in changing or :field_type in changing)
      end)

    cond do
      misplaced -> error(misplaced, misplaced_message(misplaced))
      error = order_error(attrs, :earliest_date, :latest_date, Date) -> error
      error = whole_minute_error(limits) -> error
      error = order_error(attrs, :earliest_time, :latest_time, Time) -> error
      true -> slot(limits.slot_minutes)
    end
  end

  defp misplaced_message(name) when name in [:no_past, :earliest_date, :latest_date],
    do: gettext("only a date or a date and time field takes a date limit")

  defp misplaced_message(_name),
    do: gettext("only a time or a date and time field takes a time limit")

  # On the end being changed, so the builder shows it beside that input.
  defp order_error(%{limits: limits, changing: changing}, earliest, latest, module) do
    {from, to} = {limits[earliest], limits[latest]}

    cond do
      is_nil(from) or is_nil(to) or module.compare(from, to) != :gt ->
        nil

      latest in changing and earliest not in changing ->
        error(latest, gettext("can't be before the earliest (%{earliest})", earliest: text(from)))

      true ->
        error(earliest, gettext("can't be after the latest (%{latest})", latest: text(to)))
    end
  end

  defp text(value), do: DateLimits.text(value)

  # A submitted time has no seconds, so a limit with some could not be met or
  # shown exactly.
  defp whole_minute_error(limits) do
    Enum.find_value([:earliest_time, :latest_time], fn name ->
      case limits[name] do
        %Time{second: second, microsecond: {micro, _precision}} when second > 0 or micro > 0 ->
          error(name, gettext("must be a time to the minute, like 09:00"))

        _whole_or_unset ->
          nil
      end
    end)
  end

  defp slot(nil), do: :ok

  defp slot(minutes) do
    if DateLimits.valid_slot?(minutes),
      do: :ok,
      else:
        error(
          :slot_minutes,
          gettext(
            "must be a number of minutes that divides evenly into 24 hours, like 15, 30, 45 or 60"
          )
        )
  end

  # --- page break -------------------------------------------------------------

  # A field and a page break never turn into each other (#2266): the field's
  # stored answers, its autoresponder token and the entry limit it serves
  # would all lose it at once, with nothing to say so.
  defp page_break(%{type: type, retyped_from: from})
       when from == :page_break or (type == :page_break and not is_nil(from)),
       do:
         error(:field_type, gettext("a field and a page break can't be changed into each other"))

  defp page_break(%{type: :page_break} = attrs) do
    Enum.find_value(page_break_rules(attrs), :ok, fn {refused?, field, message} ->
      if refused?, do: error(field, message)
    end)
  end

  defp page_break(_attrs), do: :ok

  defp page_break_rules(attrs) do
    [
      {attrs.required == true, :required, gettext("a page break can't be required")},
      {attrs.options != [], :options, gettext("a page break has no options")},
      {present?(attrs.placeholder), :placeholder, gettext("a page break has no placeholder")},
      {present?(attrs.default_value), :default_value,
       gettext("a page break has no default value")},
      {Enum.any?([attrs.min, attrs.max, attrs.step], &(not is_nil(&1))), :min_value,
       gettext("a page break has no range")},
      {not is_nil(attrs.condition), :condition, gettext("a page break can't have a condition")}
    ]
  end

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  # --- file --------------------------------------------------------------------

  # Like a page break: what is stored for one kind means nothing to the other.
  defp file(%{type: type, retyped_from: from})
       when from == :file or (type == :file and not is_nil(from)),
       do:
         error(
           :field_type,
           gettext("a file upload and another kind of field can't be changed into each other")
         )

  defp file(%{type: :file} = attrs) do
    Enum.find_value(file_rules(attrs), :ok, fn {refused?, field, message} ->
      if refused?, do: error(field, message)
    end)
  end

  defp file(_attrs), do: :ok

  defp file_rules(attrs) do
    [
      {attrs.options != [], :options, gettext("a file upload has no options")},
      {present?(attrs.placeholder), :placeholder, gettext("a file upload has no placeholder")},
      {present?(attrs.default_value), :default_value,
       gettext("a file upload has no default value")},
      {Enum.any?([attrs.min, attrs.max, attrs.step], &(not is_nil(&1))), :min_value,
       gettext("a file upload has no range")}
    ]
  end

  # --- hidden -------------------------------------------------------------------

  defp hidden(%{type: :hidden, required: true}),
    do: error(:required, gettext("a hidden field can't be required"))

  defp hidden(_attrs), do: :ok
end
