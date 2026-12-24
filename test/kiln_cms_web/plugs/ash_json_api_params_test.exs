defmodule KilnCMSWeb.Plugs.AshJsonApiParamsTest do
  @moduledoc """
  Which query strings the plug rewrites so that `ash_json_api` can build page
  links from them (#4011). The refusals are in
  `KilnCMSWeb.BracketedParamsTest`; following the links is in
  `KilnCMSWeb.JsonApiTest`.
  """
  use ExUnit.Case, async: true

  alias KilnCMSWeb.Plugs.AshJsonApiParams
  alias Plug.Conn.Query

  defp call(query) do
    :get |> Plug.Test.conn("/api/json/posts?" <> query) |> AshJsonApiParams.call([])
  end

  test "an unnumbered list of objects is numbered in the query string only" do
    query = "page[limit]=1&junk[][a]=1&junk[][b]=2"
    conn = call(query)

    assert conn.query_params == Query.decode(query)

    assert Query.decode(conn.query_string) == %{
             "page" => %{"limit" => "1"},
             "junk" => %{"0" => %{"a" => "1", "b" => "2"}}
           }
  end

  test "nested lists are numbered where they need it, and items keep their order" do
    for {sent, numbered} <- [
          {"x[]=1&x[][a]=2&x[][b]=3", %{"0" => "1", "1" => %{"a" => "2", "b" => "3"}}},
          {"x[][a][][b]=1&x[][a][][c]=2", [%{"a" => %{"0" => %{"b" => "1", "c" => "2"}}}]},
          {"x[][][a]=1&x[][][b]=2", [%{"0" => %{"a" => "1", "b" => "2"}}]},
          {"x[][]=1&x[][][a]=1&x[][][b]=2",
           %{"0" => %{"0" => "1", "1" => %{"a" => "1", "b" => "2"}}}},
          {"x[a][][in][]=1&x[a][][in][]=2&x[a][][b]=3",
           %{"a" => %{"0" => %{"in" => ["1", "2"], "b" => "3"}}}}
        ] do
      conn = call("page[offset]=0&" <> sent)
      assert Query.decode(conn.query_string)["x"] == numbered

      # What the links do with it: encode it again.
      assert conn.query_string |> Query.decode() |> Query.encode() |> Query.decode() ==
               Query.decode(conn.query_string)
    end
  end

  test "inside filter, only or / and are numbered; a lone object elsewhere is unwrapped" do
    for {sent, written} <- [
          {"filter[or][][a]=1&filter[or][][b]=2", %{"or" => %{"0" => %{"a" => "1", "b" => "2"}}}},
          {"filter[not][][a]=1&filter[not][][b]=2", %{"not" => %{"a" => "1", "b" => "2"}}},
          {"filter[and][][not][][a]=1&filter[and][][not][][b]=2",
           %{"and" => [%{"not" => %{"a" => "1", "b" => "2"}}]}},
          {"filter[not][][][a]=1&filter[not][][][b]=2", %{"not" => %{"a" => "1", "b" => "2"}}},
          {"filter[or][][][a]=1&filter[or][][][b]=2",
           %{"or" => %{"0" => %{"a" => "1", "b" => "2"}}}},
          # Plug itself merges these into one object.
          {"filter[not][][a]=1&filter[not][][b]=2&filter[not][][a]=3",
           %{"not" => %{"a" => "3", "b" => "2"}}}
        ] do
      assert Query.decode(call("page[limit]=1&" <> sent).query_string)["filter"] == written

      included = String.replace(sent, "filter[", "filter_included[tags][")

      assert Query.decode(call("page[limit]=1&" <> included).query_string)["filter_included"] ==
               %{"tags" => written}
    end
  end

  test "every other query string stays as sent" do
    for query <- [
          "",
          "junk[][a]=1&junk[][b]=2",
          "page[size]=1&junk[][a]=1&junk[][b]=2",
          "page[limit]=1&x[]=2&x[]=1&y[][a]=1&z[1][a]=1&z[1][b]=%5B",
          "page[limit]=1&sort=-title&b=1&a=+"
        ] do
      assert call(query).query_string == query
    end
  end
end
