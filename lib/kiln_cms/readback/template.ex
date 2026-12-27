defmodule KilnCMS.Readback.Template do
  @moduledoc """
  The page address an admin approves for read-back checks (#3951), as a
  template: `https://www.example.com/{locale}/blog/{slug}`.

  The host is literal and the placeholders (`{slug}`, `{locale}`, `{id}`) stand
  in the path only, percent-encoded when filled in, so no value a document
  carries can move the request to another host, port or query. Nothing a
  payload or a consumer says ever becomes the address.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @placeholders ~w(slug locale id)

  @doc "The placeholders a template may hold."
  @spec placeholders() :: [String.t()]
  def placeholders, do: @placeholders

  @doc """
  `:ok`, or `{:error, message}` saying what is wrong with `template`. Whether
  the host may be dialled at all is `KilnCMS.Webhooks.SafeUrl`'s question, and
  the caller asks it as well.
  """
  @spec validate(String.t()) :: :ok | {:error, String.t()}
  def validate(template) when is_binary(template) do
    with {:ok, uri} <- parse(fill(template, fn _name -> "x" end)),
         :ok <- check_origin(uri, template),
         :ok <- check_tail(uri) do
      check_placeholders(template)
    end
  end

  # `URI.new/1`, not `URI.parse/1`: it refuses a space, a control character or
  # a stray brace instead of carrying it into the request.
  defp parse(address) do
    with {:error, _part} <- URI.new(address),
         do: {:error, dgettext_noop("errors", "must be a valid web address")}
  end

  defp check_origin(uri, template) do
    cond do
      uri.scheme != "https" ->
        {:error, dgettext_noop("errors", "must start with https://")}

      uri.host in [nil, ""] ->
        {:error, dgettext_noop("errors", "must have a host name")}

      uri.userinfo ->
        {:error, dgettext_noop("errors", "must not contain a user name or password")}

      uri.port != 443 ->
        {:error, dgettext_noop("errors", "must not name a port")}

      placeholder_in_host?(template) ->
        {:error, dgettext_noop("errors", "must not have a placeholder in the host name")}

      true ->
        :ok
    end
  end

  # Judged on the text as typed: filled in, `{slug}.example.com` is an
  # ordinary host.
  defp placeholder_in_host?(template) do
    [_scheme, rest] = String.split(template, "//", parts: 2)
    rest |> String.split("/", parts: 2) |> hd() |> String.contains?(["{", "}"])
  end

  defp check_tail(uri) do
    cond do
      uri.query -> {:error, dgettext_noop("errors", "must not have a query string")}
      uri.fragment -> {:error, dgettext_noop("errors", "must not have a fragment")}
      true -> :ok
    end
  end

  # Without one of the two, every document of the type would share an address.
  defp check_placeholders(template) do
    if String.contains?(template, ["{slug}", "{id}"]),
      do: :ok,
      else: {:error, dgettext_noop("errors", "must contain {slug} or {id}")}
  end

  @doc """
  The address of one document: `template` with `values` (`:slug`, `:locale`,
  `:id`) filled in. `:error` when a placeholder has no usable value.
  """
  @spec expand(String.t(), %{
          optional(:slug) => term(),
          optional(:locale) => term(),
          optional(:id) => term()
        }) :: {:ok, String.t()} | :error
  def expand(template, values) do
    needed = for name <- @placeholders, String.contains?(template, "{#{name}}"), do: name
    values = Map.new(values, fn {key, value} -> {to_string(key), value} end)

    if Enum.all?(needed, &usable?(values[&1])),
      do:
        {:ok, fill(template, &URI.encode(values[&1], fn char -> URI.char_unreserved?(char) end))},
      else: :error
  end

  # `.` and `..` survive percent-encoding and would climb out of the path.
  defp usable?(value), do: is_binary(value) and value not in ["", ".", ".."]

  defp fill(template, fun) do
    Regex.replace(~r/\{(slug|locale|id)\}/, template, fn _match, name -> fun.(name) end)
  end
end
