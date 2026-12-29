defmodule KilnCMSWeb.GraphqlLimits.OneFieldPerKey do
  @moduledoc """
  Refuses an operation that asks for two different fields under one response
  key, or for one field twice with different arguments: the GraphQL
  specification's "field selection merging" rule
  (<https://spec.graphql.org/October2021/#sec-Field-Selection-Merging>), which
  Absinthe does not check.

      { a: publishedPosts(limit: 1) { results { title body } }
        a: publishedPosts(limit: 25) { results { id } } }

  The answer has room for one `a`, so execution merges the two selections and
  runs them with one field's arguments. The complexity analysis prices each
  field on its own, with its own arguments, so without this rule the price is
  not the price of what runs (`KilnCMSWeb.GraphqlLimits`). The same field
  repeated with the same arguments stays allowed, and is priced once per
  mention.

  What counts as the same place:

    * selections are compared after merging, at every level, through inline
      fragments and named spreads;
    * two fields under *different object types* never meet: a value has one
      type, so `... on StringValue { v: value } ... on IntValue { v: value }`
      is fine. A fragment on an interface or a union may meet any type;
    * arguments are compared as they are written, as the specification does. A
      variable equals only itself, whatever value it has, and an argument left
      out is not the same as its default written out. Order does not matter.
      Object fields inside an argument are unordered too;
    * directives are ignored: a field under `@skip` or `@include` is compared
      like any other.

  A document can spread one fragment in many places, so the merged selection can
  be far larger than the text. This phase runs before the complexity cap can
  refuse such a document, so it has a bound of its own: `max_steps/0` for the
  whole document, all its operations together, where every field, every spread
  and every comparison is a step. Past it the document is refused. The first
  refusal of either kind ends the walk, since one is enough to refuse the
  document.
  """
  use Absinthe.Phase

  alias Absinthe.Blueprint
  alias Absinthe.Blueprint.Document.{Field, Fragment}
  alias Absinthe.Blueprint.Input
  alias Absinthe.Type

  # Ten steps for every token a document may have.
  @max_steps 20_000

  # Text longer than this is compared by its digest, so that a step costs the
  # same whatever the document's names and strings hold.
  @long 64

  @doc "The most steps one document's merged selections may take before it is refused."
  @spec max_steps() :: pos_integer()
  def max_steps, do: @max_steps

  @impl Absinthe.Phase
  def run(%Blueprint{} = blueprint, _opts) do
    schema = blueprint.schema

    fragments =
      Map.new(blueprint.fragments, fn fragment ->
        parent = object_type(condition(fragment), schema)
        {short(fragment.name), outline(fragment.selections, parent, schema)}
      end)

    {operations, _left} =
      Enum.map_reduce(
        blueprint.operations,
        @max_steps,
        &check_operation(&1, &2, fragments, schema)
      )

    {:ok, %{blueprint | operations: operations}}
  end

  defp check_operation(operation, :refused, _fragments, _schema), do: {operation, :refused}

  defp check_operation(operation, left, fragments, schema) do
    root = object_type(operation.schema_node, schema)
    {operation, operation.selections |> outline(root, schema) |> walk(fragments, left)}
  catch
    {__MODULE__, message, location} ->
      {refuse(operation, message, location || operation.source_location), :refused}
  end

  defp refuse(operation, message, location) do
    operation
    |> flag_invalid(:conflicting_fields)
    |> put_error(%Absinthe.Phase.Error{
      phase: __MODULE__,
      message: message,
      locations: [location]
    })
  end

  # --- the outline ------------------------------------------------------------

  # The selection as the walk needs it, built once per field in the text, so
  # visiting a field again through another spread costs no more argument reading.
  # `parent` is the object type the field is selected on, or `nil` for an
  # abstract or unknown one.
  defp outline(selections, parent, schema) do
    Enum.flat_map(selections, fn
      %Field{} = field ->
        type = if field.schema_node, do: field.schema_node.type

        [
          {:field,
           %{
             key: short(field.alias || field.name),
             label: field.alias || field.name,
             name: field.name,
             asks: {short(field.name), arguments(field.arguments)},
             parent: parent,
             location: field.source_location,
             selections: outline(field.selections, object_type(type, schema), schema)
           }}
        ]

      %Fragment.Inline{type_condition: nil, selections: inner} ->
        outline(inner, parent, schema)

      %Fragment.Inline{selections: inner} = fragment ->
        outline(inner, object_type(condition(fragment), schema), schema)

      %Fragment.Spread{name: name} ->
        [{:spread, short(name)}]

      _other ->
        []
    end)
  end

  defp condition(%{type_condition: %{schema_node: type}}), do: type
  defp condition(_no_condition), do: nil

  defp object_type(nil, _schema), do: nil

  defp object_type(type, schema) do
    case Type.unwrap(type) do
      %Type.Object{identifier: identifier} ->
        identifier

      identifier when is_atom(identifier) ->
        looked_up(Absinthe.Schema.lookup_type(schema, identifier))

      _abstract ->
        nil
    end
  end

  defp looked_up(%Type.Object{identifier: identifier}), do: identifier
  defp looked_up(_abstract_or_unknown), do: nil

  defp arguments([]), do: nil

  defp arguments(arguments) do
    arguments
    |> Enum.map(&{&1.name, written(&1.input_value)})
    |> Enum.sort()
    |> :erlang.term_to_binary([:deterministic])
    |> short()
  end

  defp short(text) when byte_size(text) <= @long, do: text
  defp short(text), do: {:digest, :crypto.hash(:sha256, text)}

  # An input value as the document writes it, without locations.
  defp written(%Input.Value{raw: %{content: content}}), do: written(content)
  defp written(%Input.RawValue{content: content}), do: written(content)
  defp written(%Input.Variable{name: name}), do: {:variable, name}
  defp written(%Input.List{items: items}), do: {:list, Enum.map(items, &written/1)}

  defp written(%Input.Object{fields: fields}),
    do: {:object, fields |> Enum.map(&{&1.name, written(&1.input_value)}) |> Enum.sort()}

  defp written(%Input.Null{}), do: :null
  defp written(%kind{value: value}), do: {kind, value}
  # An argument the document left out, filled in from its default.
  defp written(_not_in_the_document), do: :none

  # --- the walk ---------------------------------------------------------------

  # Checks one merged selection, then the merged selections below it. Returns
  # the steps left.
  defp walk(selections, fragments, left) do
    {by_key, _spread, left} = collect(selections, fragments, {%{}, %{}, left})

    Enum.reduce(by_key, left, fn {_key, fields}, left ->
      fields
      |> meeting()
      |> Enum.reduce(left, fn group, left ->
        left = check(group, left)
        group |> Enum.flat_map(& &1.selections) |> walk(fragments, left)
      end)
    end)
  end

  # A fragment is collected once per selection, as execution does it.
  defp collect(selections, fragments, acc) do
    Enum.reduce(selections, acc, fn
      {:field, field}, {by_key, spread, left} ->
        {Map.update(by_key, field.key, [field], &[field | &1]), spread, step(left)}

      {:spread, name}, {by_key, spread, left} ->
        left = step(left)

        # An unknown fragment is `KnownFragmentNames`' to report.
        if is_map_key(spread, name),
          do: {by_key, spread, left},
          else:
            collect(
              Map.get(fragments, name, []),
              fragments,
              {by_key, Map.put(spread, name, true), left}
            )
    end)
  end

  defp step(left) when left > 0, do: left - 1

  defp step(_none_left),
    do: throw({__MODULE__, "Document is too large: its fragments repeat too many fields", nil})

  # The fields of one key that can be answered together: those of each object
  # type, with every field whose parent is abstract.
  defp meeting(fields) do
    {anywhere, typed} = Enum.split_with(fields, &is_nil(&1.parent))

    case typed |> Enum.group_by(& &1.parent) |> Map.values() do
      [] -> [anywhere]
      groups -> Enum.map(groups, &(anywhere ++ &1))
    end
  end

  defp check([first | rest], left) do
    Enum.reduce(rest, left, fn other, left ->
      if other.asks != first.asks,
        do: throw({__MODULE__, conflict(first, other), first.location})

      step(left)
    end)
  end

  defp conflict(%{name: name, label: key}, %{name: name}) do
    ~s(Fields conflict: "#{key}" asks for "#{name}" more than once with different ) <>
      "arguments. Give each its own alias"
  end

  defp conflict(%{label: key} = first, other) do
    [one, two] = Enum.sort([first.name, other.name])
    ~s(Fields conflict: "#{key}" names both "#{one}" and "#{two}". Give each its own alias)
  end
end
