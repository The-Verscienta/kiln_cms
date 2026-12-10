defmodule KilnCMS.Newsletter.EmailLinks do
  @moduledoc """
  Makes the site-relative URLs in a newsletter's HTML absolute (#3290).

  A newsletter is the campaign's fired `:web` artifact, and that HTML points
  at the site with root-relative paths: a video, audio or file block's
  `/media/<id>/stream` and `/media/<id>/download`, a poster, a captions track,
  an internal link in the prose. On the site those resolve against the page.
  In an inbox there is no page, so each one is prefixed with the campaign's
  own site address (`KilnCMSWeb.Tenant.base_url/1`).

  Only `src`, `href` and `poster` attributes, only double-quoted values (every
  Kiln renderer and the rich-text scrubber write them that way), and only
  paths that start with a single `/`. An absolute URL, a `//host` URL, an
  anchor, `mailto:` and the like are left as they are.

  A media route still authorizes each request
  (`KilnCMSWeb.MediaDownloadController`), so an absolute link to a gated item
  gives a reader nothing a signed-out visitor to the site would not get.
  """

  @attr ~r/(\s(?:src|href|poster)=")(\/(?!\/)[^"]*")/

  @doc """
  `html` with every root-relative `src`, `href` and `poster` made absolute on
  `org_id`'s site.
  """
  @spec absolutize(String.t(), String.t() | nil) :: String.t()
  def absolutize(html, org_id) when is_binary(html) do
    base = org_id |> KilnCMSWeb.Tenant.base_url() |> String.trim_trailing("/")
    absolutize_on(html, base)
  end

  @doc false
  # The rewrite with the site address already resolved, so a test needs no
  # organization row.
  @spec absolutize_on(String.t(), String.t()) :: String.t()
  def absolutize_on(html, base) when is_binary(html) and is_binary(base) do
    Regex.replace(@attr, html, fn _match, attr, path -> attr <> base <> path end)
  end
end
