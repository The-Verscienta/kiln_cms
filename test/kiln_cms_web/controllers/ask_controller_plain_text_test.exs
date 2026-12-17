defmodule KilnCMSWeb.AskControllerPlainTextTest do
  @moduledoc """
  `GET /api/ask` with a generator configured: the JSON `answer` is plain text
  and the response keeps its keys.

  `async: false` because the generator is set through `Application.put_env`,
  which every concurrently running test would see. The controller takes no
  generator override, so app env is the only way to configure one here.
  """
  use KilnCMSWeb.ConnCase, async: false

  defmodule EchoGenerator do
    @behaviour KilnCMS.Ask.Generator
    @impl true
    def generate(question, _sources), do: {:ok, question}
  end

  setup do
    previous = Application.get_env(:kiln_cms, KilnCMS.Ask, [])
    Application.put_env(:kiln_cms, KilnCMS.Ask, Keyword.put(previous, :generator, EchoGenerator))
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Ask, previous) end)
  end

  test "the answer carries no markup and no Markdown link", %{conn: conn} do
    q = ~s{<span>Paris</span> [1] is <b>the</b> [capital](https://elsewhere.example/x)}

    body = conn |> get(~p"/api/ask?#{[q: q]}") |> json_response(200)

    assert body["generated"] == true
    assert body["answer"] == "Paris [1] is the capital"
    refute body["answer"] =~ ~r/<(?! |\z)/u
    refute String.contains?(body["answer"], "](")

    assert body |> Map.keys() |> Enum.sort() ==
             ~w(answer generated generation question retry_after sources)
  end

  test "an answer that was only markup reports a failed generation", %{conn: conn} do
    body = conn |> get(~p"/api/ask?#{[q: "<b></b><i></i>"]}") |> json_response(200)

    assert body["answer"] == nil
    assert body["generated"] == false
    assert body["generation"] == "failed"
  end
end
