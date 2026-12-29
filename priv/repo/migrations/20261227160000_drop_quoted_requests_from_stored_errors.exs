defmodule KilnCMS.Repo.Migrations.DropQuotedRequestsFromStoredErrors do
  @moduledoc """
  Data migration: cuts the text a stored error quotes out of it.

  Until this release a failed outbound request was stored as the HTTP client's
  own error, and one the client refuses to send quotes the request: the path
  and query of its URL, or a header's value. Either may be a credential (ADR
  0028). `KilnCMS.FetchError` keeps such text out from now on; this rewrites
  what is already stored.

    * The error columns in `@columns`, and the excerpt of a `retraction_lost`
      notice, which repeats a delivery's error, are cut at the first text they
      quote (`"…"`, or a binary's `<<…>>`). What comes before it is Kiln's own
      wording and the kind of error, and stays. So does an error that quotes
      nothing, such as a status or a timeout. Text that quoted something
      harmless is cut too: nothing here can tell the two apart.
    * Two texts name a URL or an answer without quoting it (`@unquoted`): they
      are cut there.
    * A refused redirect named the whole URL it came from: only its origin is
      kept. If the text was cut inside the URL, none of it is.
    * `oban_jobs.errors` holds the same errors as text of many workers, so it is
      cut only where an HTTP client's error or a provider's answer begins
      (`@job_error`), and all that follows is dropped. A job's other errors, its
      attempts and their times stay.

  Hand-written *data* migration: Ash owns the schema, but a rewrite of stored
  text can't be generated. It calls no app module: a migration must not change
  with the app.

  Each table is read in batches of 1,000 rows by keyset over `id`, each batch
  its own statement and commit (`@disable_ddl_transaction`). Only a row whose
  text changes is written, so a rerun writes nothing and an interrupted run
  starts over at little cost. `updated_at` is left as it is. The new text is
  worked out by Postgres from the row as it is when it is locked, so an error
  that a running node adds meanwhile is not lost, and no stored text reaches
  this process or the query log.

  It keeps Ecto's migration lock (no `@disable_migration_lock`): of two nodes
  booting at once, the second must wait and then skip it. It runs in the
  migration for the reason `20261227093012_mask_retraction_lost_excerpts`
  does: it needs nobody to remember it, and a database restored from an older
  backup is cleaned by the same boot.

  A node still on the previous release can store another such error after this
  has run. After a rolling upgrade, one that a delivery or a job stored in
  that window stays until it is pruned. A backup taken earlier holds
  the old text until it is deleted.

  `down/0` does nothing: the text is gone, which is the point.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch 1_000

  # The rows to look at, and the column. Every table's key is a uuid.
  @columns [
    {"webhook_deliveries", "last_error", "TRUE"},
    {"federation_deliveries", "last_error", "TRUE"},
    {"site_index_now", "last_error", "TRUE"},
    {"social_posts", "error", "TRUE"},
    {"external_links", "reason", "TRUE"},
    {"chain_checkpoints", "witness_error", "TRUE"},
    {"billing_webhook_events", "error", "TRUE"},
    {"billing_settings", "verification_error", "TRUE"},
    {"notifications", "excerpt", "event = 'retraction_lost'"}
  ]

  # Where a quoted string, a charlist or an inspected binary starts.
  @quoted ~S/(~c)?("|<<).*/

  # `SafeFetch` quoted the answer, which need not be a string, and Finch names
  # a URL without a scheme or a host as it is.
  @unquoted "(unexpected response body|is required for url): .*"

  # `KilnCMS.Webhooks.SafeUrl`'s reasons, in every release. Copied, since a
  # migration calls no app module.
  @reasons Enum.join(
             [
               "must be a valid URL with a host",
               "must use HTTPS",
               "must use HTTP or HTTPS",
               "must not target loopback or internal hostnames",
               ~S"must not target \.local hostnames",
               ~S"must not target \.internal hostnames",
               "must not target private or link-local addresses",
               "must not resolve to a private or link-local address",
               "hostname could not be resolved",
               "hostname resolution timed out"
             ],
             "|"
           )

  # `blocked redirect from <url>: <reason>`. The origin is kept only when one of
  # those reasons follows the URL and ends the text: a URL can itself hold a
  # space or a ": ". The userinfo ends at the last `@` before the path, as
  # `URI.parse/1` has it, so none may be left right after the host.
  @redirect ~S"blocked redirect from (https?://)([^/?#[:space:]]*@)?([^/?#@[:space:]]+)(?=[/?#]|: )[^[:space:]]*: " <>
              "(#{@reasons})$"
  @cut_redirect "blocked redirect from " <>
                  "(?!https?://[^/?#@[:space:]]+: (?:#{@reasons})$).*"

  # What an HTTP client's error, or an answer kept beside its status, starts
  # with in a job's error.
  @job_error "(" <>
               Enum.join(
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
                   ~S"\{:http_status, [0-9]+(?=,)",
                   ~S"\{:http_error, [0-9]+(?=,)"
                 ],
                 "|"
               ) <> ").*"

  # One statement: the next batch, its rewrite, and the last id it read.
  @clean_job_errors """
  WITH batch AS (
    SELECT id FROM oban_jobs WHERE id > $1 ORDER BY id LIMIT $2
  ), rewritten AS (
    UPDATE oban_jobs AS job
    SET errors = (
      SELECT array_agg(
        CASE
          WHEN entry ->> 'error' ~ $3 THEN
            jsonb_set(
              entry, '{error}', to_jsonb(regexp_replace(entry ->> 'error', $3, '\\1…'))
            )
          ELSE entry
        END
        ORDER BY position
      )
      FROM unnest(job.errors) WITH ORDINALITY AS stored (entry, position)
    )
    FROM batch
    WHERE job.id = batch.id AND EXISTS (
      SELECT 1 FROM unnest(job.errors) AS stored (entry)
      WHERE regexp_replace(entry ->> 'error', $3, '\\1…') <> entry ->> 'error'
    )
  )
  SELECT id FROM batch ORDER BY id DESC LIMIT 1
  """

  # The statements carry no stored text, but the log of this one should not
  # depend on that. No timeout: a batch's rewrite waits for rows in use.
  @query_opts [timeout: :infinity, log: false]

  def up do
    for {table, column, only} <- @columns, do: clean(table, column, only, <<0::128>>)
    clean_jobs(0)
  end

  def down, do: :ok

  defp clean(table, column, only, after_id) do
    cleaned = """
    regexp_replace(
      regexp_replace(
        regexp_replace(
          regexp_replace(stored.#{column}, $3, '…'),
          $4, '\\1'
        ),
        $5, 'blocked redirect from \\1\\3: \\4', 'i'
      ),
      $6, 'blocked redirect from …', 'i'
    )
    """

    result =
      repo().query!(
        """
        WITH batch AS (
          SELECT id FROM #{table} WHERE id > $1 ORDER BY id LIMIT $2
        ), rewritten AS (
          UPDATE #{table} AS stored
          SET #{column} = #{cleaned}
          FROM batch
          WHERE stored.id = batch.id AND #{only} AND #{cleaned} <> stored.#{column}
        )
        SELECT id FROM batch ORDER BY id DESC LIMIT 1
        """,
        [after_id, @batch, @quoted, @unquoted, @redirect, @cut_redirect],
        @query_opts
      )

    case result.rows do
      [[last_id]] -> clean(table, column, only, last_id)
      [] -> :ok
    end
  end

  defp clean_jobs(after_id) do
    case repo().query!(@clean_job_errors, [after_id, @batch, @job_error], @query_opts).rows do
      [[last_id]] -> clean_jobs(last_id)
      [] -> :ok
    end
  end
end
