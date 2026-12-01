defmodule Rankscore.ClientTest do
  @moduledoc "RankScore's API as its help page documents it, answered by a stub."
  # async: false - the fetch options are application-wide.
  use ExUnit.Case, async: false

  alias Rankscore.Client
  alias Rankscore.Config

  setup do
    Application.put_env(:kiln_cms, :rankscore_fetch_options, plug: {Req.Test, Rankscore.Client})
    on_exit(fn -> Application.delete_env(:kiln_cms, :rankscore_fetch_options) end)

    {:ok, config} =
      Config.load(%{
        "RANKSCORE_API_KEY" => "rs_test_key",
        "RANKSCORE_API_BASE" => "https://rankscore.test/v1",
        "RANKSCORE_SITE" => "default",
        "RANKSCORE_ACTOR_ID" => Ecto.UUID.generate()
      })

    %{config: config}
  end

  defp stub(fun), do: Req.Test.stub(Rankscore.Client, fun)

  defp summaries(count),
    do: for(n <- 1..count, do: %{"id" => Ecto.UUID.generate(), "title" => "A#{n}"})

  test "reads every page, sends the key, and drops repeats", %{config: config} do
    [last | _] = Enum.reverse(first = summaries(100))
    second = [last | summaries(2)]

    stub(fn conn ->
      assert Plug.Conn.get_req_header(conn, "x-api-key") == ["rs_test_key"]
      assert conn.request_path == "/v1/articles"

      case Plug.Conn.fetch_query_params(conn).query_params do
        %{"offset" => "0", "limit" => "100"} -> Req.Test.json(conn, first)
        %{"offset" => "100"} -> Req.Test.json(conn, second)
      end
    end)

    assert {:ok, articles} = Client.list_articles(config)
    assert length(articles) == 102
    assert hd(articles).title == "A1"
  end

  test "a page that fails fails the listing, rather than shortening it", %{config: config} do
    stub(fn conn ->
      case Plug.Conn.fetch_query_params(conn).query_params["offset"] do
        "0" -> Req.Test.json(conn, summaries(100))
        _later -> Plug.Conn.send_resp(conn, 500, "")
      end
    end)

    assert Client.list_articles(config) == {:error, {:http_status, 500}}
  end

  test "a listing that never ends is an error", %{config: config} do
    stub(&Req.Test.json(&1, summaries(100)))
    assert Client.list_articles(config) == {:error, :too_many_articles}
  end

  test "an answer that isn't as documented is an error", %{config: config} do
    for body <- [%{"articles" => []}, [%{"title" => "no id"}], [%{"id" => "../secrets"}]] do
      stub(&Req.Test.json(&1, body))
      assert Client.list_articles(config) == {:error, :bad_response}
    end
  end

  test "names the documented errors", %{config: config} do
    for {status, reason} <- [{401, :unauthorized}, {404, :not_found}, {429, :rate_limited}] do
      stub(&Plug.Conn.send_resp(&1, status, ""))
      assert Client.get_article(config, Ecto.UUID.generate()) == {:error, reason}
    end
  end

  test "never follows a redirect, which would carry the key with it", %{config: config} do
    test_pid = self()

    stub(fn conn ->
      send(test_pid, {:requested, conn.host})

      conn
      |> Plug.Conn.put_resp_header("location", "https://elsewhere.test/")
      |> Plug.Conn.send_resp(302, "")
    end)

    assert Client.get_article(config, Ecto.UUID.generate()) == {:error, {:http_status, 302}}
    assert_received {:requested, _host}
    refute_received {:requested, _host}
  end
end
