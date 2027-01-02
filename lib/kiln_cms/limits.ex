defmodule KilnCMS.Limits do
  @moduledoc """
  Ceilings for user-supplied string attributes (#542).

  AshPostgres maps `:string` to `text`, so there is no database ceiling; the
  only bound was the endpoint's 8MB request cap. That meant any single
  authenticated write could persist a multi-megabyte string into a field meant
  to hold a filename, and it would be accepted silently and then rendered into
  a table cell.

  This is **hygiene, not a live vulnerability**, and it is worth saying so
  plainly: the anonymous surface stores its free text in `FormSubmission.data`
  (a `:map`, where `max_length` would not apply anyway), so the real targets are
  client-influenced fields like `MediaItem.filename` and editor free-text like
  `alt` and `caption`. What this buys is bounded row growth and a clean
  validation error instead of a silent megabyte.

  ## Four ceilings, not ninety numbers

  Every bound comes from here so the values are consistent rather than
  ad hoc, and so raising one is a single edit with one place to argue about:

    * `identifier/0` — 255. Filenames, slugs, handles, locales, keys. The
      familiar filesystem/DNS ceiling, and far above anything legitimate.
    * `line/0` — 1_000. Single-line free text: titles, names, labels, alt text.
      Generous by an order of magnitude against real use (an SEO title is ~60
      characters, alt text ~125) so nothing anyone types is ever refused.
    * `paragraph/0` — 4_000. Multi-line free text: descriptions, captions,
      excerpts, help text. Roughly 600 words.
    * `url/0` — 2_048. The de-facto browser and CDN ceiling for a URL; longer
      than this does not survive the trip anyway.

  ## What is deliberately unbounded

  Server-derived values — hashes, signatures, storage keys, provider ids,
  denormalized search text — carry no bound, because nothing a user types
  reaches them and a ceiling would only turn an internal invariant into a
  runtime failure. `test/kiln_cms/limits_test.exs` enumerates every public
  string attribute in the tree and requires each one to either carry a bound or
  appear in its allowlist with a reason, so the next unbounded attribute is a
  decision somebody makes rather than one nobody notices.
  """

  @identifier 255
  @line 1_000
  @paragraph 4_000
  @url 2_048
  @pattern 200
  @search 500

  @doc "Filenames, slugs, handles, locales, keys — 255."
  @spec identifier() :: pos_integer()
  def identifier, do: @identifier

  @doc "Single-line free text: titles, names, labels, alt text — 1,000."
  @spec line() :: pos_integer()
  def line, do: @line

  @doc "Multi-line free text: descriptions, captions, excerpts — 4,000."
  @spec paragraph() :: pos_integer()
  def paragraph, do: @paragraph

  @doc "URLs — 2,048, the de-facto browser ceiling."
  @spec url() :: pos_integer()
  def url, do: @url

  @doc """
  A field constraint's regular expression and its message — 200. Not a text
  ceiling like the above: it bounds what an admin writes into a
  `FieldDefinition`'s `validation`, so the pattern stays cheap to run and to
  read (#2276).
  """
  @spec pattern() :: pos_integer()
  def pattern, do: @pattern

  @doc """
  The text of one search — 500 characters. Not a ceiling on stored text like the
  first four: Postgres parses a search text several times for one search, at a
  cost that grows faster than the text, and anyone may send one.
  """
  @spec search() :: pos_integer()
  def search, do: @search

  @doc """
  The constraints of an action or calculation argument that takes search text.
  Counted in codepoints: one grapheme may hold any number of them.

  An action's `prepare` that reads the text needs `only_when_valid?: true`: without
  it a refused text is still prepared, which embeds it for a semantic search and
  hides the reason for the refusal.
  """
  @spec search_text() :: keyword()
  def search_text, do: [max_length: @search, length_count: :codepoints]

  @doc """
  `text` cut to what `search_text/0` accepts, for a search Kiln makes itself or
  a page that shortens instead of refusing.
  """
  @spec cut_search(String.t()) :: String.t()
  def cut_search(text) when byte_size(text) <= @search, do: text

  def cut_search(text) do
    # No codepoint is longer than 4 bytes, so the rest need not be walked.
    text
    |> binary_slice(0, 4 * @search)
    |> String.codepoints()
    |> Enum.take(@search)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
  end

  @doc "Every ceiling, for the test that enumerates them."
  @spec all() :: [pos_integer()]
  def all, do: [@identifier, @line, @url, @paragraph]
end
