defmodule KilnCMSWeb.Mcp.ArgumentLimit do
  @moduledoc """
  Caps what one `/mcp` tool call filters and sorts by.

  GraphQL prices a list's filter into the document's complexity and
  `KilnCMSWeb.Plugs.JsonApiFilterLimit` prices a JSON:API request's. A tool
  call had no such cap, and its filter is as large as a request body may be.
  Ash parses all of it and the database evaluates it for every row the read
  scans, for one charge against the rate limit.

  `check/3` is the `tool_argument_transformer` of `AshAi.Mcp.Router`, so it
  sees every tool call, a batched one and a downstream project's tools
  included, after the tool is resolved and before its action runs. It prices

    * `filter`, in each form ash_ai takes: a map as Ash reads one, a
      `field` / `operator` / `value` condition, or a list of either;
    * every `_native` map of the action's `custom_filter` input, wherever a
      group puts one;
    * the action's `custom_filter`, `custom_where` and `custom_sort` inputs, as
      GraphQL does. No URL bounds their length here, as one does on JSON:API;
    * `sort`: 1 per key and 5 per relationship a key reaches through. ash_ai
      joins the entries with commas and Ash splits the text on them, so a comma
      inside one entry makes two keys

  with `KilnCMSWeb.GraphqlLimits.built_in_filter_cost/2` and
  `KilnCMSWeb.GraphqlLimits.custom_arguments_cost/1`, and refuses a call that
  costs more than `KilnCMSWeb.GraphqlLimits.max_complexity/0` or filters through
  more than `KilnCMSWeb.GraphqlLimits.max_native_path_depth/0` relationships.
  The refusal is an ordinary tool error, so the model can send a smaller filter.
  """

  alias KilnCMSWeb.GraphqlLimits

  # What a filter pays per relationship.
  @sort_hop_cost 5

  @doc "The arguments unchanged, or the message of the tool error that refuses them."
  @spec check(map(), map(), map()) :: {:ok, map()} | {:error, String.t()}
  def check(tool, arguments, _context) when is_map(arguments) do
    if text_sort_fields?(arguments["sort"]) do
      cost = cost(tool.resource, arguments)

      if cost > GraphqlLimits.max_complexity(),
        do: {:error, detail(cost)},
        else: {:ok, arguments}
    else
      {:error, "Each `sort` entry must be an object whose `field` is a string."}
    end
  end

  # Not an object: ash_ai's own error answers it.
  def check(_tool, arguments, _context), do: {:ok, arguments}

  # ash_ai writes each `field` into a string, and a list of text becomes the
  # text it holds. Only a string is what it looks like, so nothing else runs.
  defp text_sort_fields?(sort) when is_list(sort),
    do: Enum.all?(sort, &match?(%{"field" => field} when is_binary(field), &1))

  # Not a list: ash_ai does not read it.
  defp text_sort_fields?(_sort), do: true

  defp cost(resource, arguments) do
    # An empty map is no condition, but a list may hold a million of them.
    {filters, rest} =
      arguments["filter"]
      |> conditions()
      |> Enum.split_with(&(is_map(&1) and map_size(&1) > 0))

    custom = custom_arguments(arguments["input"])

    # Priced together, so the same relationship is charged once.
    native = GraphqlLimits.custom_native_filters(custom)

    GraphqlLimits.built_in_filter_cost(filters ++ native, resource) + length(rest) +
      GraphqlLimits.custom_arguments_cost(custom) + sort_cost(arguments["sort"])
  end

  defp custom_arguments(input) when is_map(input) do
    %{
      custom_filter: input["custom_filter"],
      custom_where: input["custom_where"],
      custom_sort: input["custom_sort"]
    }
  end

  defp custom_arguments(_input), do: %{}

  defp sort_cost(sort) when is_list(sort), do: sort |> Enum.map(&key_cost/1) |> Enum.sum()
  defp sort_cost(_sort), do: 0

  defp key_cost(%{"field" => field}),
    do: 1 + count(field, ",") + @sort_hop_cost * count(field, ".")

  defp count(text, separator), do: text |> :binary.matches(separator) |> length()

  # A list is its members, one after the other, as ash_ai applies it.
  defp conditions(nil), do: []
  defp conditions(list) when is_list(list), do: Enum.flat_map(list, &conditions/1)
  defp conditions(filter), do: [normalize(filter)]

  # As `AshAi.Tool.Execution` rewrites a condition before Ash reads it. A
  # condition it cannot rewrite is priced as it is spelt.
  defp normalize(%{"field" => field, "operator" => operator, "value" => value})
       when is_binary(field) and is_binary(operator),
       do: %{field => %{operator => value}}

  defp normalize(%{"and" => members}) when is_list(members),
    do: %{"and" => Enum.map(members, &normalize/1)}

  defp normalize(%{"or" => members}) when is_list(members),
    do: %{"or" => Enum.map(members, &normalize/1)}

  defp normalize(other), do: other

  defp detail(cost) do
    "The filter and sort cost #{cost}, and a tool call may spend at most " <>
      "#{GraphqlLimits.max_complexity()}: 1 per condition or sort key on a built-in field, " <>
      "5 per condition on a custom field, 5 per relationship, and more for a long in list, a " <>
      "long value or many custom_sort keys. A filter may not reach through more than " <>
      "#{GraphqlLimits.max_native_path_depth()} relationships."
  end
end
