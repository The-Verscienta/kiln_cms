defmodule KilnCMS.Repo.Migrations.BackfillFormSubmissionLimitEmail do
  @moduledoc """
  Data migration (#3843): fills `form_submissions.limit_email`, which
  `form_submission_limit_email` added, for the entries stored before it.

  The rule is the one `KilnCMS.CMS.Changes.EnforceFormEntryLimits` applies
  at submit time: the entry's first email field, by the form's field order
  (`position`, then `name`), whose value is a JSON string that is not
  blank, trimmed of surrounding whitespace (`[[:space:]]`: spaces, tabs,
  line breaks, as `String.trim/1` trims them) and lowercased. A number or
  any other JSON value under an email field is skipped, as submit time
  skips a value that is not a string. An entry that filled no email field
  keeps NULL.

  Hand-written *data* migration: Ash owns the schema, but a backfill can't
  be generated. It runs in batches of 1,000 entries, each its own
  statement and commit (`@disable_ddl_transaction`), so no batch holds row
  locks on the whole table while it runs. Keyset over `id`, so an entry left
  NULL is never visited twice. Idempotent: only NULL rows are written, and a
  rerun recomputes the same value.

  The field lookup names the submission's `org_id` too, so it reads
  `form_fields_unique_form_field_index` (`org_id, form_id, name`) rather
  than scanning every form's fields for each entry.

  It runs in the migration although `docs/releasing.md` puts backfills in a
  job or a release task: the new release counts on the column from its
  first request, so a later backfill would reset every limited form's
  per-address counts until it ran. Only rows that get an address are
  written, so a rerun after an interrupted boot only reads.

  It keeps Ecto's migration lock (no `@disable_migration_lock`): two nodes
  booting at once (`bin/migrate && bin/server`) would otherwise both run
  the pass, and the second to finish would fail inserting its version into
  `schema_migrations`, failing `bin/migrate` and the boot. With the lock the
  second waits for the first, re-reads the versions and skips it. The lock
  is held by the migrator's own transaction (`LOCK TABLE schema_migrations`)
  on another connection for the whole pass; the batches run outside it and
  commit one by one. An idle lock-only transaction holds no snapshot, so it
  does not hold vacuum back.
  Entries the previous release stores during the rollout, or after a
  rollback, are left NULL; the count matches those on `data`
  (`EnforceFormEntryLimits.unstored_email_query/3`).

  It uses the form's fields as they are now, where submit time used them
  as they were then: an entry in a field since changed from text to email
  gets an address it did not count under before.

  `down/0` does nothing: the column's own migration drops it.
  """
  use Ecto.Migration

  @disable_ddl_transaction true

  @batch 1_000

  @next_ids """
  SELECT id FROM form_submissions WHERE id > $1 ORDER BY id LIMIT $2
  """

  # Only rows that get an address are written: one left NULL would be a new
  # row version (and index entries) for nothing.
  @fill """
  UPDATE form_submissions AS s
  SET limit_email = v.address
  FROM (
    SELECT t.id,
      (
        SELECT lower(regexp_replace(t.data ->> f.name, '^[[:space:]]+|[[:space:]]+$', '', 'g'))
        FROM form_fields AS f
        WHERE f.org_id = t.org_id
          AND f.form_id = t.form_id
          AND f.field_type = 'email'
          AND jsonb_typeof(t.data -> f.name) = 'string'
          AND regexp_replace(t.data ->> f.name, '^[[:space:]]+|[[:space:]]+$', '', 'g') <> ''
        ORDER BY f.position, f.name
        LIMIT 1
      ) AS address
    FROM form_submissions AS t
    WHERE t.id = ANY($1) AND t.limit_email IS NULL
  ) AS v
  WHERE s.id = v.id AND v.address IS NOT NULL
  """

  def up, do: fill(<<0::128>>)

  def down, do: :ok

  defp fill(after_id) do
    case repo().query!(@next_ids, [after_id, @batch]).rows do
      [] ->
        :ok

      rows ->
        ids = Enum.map(rows, fn [id] -> id end)
        repo().query!(@fill, [ids])
        fill(List.last(ids))
    end
  end
end
