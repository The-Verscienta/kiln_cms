defmodule KilnCMSWeb.FormMessageLocaleTest do
  @moduledoc """
  Every message `KilnCMS.Forms.submit/3` can refuse a field with has a
  translated sentence on the HTML form (#3882).

  `KilnCMS.Forms` and `KilnCMS.Forms.DateLimits` keep their messages in English
  on purpose: the JSON API returns them verbatim, and
  `BlockComponents.form_error_message/1` turns each into a sentence in the
  page's locale. One it has no clause for is shown as it is, so the messages
  are read from the two modules' source here rather than listed.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.CMS.FormField
  alias KilnCMSWeb.BlockComponents

  @sources ["lib/kiln_cms/forms.ex", "lib/kiln_cms/forms/date_limits.ex"]

  # The messages in `{:error, message}` and `{:error, %{field => message}}`,
  # with module attributes read and any computed part (a bound) shown as `5`.
  defp messages(path) do
    ast = path |> File.read!() |> Code.string_to_quoted!()

    {_ast, attributes} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_binary(value) ->
          {node, Map.put(acc, name, value)}

        node, acc ->
          {node, acc}
      end)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:error, {:%{}, _, pairs}} = node, acc ->
          {node, Enum.map(pairs, fn {_field, value} -> text(value, attributes) end) ++ acc}

        {:error, value} = node, acc ->
          {node, [text(value, attributes) | acc]}

        node, acc ->
          {node, acc}
      end)

    found |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  defp text(value, _attributes) when is_binary(value), do: value
  defp text({:@, _, [{name, _, _}]}, attributes), do: Map.fetch!(attributes, name)

  defp text({:<>, _, [left, right]}, attributes),
    do: (text(left, attributes) || "5") <> (text(right, attributes) || "5")

  # A variable, a call or a spec: not a message of its own.
  defp text(_other, _attributes), do: nil

  defp shown(message, locale) do
    field = %FormField{name: "f", label: "Label", field_type: :string, options: [], width: :full}

    Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
      error =
        (&BlockComponents.public_form_field/1)
        |> render_component(field: field, id_prefix: "p", error: message)
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("p.text-error")

      # Without its "Error:" prefix, which is translated whatever the message.
      prefix = error |> LazyHTML.query("span.sr-only") |> LazyHTML.text() |> String.trim()

      error
      |> LazyHTML.text()
      |> String.trim()
      |> String.replace_prefix(prefix, "")
      |> String.trim()
    end)
  end

  test "no message falls through to the API's English" do
    messages = Enum.flat_map(@sources, &messages/1)

    # The scan reads every shape of refusal the modules build.
    for message <- [
          "is required",
          "is too long",
          "is no longer accepting submissions",
          "has already been used to send this form",
          "did not pass the human-verification check",
          "must be at least 5",
          "must be a rating from 1 to 5",
          "must be on or after 5",
          "must be a time every 5 minutes from 5"
        ],
        do: assert(message in messages, "the scan missed #{inspect(message)}")

    for message <- messages do
      english = shown(message, "en")
      refute english == message, "#{inspect(message)} has no sentence of its own"

      for locale <- ["fr", "es"] do
        refute shown(message, locale) == english,
               "#{inspect(message)} is not translated (#{locale})"
      end
    end
  end
end
