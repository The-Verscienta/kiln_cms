defmodule KilnCMSWeb.Plugs.JsonApiFilterLimit do
  @moduledoc """
  Caps what a `/api/json` request filters built-in columns by.

  GraphQL prices a list's `filter` and its `customFilter`'s `_native` into the
  document's complexity (`KilnCMSWeb.GraphqlLimits`). JSON:API has no such
  budget: `filter[...]` and `custom_filter[_native][...]` took as many
  predicates, `in` values and relationships as a URL holds, on every index
  route, signed in or not. Ash parses all of it and the database evaluates it
  for every row the read scans.

  This plug prices those filters with the function GraphQL uses
  (`KilnCMSWeb.GraphqlLimits.built_in_filter_cost/2`) and answers 400
  `filter_too_complex` when they cost more than
  `KilnCMSWeb.GraphqlLimits.max_complexity/0`, or reach through more
  relationships than `KilnCMSWeb.GraphqlLimits.max_native_path_depth/0`. A page
  of rows is not part of the price, so a JSON:API filter may be as wide as a
  GraphQL list of one row lets it be.

  ## What is priced

    * `filter`, in its nested form or its string form (`filter=a%3D1`);
    * every `_native` map of `custom_filter`, wherever a group puts one;
    * each member of `filter_included`, in either form, for the resource its
      path leads to. A path that leads to no resource is priced on its
      spelling, relationships and depth included.

  The request is read as the action will read it: the route is matched the way
  AshJsonApi's own router matches it, and
  `KilnCMSWeb.CustomFieldAliases.rewrite/3` moves the custom field names out of
  `filter` first, so a custom field named in it cannot make Ash refuse the
  whole filter and have it counted by its spelling alone. A request no route
  matches is priced as it is spelt and gets its 404 afterwards.

  The custom field conditions themselves (`custom_where`, and `custom_filter`
  outside `_native`) are not priced here:
  `KilnCMS.CMS.Preparations.CustomFieldQuery` caps them in the read.

  It is a plug and not the router's `before_dispatch` because that callback
  cannot answer a request (see `KilnCMSWeb.CustomFieldAliases`).
  """
  import Plug.Conn

  alias KilnCMSWeb.CustomFieldAliases
  alias KilnCMSWeb.GraphqlLimits

  @domains Application.compile_env(:kiln_cms, :content_domains, [KilnCMS.CMS])
  @parameters ~w(filter custom_filter filter_included)

  @doc false
  def init(opts), do: opts

  @doc false
  def call(conn, _opts) do
    conn = fetch_query_params(conn)

    if Enum.any?(@parameters, &Map.has_key?(conn.query_params, &1)),
      do: check(conn),
      else: conn
  end

  defp check(conn) do
    {resource, params} = as_the_read_sees(conn)

    filter = [filter_map(params["filter"])]
    native = GraphqlLimits.custom_native_filters(%{custom_filter: params["custom_filter"]})
    filter_cost = GraphqlLimits.built_in_filter_cost(filter, resource)
    cost = GraphqlLimits.built_in_filter_cost(filter ++ native, resource)
    included_cost = included_cost(params["filter_included"], resource)

    if cost + included_cost > GraphqlLimits.max_complexity() do
      parameter =
        cond do
          included_cost > cost -> "filter_included"
          filter_cost >= cost - filter_cost -> "filter"
          true -> "custom_filter"
        end

      conn
      |> KilnCMSWeb.ApiError.send(400, "filter_too_complex", detail(cost + included_cost),
        source_parameter: parameter
      )
      |> halt()
    else
      conn
    end
  end

  defp detail(cost) do
    "The filter on built-in fields costs #{cost}, and a request may spend at most " <>
      "#{GraphqlLimits.max_complexity()}: 1 per condition, 5 per relationship it filters " <>
      "through, and more for a long in list or a long value. A filter may not reach " <>
      "through more than #{GraphqlLimits.max_native_path_depth()} relationships."
  end

  # The resource the route reads and the query parameters after the alias
  # rewrite `before_dispatch` will apply, or the parameters as sent.
  defp as_the_read_sees(conn) do
    case matched_route(conn.method, conn.path_info) do
      {resource, route} ->
        {resource, CustomFieldAliases.rewrite(conn.query_params, resource, route)}

      nil ->
        {nil, conn.query_params}
    end
  end

  # The router is forwarded to, so it matches on the path below its mount.
  # This plug runs above it: the mount is found by trying each tail.
  defp matched_route(_method, []), do: nil

  defp matched_route(method, [_mount | tail] = path_info) do
    match(method, path_info) || matched_route(method, tail)
  end

  defp match(method, path_info) do
    Enum.find_value(@domains, fn domain ->
      case domain.json_api_match_route(method, path_info) do
        {:ok, resource, route, _params} -> {resource, route}
        :error -> match_resource(domain, method, path_info)
      end
    end)
  end

  defp match_resource(domain, method, path_info) do
    domain
    |> Ash.Domain.Info.resources()
    |> Enum.filter(&(AshJsonApi.Resource in Spark.extensions(&1)))
    |> Enum.find_value(fn resource ->
      case resource.json_api_match_route(method, path_info) do
        {:ok, route, _params} -> {resource, route}
        :error -> nil
      end
    end)
  end

  defp filter_map(filter) when is_binary(filter) do
    Plug.Conn.Query.decode(filter)
  rescue
    _ in [Plug.Conn.InvalidQueryError, ArgumentError] -> nil
  end

  defp filter_map(filter), do: filter

  # `filter_included[comments][state]=…`: one filter per relationship path,
  # each for the resource at the end of its path.
  # The string form is decoded as `ash_json_api` decodes it.
  defp included_cost(included, resource) when is_binary(included) do
    case filter_map(included) do
      decoded when is_map(decoded) -> included_cost(decoded, resource)
      _undecodable -> 0
    end
  end

  defp included_cost(included, resource) when is_map(included) do
    included
    |> Enum.map(fn {path, filter} ->
      GraphqlLimits.built_in_filter_cost([filter_map(filter)], related(resource, path))
    end)
    |> Enum.sum()
  end

  defp included_cost(_included, _resource), do: 0

  defp related(nil, _path), do: nil

  defp related(resource, path) when is_binary(path) do
    # On whitespace, as `ash_json_api` splits a path.
    path
    |> String.split()
    |> Enum.reduce_while(resource, fn name, resource ->
      resource
      |> Ash.Resource.Info.public_relationships()
      |> Enum.find(&(Atom.to_string(&1.name) == name))
      |> case do
        nil -> {:halt, nil}
        relationship -> {:cont, relationship.destination}
      end
    end)
  end

  defp related(_resource, _path), do: nil
end
