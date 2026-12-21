defmodule KilnCMSWeb.VariantLookup do
  @moduledoc """
  Which locale variant a slug names, for the surfaces that read a **live
  record** by URL: the in-context editor (`KilnCMSWeb.InContextEditLive`), the
  Presentation console (`KilnCMSWeb.PresentationLive`) and the annotated preview
  read (`KilnCMSWeb.VisualEditingController`).

  Locale is part of a document's identity (`[slug, locale]`), and block ids are
  shared across locale variants (#502), so opening the wrong variant is a silent
  cross-locale write. The three used to answer an absent `?locale=` each in
  their own way (#3886); the rule is now this one:

    * a locale was named: that variant or nothing;
    * none was, and the caller can read one variant: that one, whatever its
      locale (#3370);
    * none was, and the caller can read several: `{:ambiguous, locales}`. It is
      a guess, and nobody should edit a guess (#2758).

  The one exception is `prefer_default: true`, for a surface that only reads:
  the default locale's variant answers when the caller can read it, however many
  others there are.

  "Can read" is always the actor's own read policy, so an ambiguous answer never
  reveals a variant the caller may not see: an anonymous reader of a slug with a
  published `fr` and a draft `en` gets `fr`.
  """

  require Logger

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing.Delivery
  alias KilnCMS.I18n

  # Two would settle "is it ambiguous"; the rest are there to be named to the
  # person who has to choose.
  @max_variants 20

  @type result ::
          {:ok, struct()} | {:ambiguous, [String.t(), ...]} | :not_found | :unavailable

  @doc """
  The record `slug` names among the variants `:actor` can read, by the rule in
  the moduledoc. `locale` is `nil` when the caller named none.

  Takes `:actor`, `:tenant` and `:load` for the read, and `:prefer_default`
  (default `false`).

  `:unavailable` when the database could not be reached at any step. It covers
  the whole lookup, so an outage on the default locale's query is never mistaken
  for "there is no default variant" and answered with another language.
  """
  @spec fetch(ContentTypes.t(), String.t(), String.t() | nil, keyword()) :: result()
  def fetch(ct, slug, locale, opts) do
    {prefer_default?, opts} = Keyword.pop(opts, :prefer_default, false)
    {load, opts} = Keyword.pop(opts, :load, [])

    case variants(ct, slug, locale, prefer_default?, opts) do
      [] -> :not_found
      [%{id: id}] -> {:ok, ContentTypes.get_record!(ct, id, [load: load] ++ opts)}
      several -> {:ambiguous, Enum.map(several, & &1.locale)}
    end
  rescue
    error ->
      cond do
        Delivery.db_unavailable?(error) ->
          :unavailable

        # The record went between the two reads.
        match?(%Ash.Error.Invalid{}, error) ->
          :not_found

        # A slug the database refuses (a null byte), or a defect. These surfaces
        # have always answered it as a miss; the log line is what keeps a defect
        # from passing for one.
        true ->
          Logger.warning(
            "VariantLookup: unexpected error for #{ct.type} (locale #{inspect(locale)}): " <>
              Exception.message(error)
          )

          :not_found
      end
  end

  defp variants(ct, slug, nil, true, opts) do
    case list(ct, [slug: slug, locale: I18n.default_locale()], opts) do
      [] -> list(ct, [slug: slug], opts)
      default -> default
    end
  end

  defp variants(ct, slug, nil, false, opts), do: list(ct, [slug: slug], opts)
  defp variants(ct, slug, locale, _prefer, opts), do: list(ct, [slug: slug, locale: locale], opts)

  defp list(ct, filter, opts) do
    query = [filter: filter, select: [:id, :locale], sort: [locale: :asc], limit: @max_variants]
    ContentTypes.list!(ct, [query: query] ++ opts)
  end
end
