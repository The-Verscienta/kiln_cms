defmodule KilnCMS.CMS.ContentLinks.Backfill do
  @moduledoc """
  Rebuilds the top-level reference edges (#1594) from the stored
  `:reference` custom field values: writes the missing ones, realigns the
  position and link values of the ones that drifted, and deletes the edges no
  stored value holds any more.

  Run by the `BackfillReferenceLinks` data migration on upgrade, by
  `mix kiln.links.backfill`, and in a release by
  `bin/kiln_cms eval 'KilnCMS.Release.backfill_reference_links()'`.
  **Idempotent**: an edge that already exists is left alone (`ON CONFLICT DO
  NOTHING` on the link's unique identity), so a second run writes, realigns
  and removes nothing, and a run after a partial one completes it.

  ## What it writes

  The edges `KilnCMS.CMS.ContentLinks.desired/2` implies for a top-level
  `:reference` field, whatever shape the value has:

    * an object (a single reference) is one edge at position 0;
    * a list (`multiple: true`, #2289 R1) is one edge per element, at the
      element's index in the stored list, so `[a, "junk", b]` gives `a` at 0
      and `b` at 2;
    * an element counts only when its `"id"` is a uuid string; a bare string,
      `null`, `[]` or a non-uuid id implies nothing;
    * a target named twice in one list is one edge, at its **last** place, as
      `desired/2` keeps it;
    * `metadata` is the element's `"link"` when that is an object, else `{}`;
    * uuids compare case-insensitively: an id stored in upper case is the
      edge the `uuid` column holds in lower case, not a new one.

  The shape is read from the value (`jsonb_typeof`), never from the field
  definition's `multiple` flag, so a value stored before a single ↔ list flip
  is still read as what it is.

  Realign rewrites `position` and `metadata` of an existing edge that
  disagrees with the stored value.

  A save that lands while a run is in progress can race it in two ways, each
  lasting until that record's next changing save:

    * realign can set the edge back to the position or link values the value
      held when the run read it;
    * a save that removes a target can be crossed by the insert, which writes
      back the edge the save just deleted. That stale edge holds a target
      whose field is `on_target_delete: :restrict`.

  Run it in a quiet period.

  ## What it keeps

  The prune errs toward keeping: an edge stays while its source row still
  holds its target's id, as uuid text, under its field, in either shape and
  in any case, whatever the field definitions say. A bug in the prune deletes
  data, so it never joins the definitions and never compares positions.

  A reference inside a group row or a flexible item (#2282) has an edge keyed
  by its dotted definition path (`visits.doctor`). The backfill neither writes
  nor realigns those (field names never contain a dot, so the path is never a
  key of `custom_fields`); it keeps them while their source row exists, and a
  record's next changing save reconciles them. They are deleted with a purged
  source like any other edge. `insert_nested/1` (`mix kiln.links.backfill
  --reconcile`) writes the missing ones, and only that.

  ## Known differences from the write path

    * `target_type` falls back to the field's `target_type` when a value names
      no `"type"`; the write path also consults `target_types`, a later
      column. Snapshots carry `"type"` anyway, and realign leaves
      `target_type` alone, so the next changing save settles it.
    * It does not check a field's `max_sources` cap.

  ## Why SQL, not Ash

  A data migration runs against the schema *as of that migration*, and a
  later release's resources may select columns that do not exist yet when an
  install upgrades several releases at once. These statements name only the
  columns they need — the content tables' `id`, `org_id`, `custom_fields` (and
  `type_definition_id` on `entries`), the field definitions' `org_id`,
  `content_type`, `type_definition_id`, `name`, `field_type` and
  `target_type`, the type definitions' `id` and `name`, and `content_links` —
  none of which a minor release may drop. Never the definitions' `multiple`,
  `target_types`, `group_of_id`, `flex_of_id` or `link_of_id`: those came
  after the 1.1 data migration that runs this. One statement per content
  table and step, so a large table costs a few statements, not one round trip
  per row.

  It reads the **live** `custom_fields` column only. A published record's
  working copy (`working_fields`) is not a link until it is published, exactly
  as `KilnCMS.CMS.Changes.SyncReferenceLinks` treats it. Trashed records are
  included: their edges are kept for a restore, as the write path keeps them.
  """

  require Logger

  alias KilnCMS.CMS.ContentLinks
  alias KilnCMS.CMS.ContentTypes

  @typedoc "Edges inserted, realigned and deleted."
  @type result :: %{
          inserted: non_neg_integer(),
          updated: non_neg_integer(),
          deleted: non_neg_integer()
        }

  # A uuid, as text. `->> 'id'` is whatever a writer stored, and casting a
  # non-uuid to `::uuid` would abort the whole statement.
  @uuid ~S"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

  @doc "Insert the missing edges, realign the drifted ones, then delete the stale ones."
  @spec run(Ecto.Repo.t()) :: result()
  def run(repo \\ KilnCMS.Repo) do
    sources = sources()
    inserted = Enum.reduce(sources, 0, &(&2 + execute(insert_sql(&1), repo)))
    updated = Enum.reduce(sources, 0, &(&2 + execute(realign_sql(&1), repo)))
    deleted = execute(prune_sql(sources), repo)

    if inserted + updated + deleted > 0 do
      Logger.info(
        "reference links: #{inserted} written, #{updated} realigned, #{deleted} removed"
      )
    end

    %{inserted: inserted, updated: updated, deleted: deleted}
  end

  @doc false
  # Every statement `run/1` sends, for the guard that keeps them to columns
  # the 1.1 data migration's schema has.
  @spec statements() :: [String.t()]
  def statements do
    sources = sources()

    Enum.map(sources, &(&1 |> insert_sql() |> elem(0))) ++
      Enum.map(sources, &(&1 |> realign_sql() |> elem(0))) ++
      [sources |> prune_sql() |> elem(0)]
  end

  @typedoc """
  What `insert_nested/1` did: records visited, nested edges inserted, and
  records skipped because they were purged after their page was read.
  """
  @type nested_result :: %{
          visited: non_neg_integer(),
          inserted: non_neg_integer(),
          skipped: non_neg_integer()
        }

  @doc """
  Insert the nested reference edges (#2282) the stored values imply and no
  edge row holds: the `--reconcile` pass of `mix kiln.links.backfill`
  (#3357). Insert-only: it deletes, realigns and replaces nothing, nested or
  top-level, so it keeps this module's keep-bias.

  Walks every org's records in every content table whose org (or, for
  `entries`, whose type definition) has a `:group` or `:flexible` field, live
  and trashed alike, by an `id > cursor` keyset in pages of `:batch_size`
  (default 500). Each record goes through
  `KilnCMS.CMS.ContentLinks.insert_nested/1`, which builds the edges with
  `ContentLinks.desired/2`, exactly as a save does. The record is built from
  its row's `id`, `org_id`, `custom_fields` (and `type_definition_id`), never
  written: no version, no `updated_at`, no webhook, no firing. The edges are
  written as the cms bookkeeping in the record's own org.

  ## Racing a save

  Each record is its own short transaction, which first takes the row's
  `FOR NO KEY UPDATE` lock and reads its `custom_fields` under it. A save
  updates that row, so the two take turns on it: a save in flight finishes
  first and the run then reads what it stored and the edges it wrote; a save
  that comes second waits the few milliseconds the run holds the row, and its
  own reconcile then sees the run's edges. Neither fails, and neither writes
  an edge from a value the other replaced. Two runs at once take turns the
  same way. An edge some other writer commits in between (one that does not
  go through a save) is no error either: the insert is an upsert that leaves
  the row there alone and counts it as held (`ContentLinks.insert_edge/3`).

  Needs the application started (it reads field definitions through Ash), so
  unlike `run/1` it cannot run from a data migration.
  """
  @spec insert_nested(keyword()) :: nested_result()
  def insert_nested(opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, 500)

    result =
      Enum.reduce(
        content_resources(),
        %{visited: 0, inserted: 0, skipped: 0},
        &walk(&1, <<0::128>>, batch_size, &2)
      )

    if result.inserted > 0 do
      Logger.info("nested reference links: #{result.inserted} written")
    end

    result
  end

  @doc "The line `mix kiln.links.backfill --reconcile` prints for `insert_nested/1`'s counts."
  @spec nested_summary(nested_result()) :: String.t()
  def nested_summary(%{visited: visited, inserted: inserted, skipped: skipped}) do
    "Nested reference links: #{visited} records visited, #{inserted} written, " <>
      "#{skipped} skipped (purged mid-run), 0 removed."
  end

  # Bound parameters only; see `query/2`.
  # sobelow_skip ["SQL.Query"]
  defp walk({resource, _type} = source, cursor, batch_size, acc) do
    %{rows: rows} = source |> nested_page_sql() |> query([cursor, batch_size])
    acc = Enum.reduce(rows, acc, &insert_for(resource, &1, &2))

    if length(rows) < batch_size do
      acc
    else
      [id | _rest] = List.last(rows)
      walk(source, Ecto.UUID.dump!(id), batch_size, acc)
    end
  end

  # One record, in its own transaction, under its row lock (see "Racing a
  # save"). A row purged since its page was read is skipped.
  # Bound parameters only; see `query/2`.
  # sobelow_skip ["SQL.Query"]
  defp insert_for(resource, [id, org_id, type_definition_id], acc) do
    {:ok, outcome} =
      KilnCMS.Repo.transaction(
        fn ->
          case query(lock_sql(resource), [Ecto.UUID.dump!(id)]) do
            %{rows: [[custom_fields]]} ->
              resource
              |> struct(
                id: id,
                org_id: org_id,
                custom_fields: custom_fields,
                type_definition_id: type_definition_id
              )
              |> ContentLinks.insert_nested()

            %{rows: []} ->
              :purged
          end
        end,
        timeout: :infinity
      )

    case outcome do
      :purged -> %{acc | skipped: acc.skipped + 1}
      count -> %{acc | visited: acc.visited + 1, inserted: acc.inserted + count}
    end
  end

  # `insert_nested/1` reads only the row's `id`, `org_id`, `custom_fields`
  # and `type_definition_id`; `struct/2` drops the last for a compiled type.
  defp lock_sql(resource) do
    {"SELECT c.custom_fields FROM #{table(resource)} c WHERE c.id = $1 FOR NO KEY UPDATE", []}
  end

  # One keyset page of a table's rows whose definitions include a field that
  # can hold a nested reference. `$1` is the cursor, `$2` the page size, `$3`
  # a compiled type's name. No archive filter: trashed rows keep their edges.
  defp nested_page_sql({resource, :dynamic}) do
    sql = """
    SELECT c.id::text, c.org_id::text, c.type_definition_id::text
      FROM #{table(resource)} c
     WHERE c.id > $1
       AND EXISTS (SELECT 1 FROM field_definitions fd
                    WHERE fd.type_definition_id = c.type_definition_id
                      AND fd.field_type IN ('group', 'flexible'))
     ORDER BY c.id
     LIMIT $2
    """

    {sql, []}
  end

  defp nested_page_sql({resource, type}) do
    sql = """
    SELECT c.id::text, c.org_id::text, NULL::text
      FROM #{table(resource)} c
     WHERE c.id > $1
       AND EXISTS (SELECT 1 FROM field_definitions fd
                    WHERE fd.org_id = c.org_id
                      AND fd.content_type = $3
                      AND fd.type_definition_id IS NULL
                      AND fd.field_type IN ('group', 'flexible'))
     ORDER BY c.id
     LIMIT $2
    """

    {sql, [type]}
  end

  # Every table holding content, with how a row names its type and finds its
  # field definitions. Compiled types join their definitions on
  # `content_type`; the shared `entries` table (D17) joins on the row's own
  # `type_definition_id`, and its type name is that definition's name.
  defp sources do
    # `ContentTypes.all/0` keeps the domain resources that export
    # `__kiln_content_type__/0`, and `function_exported?/3` is false for a
    # module not yet loaded. Under `mix ecto.migrate` nothing has loaded them
    # (code is loaded on first use), so the migration saw no compiled type and
    # backfilled nothing. Load them first.
    Enum.map(content_resources(), fn
      {resource, :dynamic} -> {:dynamic, table(resource)}
      {resource, type} -> {:compiled, table(resource), type}
    end)
  end

  # Every content resource with its type name, or `:dynamic` for the shared
  # `entries` table, loaded first (see `sources/0`).
  defp content_resources do
    for domain <- ContentTypes.content_domains(),
        resource <- Ash.Domain.Info.resources(domain),
        do: Code.ensure_loaded(resource)

    compiled =
      for %{type: type, resource: resource} <- ContentTypes.all(), not is_nil(resource) do
        {resource, to_string(type)}
      end

    Enum.uniq(compiled) ++ [{KilnCMS.CMS.Entry, :dynamic}]
  end

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)

  # The edges one table's stored values imply, one row per (source, field,
  # target), as `ContentLinks.desired/2` builds them. `$1` is the uuid
  # pattern; a compiled type's name is `$2`.
  defp desired({:compiled, table, type}) do
    sql =
      desired_select(table, "$2::text", """
        JOIN field_definitions fd
          ON fd.org_id = c.org_id
         AND fd.content_type = $2
         AND fd.type_definition_id IS NULL
         AND fd.field_type = 'reference'
      """)

    {sql, [@uuid, type]}
  end

  defp desired({:dynamic, table}) do
    sql =
      desired_select(table, "td.name", """
        JOIN type_definitions td ON td.id = c.type_definition_id
        JOIN field_definitions fd
          ON fd.type_definition_id = c.type_definition_id
         AND fd.field_type = 'reference'
      """)

    {sql, [@uuid]}
  end

  # `DISTINCT ON … ORDER BY … e.ord DESC` keeps a target's last place in the
  # list, as `Map.new/2` over `desired/2` does. The `::uuid` cast is guarded
  # by its own `CASE`: Postgres does not promise to filter before it projects.
  defp desired_select(table, source_type, joins) do
    """
    SELECT DISTINCT ON (c.id, fd.name, lower(e.v ->> 'id'))
           c.org_id, c.id AS source_id, fd.name AS field,
           CASE WHEN (e.v ->> 'id') ~ $1 THEN (e.v ->> 'id')::uuid END AS target_id,
           (e.ord - 1)::integer AS position,
           CASE WHEN jsonb_typeof(e.v -> 'link') = 'object' THEN e.v -> 'link'
                ELSE '{}'::jsonb END AS metadata,
           #{source_type} AS source_type,
           COALESCE(CASE WHEN jsonb_typeof(e.v -> 'type') = 'string'
                         THEN NULLIF(e.v ->> 'type', '') END,
                    NULLIF(fd.target_type, '')) AS target_type
      FROM #{table} c
    #{joins}
     CROSS JOIN LATERAL (
       SELECT e.v, e.ord FROM #{elements("c.custom_fields -> fd.name")}
        WHERE jsonb_typeof(e.v -> 'id') = 'string' AND (e.v ->> 'id') ~ $1
     ) e
     ORDER BY c.id, fd.name, lower(e.v ->> 'id'), e.ord DESC
    """
  end

  # A stored value as a set of `(v, ord)` rows: a list's elements, an object
  # as a list of one, anything else (null, a string, a number) as none.
  defp elements(value) do
    "jsonb_array_elements(CASE jsonb_typeof(#{value}) WHEN 'array' THEN #{value} " <>
      "WHEN 'object' THEN jsonb_build_array(#{value}) ELSE '[]'::jsonb END) " <>
      "WITH ORDINALITY AS e(v, ord)"
  end

  defp insert_sql(source) do
    {desired, params} = desired(source)

    sql = """
    INSERT INTO content_links
      (id, org_id, source_id, target_id, kind, position, metadata, field, source_type, target_type)
    SELECT gen_random_uuid(), d.org_id, d.source_id, d.target_id, 'reference', d.position,
           d.metadata, d.field, d.source_type, d.target_type
      FROM (#{desired}) d
    ON CONFLICT DO NOTHING
    """

    {sql, params}
  end

  # Not `target_type`: see the moduledoc's known differences.
  defp realign_sql(source) do
    {desired, params} = desired(source)

    sql = """
    UPDATE content_links cl
       SET position = d.position, metadata = d.metadata
      FROM (#{desired}) d
     WHERE cl.kind = 'reference'
       AND cl.org_id = d.org_id
       AND cl.source_id = d.source_id
       AND cl.field = d.field
       AND cl.target_id = d.target_id
       AND (cl.position IS DISTINCT FROM d.position OR cl.metadata IS DISTINCT FROM d.metadata)
    """

    {sql, params}
  end

  # An edge whose source no longer holds that target under that field: the
  # value was cleared or re-pointed by something that bypassed the write path,
  # or the source was purged. One statement across every content table. A
  # nested path (`visits.doctor`) is kept while its source exists; see the
  # moduledoc.
  defp prune_sql(sources) do
    holders =
      sources
      |> Enum.map(fn
        {:compiled, table, _type} -> table
        {:dynamic, table} -> table
      end)
      |> Enum.uniq()
      |> Enum.map_join("\n   UNION ALL\n", fn table ->
        """
           SELECT 1 FROM #{table} c
            WHERE c.id = cl.source_id
              AND (strpos(cl.field, '.') > 0
                   OR EXISTS (SELECT 1 FROM #{elements("c.custom_fields -> cl.field")}
                               WHERE jsonb_typeof(e.v -> 'id') = 'string'
                                 AND lower(e.v ->> 'id') = cl.target_id::text))
        """
      end)

    sql = """
    DELETE FROM content_links cl
     WHERE cl.kind = 'reference'
       AND NOT EXISTS (
    #{holders}
       )
    """

    {sql, []}
  end

  # Every value is a bound parameter; the only interpolation is a table name
  # from the resource (`nested_page_sql/1`, `lock_sql/1`).
  # sobelow_skip ["SQL.Query"]
  defp query({sql, params}, leading),
    do: KilnCMS.Repo.query!(sql, leading ++ params, timeout: :infinity)

  # sobelow_skip ["SQL.Query"]
  defp execute({sql, params}, repo) do
    %{num_rows: rows} = repo.query!(sql, params, timeout: :infinity)
    rows
  end
end
