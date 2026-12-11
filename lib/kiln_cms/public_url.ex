defmodule KilnCMS.PublicUrl do
  @moduledoc """
  Where Kiln's own delivery serves a published document: the rule
  `/sitemap.xml` lists and IndexNow submits (#2257), kept in one place so the
  two cannot name different URLs for the same page.

  `<base><locale prefix><path>`: the path is the document's multi-segment alias
  (#485) when it has one, else its type's public prefix and its slug (pages at
  `/<slug>`, posts at `/blog/<slug>`, other types at `/<plural>/<slug>`). A
  non-default locale is served under `/<locale>`.
  """

  @doc "The full URL of `record` under `base_url`, with its type's public `prefix`."
  @spec url(String.t(), map(), String.t()) :: String.t()
  def url(base_url, record, prefix),
    do: base_url <> locale_prefix(record.locale) <> path(record, prefix)

  @doc "A record's canonical path: its alias when set, else `<prefix>/<slug>`."
  @spec path(map(), String.t()) :: String.t()
  def path(%{path_alias: alias_path}, _prefix) when is_binary(alias_path), do: alias_path
  def path(record, prefix), do: "#{prefix}/#{record.slug}"

  @doc ~s|`""` for the default locale, `"/<locale>"` otherwise.|
  @spec locale_prefix(String.t() | nil) :: String.t()
  def locale_prefix(locale) do
    if locale == KilnCMS.I18n.default_locale(), do: "", else: "/#{locale}"
  end
end
