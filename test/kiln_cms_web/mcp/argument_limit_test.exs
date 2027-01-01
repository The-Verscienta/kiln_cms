defmodule KilnCMSWeb.Mcp.ArgumentLimitTest do
  @moduledoc """
  One `/mcp` tool call's filter and sort cost no more than
  a GraphQL document or a JSON:API request may spend on them.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import KilnCMSWeb.McpHelpers, only: [call: 3, decoded: 1, mint: 2, user: 1]

  alias KilnCMSWeb.GraphqlLimits
  alias KilnCMSWeb.Mcp.ArgumentLimit

  @max GraphqlLimits.max_complexity()

  setup do
    %{key: mint(user(:viewer), :read)}
  end

  # Short values, so the text adds nothing to the price.
  defp native(n), do: for(_ <- 1..n, do: %{"slug" => %{"eq" => "x"}})

  defp conditions(n),
    do: for(_ <- 1..n, do: %{"field" => "slug", "operator" => "eq", "value" => "x"})

  defp refusal(%{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}), do: text

  defp refused!(key, arguments, tool \\ "read_pages") do
    text = key |> call(tool, arguments) |> refusal()
    assert text =~ "a tool call may spend at most #{@max}"
    text
  end

  defp cost(arguments) do
    case ArgumentLimit.check(%{resource: KilnCMS.CMS.Page}, arguments, %{}) do
      {:ok, ^arguments} -> :ok
      {:error, text} -> ~r/cost (\d+)/ |> Regex.run(text) |> List.last() |> String.to_integer()
    end
  end

  test "a search text over 500 characters is refused with the reason", %{key: key} do
    for tool <- ["search_media", "search_content"] do
      assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
               call(key, tool, %{"input" => %{"query" => String.duplicate("a", 501)}})

      assert text =~ "500"
    end
  end

  test "an ordinary filter and sort run", %{key: key} do
    arguments = %{
      "filter" => %{"slug" => %{"eq" => "nowhere"}},
      "sort" => [%{"field" => "title", "direction" => "asc"}]
    }

    assert %{"results" => []} = key |> call("read_pages", arguments) |> decoded()
  end

  test "a filter over the cap is refused in every form a tool takes", %{key: key} do
    for filter <- [
          %{"or" => native(5_000)},
          %{"and" => native(5_000)},
          %{"or" => conditions(5_000)},
          native(5_000),
          conditions(5_000),
          [conditions(2_500), [native(2_500)]],
          %{"not" => %{"or" => native(5_000)}}
        ] do
      refused!(key, %{"filter" => filter})
    end
  end

  test "the other read tools are held to it too", %{key: key} do
    for tool <- ~w(read_posts read_entries read_media read_content_links read_tags) do
      refused!(key, %{"filter" => %{"or" => native(5_000)}}, tool)
    end
  end

  test "a condition costs the same whichever way it is written" do
    for form <- [&native/1, &conditions/1] do
      assert cost(%{"filter" => %{"or" => form.(@max - 10)}}) == :ok
      assert cost(%{"filter" => %{"or" => form.(@max + 1)}}) > @max
      assert cost(%{"filter" => form.(@max + 1)}) > @max
    end

    assert cost(%{"filter" => %{"or" => conditions(300)}}) ==
             cost(%{"filter" => %{"or" => native(300)}})
  end

  test "a custom_filter's built-in conditions count, in a group as well", %{key: key} do
    native = %{"_native" => %{"or" => native(5_000)}}

    refused!(key, %{"input" => %{"custom_filter" => native}})
    refused!(key, %{"input" => %{"custom_filter" => %{"_or" => [native]}}})

    # And together with `filter`, not each on its own.
    half = div(@max, 2) + 1
    filter = %{"filter" => native(half)}
    input = %{"input" => %{"custom_filter" => %{"_native" => %{"or" => native(half)}}}}

    assert cost(filter) == :ok
    assert cost(input) == :ok
    assert cost(Map.merge(filter, input)) > @max
  end

  test "sort keys count", %{key: key} do
    keys = List.duplicate(%{"field" => "title", "direction" => "asc"}, @max + 1)

    refused!(key, %{"sort" => keys})
    assert cost(%{"sort" => tl(keys)}) == :ok
  end

  # ash_ai joins the entries with commas, and Ash splits them again.
  test "the keys inside one sort entry count, and so does a relationship", %{key: key} do
    many = fn n -> "title" |> List.duplicate(n) |> Enum.join(",") end

    refused!(key, %{"sort" => [%{"field" => many.(20_000)}]})
    assert cost(%{"sort" => [%{"field" => many.(@max + 1)}]}) == @max + 1

    hops = List.duplicate(%{"field" => "category.name"}, 40)
    assert cost(%{"sort" => hops}) == 40 * 6
  end

  # A list of text interpolates as the text, so it could hide any number of keys.
  test "a sort field that is not a string is refused", %{key: key} do
    many = "title" |> List.duplicate(20_000) |> Enum.join(",")
    entries = for field <- [[many], [[many]], [116, 105], 1, nil, %{}], do: %{"field" => field}

    for entry <- entries ++ ["title", nil, [], %{}] do
      sort = [%{"field" => "title"}, entry]

      assert key |> call("read_pages", %{"sort" => sort}) |> refusal() =~
               "Each `sort` entry must be an object whose `field` is a string"
    end
  end

  test "custom_sort keys count, built-in ones included", %{key: key} do
    keys = fn token, n -> token |> List.duplicate(n) |> Enum.join(",") end

    for token <- ["_native:title", "price"] do
      refused!(key, %{"input" => %{"custom_sort" => keys.(token, 20_000)}})
      assert cost(%{"input" => %{"custom_sort" => keys.(token, 5)}}) == :ok
    end
  end

  test "custom field conditions cost what they cost in GraphQL", %{key: key} do
    where = for _ <- 1..50, do: %{"name" => "price", "int" => %{"gt" => 1}}
    filter = for _ <- 1..50, do: %{"price" => %{"gt" => 1}}

    for input <- [
          %{"custom_where" => where},
          %{"custom_where" => [%{"_or" => where}]},
          %{"custom_where" => [%{"_or" => Map.new(Enum.with_index(where, &{"#{&2}", &1}))}]},
          %{"custom_filter" => %{"_or" => filter}},
          %{"custom_filter" => %{"name" => String.duplicate("x", 500_000)}}
        ] do
      refused!(key, %{"input" => input})
    end

    assert cost(%{"input" => %{"custom_where" => Enum.take(where, 10)}}) == :ok
  end

  test "a long in list, a long value and a deep path cost more than their one condition" do
    deep =
      Enum.reduce(1..(GraphqlLimits.max_native_path_depth() + 1), %{"name" => %{"eq" => "x"}}, fn
        _, inner -> %{"parent" => inner}
      end)

    assert cost(%{"filter" => %{"slug" => %{"in" => List.duplicate("x", 50_000)}}}) > @max
    assert cost(%{"filter" => %{"slug" => %{"eq" => String.duplicate("x", 500_000)}}}) > @max
    assert cost(%{"filter" => deep}) > @max
  end

  # What ash_ai refuses itself is not free to send, and never raises here.
  test "what is no condition is counted, or left to the tool's own error", %{key: key} do
    assert cost(%{"filter" => List.duplicate("x", @max + 1)}) == @max + 1
    assert cost(%{"filter" => List.duplicate(%{}, 500_000)}) == 500_000

    odd = [
      %{"filter" => "x"},
      %{"filter" => [nil, 1, [], %{}]},
      %{"filter" => %{"field" => %{"a" => 1}, "operator" => "eq", "value" => "x"}},
      %{"filter" => %{"field" => "slug", "operator" => ["eq"], "value" => "x"}},
      %{"sort" => "title"},
      %{"input" => %{"custom_sort" => 1, "custom_where" => "x"}},
      %{"input" => []},
      %{"input" => %{"custom_filter" => "not json"}}
    ]

    for arguments <- odd, do: assert(cost(arguments) == :ok)
    for arguments <- odd, do: assert(%{"jsonrpc" => "2.0"} = call(key, "read_pages", arguments))
  end
end
