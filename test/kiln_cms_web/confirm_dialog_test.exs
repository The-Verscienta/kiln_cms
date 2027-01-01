defmodule KilnCMSWeb.ConfirmDialogTest do
  @moduledoc """
  Every confirmation asks in Kiln's own dialog, and its button says what it does.

  The dialog itself runs in the browser (`e2e/tests/confirm_dialog.spec.js`);
  these hold the two things a template can get wrong: a `data-confirm` whose
  button would say only "Continue", and a page without the dialog.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMSWeb.Layouts

  @lib Path.expand("../../lib", __DIR__)
  @js Path.expand("../../assets/js", __DIR__)

  # An opening tag from its `data-confirm` on: the action follows it directly.
  @confirm ~r/^(?<indent> *)data-confirm=.*\n(?:(?!\k<indent>\S).*\n|\k<indent>\}\n)*(?<next>.*)$/m

  test "every data-confirm names its action on the next line" do
    sites =
      for path <- Path.wildcard(@lib <> "/**/*.{ex,heex}"),
          source = File.read!(path),
          [indent, next] <- Regex.scan(@confirm, source, capture: ["indent", "next"]),
          do: {Path.relative_to(path, @lib), indent, next}

    assert length(sites) > 100

    assert [] ==
             for(
               {path, _indent, next} <- sites,
               not String.starts_with?(String.trim(next), "data-confirm-action={gettext("),
               do: {path, String.trim(next)}
             )
  end

  test "no script opens the browser's box except where there is no dialog" do
    calls =
      for path <- Path.wildcard(@js <> "/*.js"),
          line <- path |> File.read!() |> String.split("\n"),
          line =~ ~r/\bconfirm\(/,
          not (line =~ ~r{^\s*//}),
          do: {Path.basename(path), String.trim(line)}

    assert calls == [{"app.js", "if (asked || !window.confirm(message)) {"}]
  end

  test "a page that loads app.js has one closed dialog, labelled for a screen reader", %{
    conn: conn
  } do
    html = conn |> get(~p"/sign-in") |> html_response(200) |> LazyHTML.from_document()

    assert [_only] = html |> LazyHTML.query("dialog#confirm-dialog") |> Enum.to_list()
    assert Enum.empty?(LazyHTML.query(html, "dialog#confirm-dialog[open]"))

    assert ["alertdialog"] =
             html |> LazyHTML.query("#confirm-dialog") |> LazyHTML.attribute("role")

    assert [label] =
             html |> LazyHTML.query("#confirm-dialog") |> LazyHTML.attribute("aria-labelledby")

    refute Enum.empty?(LazyHTML.query(html, "#confirm-dialog ##{label}"))
  end

  test "a dead page and an error page render it too", %{conn: conn} do
    for {path, status} <- [{"/developers", 200}, {"/no-such-page-here", 404}] do
      assert conn |> get(path) |> html_response(status) =~
               ~r/<dialog[^>]+confirm-dialog|public\.js/
    end
  end

  test "the dialog's own words are translated" do
    Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
      html = Phoenix.LiveViewTest.rendered_to_string(Layouts.confirm_dialog(%{__changed__: nil}))
      assert html =~ "Annuler"
      refute html =~ "This changed while you were deciding"
    end)
  end
end
