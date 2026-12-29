defmodule KilnCMSWeb.GraphqlLimits.MutationPrice do
  @moduledoc """
  Prices the filter arguments of a mutation.

  An update or destroy finds its record through the resource's `:read` action,
  so ash_graphql gives the mutation that read's arguments: `customFilter`,
  `customWhere` and `customSort` on every content type. A mutation has no
  `complexity` option in ash_graphql, so each of those fields cost what any
  field does, whatever its arguments held, and the read parsed them before a
  policy refused the write.

  This is a schema pipeline modifier (`@pipeline_modifier` in
  the GraphQL schema module). After the mutations are declared it gives every
  one that takes such an argument, and has no price of its own,
  `KilnCMSWeb.GraphqlLimits.mutation_complexity/3`. It goes by the arguments
  and names no mutation, so one added later is priced with the rest.
  """
  alias Absinthe.Blueprint
  alias Absinthe.Blueprint.Schema

  @filter_arguments [:custom_filter, :custom_where, :custom_sort]
  @complexity {KilnCMSWeb.GraphqlLimits, :mutation_complexity}

  @doc "The arguments that make a mutation one this prices."
  @spec filter_arguments() :: [atom()]
  def filter_arguments, do: @filter_arguments

  @doc false
  def pipeline(pipeline) do
    Absinthe.Pipeline.insert_after(pipeline, Absinthe.Phase.Schema.ApplyDeclaration, __MODULE__)
  end

  @doc false
  def run(blueprint, _opts), do: {:ok, Blueprint.prewalk(blueprint, &price/1)}

  defp price(%Schema.ObjectTypeDefinition{identifier: :mutation, fields: fields} = type),
    do: %{type | fields: Enum.map(fields, &price_field/1)}

  defp price(node), do: node

  defp price_field(%Schema.FieldDefinition{complexity: nil, arguments: arguments} = field) do
    if Enum.any?(arguments, &filter_argument?/1),
      do: %{field | complexity: @complexity},
      else: field
  end

  defp price_field(field), do: field

  defp filter_argument?(%{identifier: identifier}), do: identifier in @filter_arguments
  defp filter_argument?(_argument), do: false
end
