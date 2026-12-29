defmodule KilnCMS.Repo.Migrations.DropQuotedRequestsFromRankscoreErrors do
  @moduledoc """
  Data migration: cuts the text a stored sync error quotes out of it.

  The plugin's half of the core's
  `20261227160000_drop_quoted_requests_from_stored_errors`, whose moduledoc has
  the reasons. A failed request was stored as the HTTP client's own error in a
  feed's `last_error` and an article's `note`, and one the client refuses to
  send quotes its URL, or a header: here the API key.

  A note can also hold Kiln's own words about the post, which quote what is
  wrong with it, so neither column is cut at its first quoted text. It is cut
  where an HTTP client's error, or the message of a crash, begins (`@error`), up
  to the end or to the sentence the plugin added after it (`@sentences`), and so
  is each further error in the same note.

  Hand-written *data* migration, for a rewrite of stored text can't be
  generated. It calls no app module, reads each table in batches of 1,000 rows
  by keyset over `id`, each batch its own statement and commit, and writes only
  a row whose text changes, so a rerun writes nothing. `updated_at`, which times
  an article's retry, is left as it is. It keeps Ecto's migration lock.

  `down/0` does nothing: the text is gone, which is the point.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch 1_000

  @columns [{"rankscore_feeds", "last_error"}, {"rankscore_articles", "note"}]

  # What a client's error, an answer or a crash's message starts with.
  @error Enum.join(
           [
             ~S"HTTPError\{",
             "invalid_request_target",
             "invalid_header_name",
             "invalid_header_value",
             "invalid request target",
             "invalid request method",
             "invalid header name",
             "invalid value for header",
             "is required for url",
             "invalid scheme",
             "must be empty or an absolute path",
             "cannot parse due to reason invalid_uri",
             "unexpected response body",
             "blocked redirect from",
             ~S"\{:fetch_crashed",
             "the import crashed",
             ~S"\{:http_status, [0-9]+(?=,)",
             ~S"\{:http_error, [0-9]+(?=,)"
           ],
           "|"
         )

  # What the plugin wrote after such an error, in the same note.
  @sentences Enum.join(
               [
                 "Publishing was switched off before this was published",
                 "Someone moved the post on before it was published",
                 "The post could not be read to publish it",
                 "Not published: "
               ],
               "|"
             )

  # Every such error in the text (`g`), each with what follows it. `{1,1}?` makes the whole expression take the shortest text it can.
  @quoted "(?:(#{@error}).*(?= (?:#{@sentences})|$)){1,1}?"

  # No stored text in the log, and no timeout: a batch waits for rows in use.
  @query_opts [timeout: :infinity, log: false]

  def up do
    for {table, column} <- @columns, do: clean(table, column, <<0::128>>)
  end

  def down, do: :ok

  defp clean(table, column, after_id) do
    cleaned = "regexp_replace(stored.#{column}, $3, '\\1…', 'g')"

    result =
      repo().query!(
        """
        WITH batch AS (
          SELECT id FROM #{table} WHERE id > $1 ORDER BY id LIMIT $2
        ), rewritten AS (
          UPDATE #{table} AS stored
          SET #{column} = #{cleaned}
          FROM batch
          WHERE stored.id = batch.id AND #{cleaned} <> stored.#{column}
        )
        SELECT id FROM batch ORDER BY id DESC LIMIT 1
        """,
        [after_id, @batch, @quoted],
        @query_opts
      )

    case result.rows do
      [[last_id]] -> clean(table, column, last_id)
      [] -> :ok
    end
  end
end
