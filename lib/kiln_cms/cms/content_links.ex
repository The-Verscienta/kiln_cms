defmodule KilnCMS.CMS.ContentLinks do
  @moduledoc """
  Reference edges: the `KilnCMS.CMS.ContentLink` rows that mirror a record's
  `:reference` custom fields (#1594, decision D20 in
  `docs/content-organization-plan.md`).

  A `:reference` field stores a snapshot in `custom_fields` —
  `%{"id", "type", "slug", "title"}` — and that value keeps its shape and its
  meaning for every reader of 1.0. What the snapshot cannot do is answer
  "what links here": that took a jsonb scan across every content table. So
  every live reference value now also has an edge:

    * `kind: :reference`, `field` the custom field's name, `position` its place
      in the field (always 0 for a single reference);
    * `source_type` / `target_type` the content type names of both ends, in the
      same vocabulary as the snapshot's `"type"`;
    * `metadata` the connection's link values — the snapshot's `"link"` map
      (R3), `%{}` when it has none — so a filter on link data
      (`custom_filter[field.link.name]`) reads the indexed edge table, never
      the jsonb snapshot.

  ## When edges are written

  `KilnCMS.CMS.Changes.SyncReferenceLinks` calls `reconcile/1` after every
  content write whose **live** `custom_fields` changed — a create, a save, a
  version restore, publishing a working copy, an unpublish folding one. The
  edges are rebuilt from the stored value, never from the request, so the
  snapshot and the edge cannot disagree.

  A published record's working copy holds its draft custom fields in
  `working_fields` (docs/working-copy.md). Those are **not** edges: a
  reference nobody can follow yet is not a link. It becomes one when
  `publish_changes` moves it into the live column.

  A hard delete (`:purge`, `:purge_expired`) removes the record's outgoing edges. Edges pointing
  **at** a trashed or purged record stay: they are the broken references the
  backlinks panel and `broken/2` report, and they go away when the referrer is
  next saved with the field cleared or re-pointed.

  ## Existing data

  `KilnCMS.CMS.ContentLinks.Backfill` writes the edges for references stored
  before 1.1, from a data migration and from `mix kiln.links.backfill`.
  """

  require Ash.Expr
  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Bookkeeping
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.ReferenceSnapshots

  @typedoc "One edge a record's custom fields imply."
  @type edge :: %{
          field: String.t(),
          target_id: Ash.UUID.t(),
          target_type: String.t() | nil,
          position: non_neg_integer(),
          metadata: map()
        }

  @doc """
  The reference edges `custom_fields` implies, given the record's top-level
  field definitions (`reference_definitions/1`). Values that are not a
  resolved snapshot (no uuid `"id"` in its 36-character text form,
  `ReferenceSnapshots.canonical_id/1`) imply nothing; a list value implies one
  edge per element, in order. An edge's `target_id` is the id in lower case,
  so a target named twice in one field, in either case, is one edge, at its
  last place.

  A reference inside a group row or a flexible field's item (#2282) implies an
  edge too, keyed by its **definition path**: `field` is the dotted path from
  the top-level field through the item type to the sub-field
  (`sections.hero.cta`; a group's is `visits.doctor`; a nested flexible field
  adds its own steps, `sections.section.rows.row.cta`). The path names
  definitions, never positions or item ids, so reordering items, adding one or
  removing another leaves an edge alone, and two items naming one target imply
  one edge. Such an edge has `position` 0 and no link values, is uncapped and
  has no inverse; it behaves as `on_target_delete: :keep`
  (`Changes.ClearReferenceOptions`). A path longer than `ContentLink.field`
  allows (`KilnCMS.Limits.line/0`, 1,000 characters) implies no edge.
  """
  @spec desired(map() | nil, [struct()]) :: [edge()]
  def desired(custom_fields, definitions) when is_map(custom_fields) do
    Enum.flat_map(definitions, fn definition ->
      walk(definition, Map.get(custom_fields, definition.name), definition.name)
    end)
  end

  def desired(_custom_fields, _definitions), do: []

  # `value` is what `definition` stores, `path` its dotted definition path.
  defp walk(%{field_type: :reference} = definition, value, path) do
    value
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.flat_map(&edge(&1, definition, path))
  end

  defp walk(%{field_type: :group} = definition, value, path) do
    subs = FieldDefinition.group_fields(definition)

    for row <- List.wrap(value), is_map(row), sub <- subs do
      walk(sub, Map.get(row, sub.name), path <> "." <> sub.name)
    end
    |> Enum.concat()
  end

  defp walk(%{field_type: :flexible} = definition, value, path) do
    types =
      Map.new(
        FieldDefinition.item_types(definition),
        &{&1.name, {&1, FieldDefinition.group_fields(&1)}}
      )

    for %{} = item <- List.wrap(value),
        {type, subs} <- List.wrap(Map.get(types, item["_type"])),
        sub <- subs do
      # A setting lives under the item's `_settings`.
      stored =
        if sub.item_setting,
          do: item |> Map.get("_settings") |> item_setting(sub.name),
          else: Map.get(item, sub.name)

      walk(sub, stored, "#{path}.#{type.name}.#{sub.name}")
    end
    |> Enum.concat()
  end

  defp walk(_definition, _value, _path), do: []

  defp item_setting(%{} = settings, name), do: Map.get(settings, name)
  defp item_setting(_settings, _name), do: nil

  # `position` is the value's place in a top-level list; a reference inside a
  # row or item always has 0 (see `desired/2`).
  defp edge({%{"id" => id} = value, position}, definition, path) do
    target_id = ReferenceSnapshots.canonical_id(id)

    if target_id && path_fits?(path) do
      [
        %{
          field: path,
          target_id: target_id,
          target_type: string_or(value["type"], only_target(definition)),
          position: if(path == definition.name, do: position, else: 0),
          metadata: link_values(value)
        }
      ]
    else
      []
    end
  end

  defp edge(_value, _definition, _path), do: []

  # `ContentLink.field` is capped (`KilnCMS.Limits.line/0`). A nested path can
  # outgrow it (up to 3 item levels of long names): such a reference implies
  # no edge, as one to a non-uuid id does, rather than raising inside a save.
  # The value stays in `custom_fields`; only the reverse list misses it.
  defp path_fits?(path), do: String.length(path) <= KilnCMS.Limits.line()

  defp link_values(%{"link" => %{} = link}), do: link
  defp link_values(_value), do: %{}

  # A snapshot names its own type (and every value R2's polymorphic fields
  # store does); a bare legacy value falls back to the field's type only when
  # the field allows just one.
  defp only_target(definition) do
    case KilnCMS.CMS.FieldDefinition.reference_targets(definition) do
      [only] -> only
      _none_or_several -> nil
    end
  end

  defp string_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp string_or(_value, fallback), do: fallback

  @doc """
  The top-level field definitions governing `record` that imply reference
  edges — a `:reference` field, or a `:group` / `:flexible` field with a
  `:reference` sub-field anywhere in its tree (#2282) — with their sub-field
  and item-type trees loaded. Read as the cms bookkeeping (registry metadata,
  not user data) and failing closed: a refused read raising beats reconciling
  against "no reference fields", which would delete every edge the record has.
  """
  @spec reference_definitions(struct()) :: [struct()]
  def reference_definitions(%resource{} = record) do
    opts = [actor: Bookkeeping.system(), authorize_with: :error, tenant: record.org_id]

    cond do
      function_exported?(resource, :__kiln_dynamic_entry__, 0) ->
        case Map.get(record, :type_definition_id) do
          nil -> []
          id -> CMS.field_definitions_for_definition!(id, opts)
        end

      function_exported?(resource, :__kiln_content_type__, 0) ->
        CMS.field_definitions_for!(resource.__kiln_content_type__(), opts)

      true ->
        []
    end
    |> Enum.filter(&references?/1)
  end

  defp references?(%{field_type: :reference}), do: true

  defp references?(%{field_type: :group} = definition),
    do: definition |> FieldDefinition.group_fields() |> Enum.any?(&references?/1)

  defp references?(%{field_type: :flexible} = definition) do
    definition
    |> FieldDefinition.item_types()
    |> Enum.flat_map(&FieldDefinition.group_fields/1)
    |> Enum.any?(&references?/1)
  end

  defp references?(_definition), do: false

  @doc """
  Bring `record`'s outgoing reference edges in line with its live
  `custom_fields`: create the missing ones, delete the ones no value implies
  any more, and replace any whose target type, position or link values
  (`metadata`, R3) moved. Idempotent.

  Refuses with a `custom_fields` error — writing nothing — when the write
  *adds* a connection to a target that a field's `max_sources` (R1b) says is
  full. See "Limits on the target side" below.

  ## Limits on the target side

  `max_sources` bounds how many records may connect to one target through a
  field. It is checked here because this is where the edge is written, inside
  the source's own write — so every path that connects a record (the editor,
  a reverse edit, an API write, *Publish changes* folding a working copy) is
  held to it, and none can skip it.

    * Only a target the write **adds** is checked: one this record did not
      already connect to through the field. Removing or reordering is never
      refused, and a record already connected keeps its place when the cap
      is tightened below the count.
    * Every edge counts, whatever its source's state: a draft or a trashed
      source holds its slot, because trash keeps edges and a restore must not
      overfill the target.
    * Race-safe: before counting, the write takes a transaction-scoped
      advisory lock per `(org, source type, field, target)` — in sorted
      order, so two writes never wait on each other in a cycle — the pattern
      `KilnCMS.Notifications` uses for its once-only inserts. A second writer
      to the same target through the same field waits for the first to commit
      or roll back, then counts its edge.
    * The refusal names the count, never the other sources.
  """
  @spec reconcile(struct()) :: :ok | {:error, Exception.t()}
  def reconcile(record) do
    definitions = reference_definitions(record)

    wanted =
      record
      |> Map.get(:custom_fields)
      |> desired(definitions)
      |> Map.new(&{{&1.field, &1.target_id}, &1})

    existing = existing(record)
    source_type = ContentTypes.type_name_for(record)

    with :ok <- check_capacity(record, source_type, definitions, wanted, existing) do
      write(record, source_type, wanted, existing)
    end
  end

  @doc """
  Insert the nested reference edges (a group row's or a flexible item's,
  keyed by dotted path, #2282) that `record`'s live `custom_fields` implies
  and that it does not have, built as `reconcile/1` builds them. Returns how
  many it inserted.

  Insert-only, for `mix kiln.links.backfill --reconcile` (#3357): it never
  deletes, realigns or replaces an edge, and never touches a top-level one
  (the SQL backfill owns those). An edge already held for a (path, target)
  stays as it is, whatever its target type. A nested edge is uncapped, so
  there is no `max_sources` check and no advisory lock. Nothing of the record
  itself is written.

  Each edge is inserted with `insert_edge/3`, so one another writer committed
  after `existing/1` read counts as held rather than failing the run (or the
  transaction around it).
  """
  @spec insert_nested(struct()) :: non_neg_integer()
  def insert_nested(record) do
    held = record |> existing() |> MapSet.new(&{&1.field, &1.target_id})
    source_type = ContentTypes.type_name_for(record)

    record
    |> Map.get(:custom_fields)
    |> desired(reference_definitions(record))
    |> Enum.filter(&String.contains?(&1.field, "."))
    |> Map.new(&{{&1.field, &1.target_id}, &1})
    |> Enum.reject(fn {key, _edge} -> MapSet.member?(held, key) end)
    |> Enum.count(fn {_key, edge} -> insert_edge(record, source_type, edge) == :inserted end)
  end

  @doc """
  Insert one reference edge of `record` unless its (source, target, kind,
  field) identity is already taken, in which case the row there is left
  untouched and this returns `:held`. An `ON CONFLICT … DO UPDATE … WHERE
  false` upsert on `:unique_field_link`, through the plain `:create` action:
  a conflict neither raises nor aborts an enclosing transaction.
  """
  @spec insert_edge(struct(), String.t() | nil, edge()) :: :inserted | :held
  def insert_edge(record, source_type, edge) do
    link =
      edge
      |> Map.merge(%{source_id: record.id, source_type: source_type, kind: :reference})
      |> CMS.create_content_link!(
        write_opts(record) ++
          [
            upsert?: true,
            upsert_identity: :unique_field_link,
            upsert_fields: [],
            upsert_condition: Ash.Expr.expr(false),
            return_skipped_upsert?: true
          ]
      )

    if link.__metadata__[:upsert_skipped], do: :held, else: :inserted
  end

  defp write(record, source_type, wanted, existing) do
    stale =
      Enum.reject(existing, fn link ->
        case Map.get(wanted, {link.field, link.target_id}) do
          nil ->
            false

          want ->
            link.target_type == want.target_type and link.position == want.position and
              link.metadata == want.metadata
        end
      end)

    kept = MapSet.new(existing -- stale, &{&1.field, &1.target_id})
    opts = write_opts(record)

    Enum.each(stale, &CMS.destroy_content_link!(&1, opts))

    for {key, want} <- wanted, not MapSet.member?(kept, key) do
      want
      |> Map.merge(%{source_id: record.id, source_type: source_type, kind: :reference})
      |> CMS.create_content_link!(opts)
    end

    :ok
  end

  # The targets this write adds through a capped field, locked in sorted
  # order, then counted one by one; the first full one refuses the write.
  defp check_capacity(record, source_type, definitions, wanted, existing) do
    caps =
      for %{max_sources: max} = definition <- definitions,
          is_integer(max),
          into: %{},
          do: {definition.name, definition}

    linked = MapSet.new(existing, &{&1.field, &1.target_id})

    additions =
      wanted
      |> Map.keys()
      |> Enum.filter(fn {field, _target} = key ->
        Map.has_key?(caps, field) and not MapSet.member?(linked, key)
      end)
      |> Enum.sort_by(fn {field, target} -> {target, field} end)

    Enum.each(additions, fn {field, target} ->
      lock_target(record.org_id, source_type, field, target)
    end)

    Enum.find_value(additions, :ok, fn {field, target} ->
      definition = Map.fetch!(caps, field)
      count = connected_count(record, source_type, field, target)

      if count >= definition.max_sources,
        do: {:error, full_error(definition, record, target, count)}
    end)
  end

  @doc """
  Take the transaction-scoped advisory lock that serializes writers adding a
  connection to `target_id` through one field (`max_sources`, R1b). Shared
  with a graduated field's join resource (`KilnCMS.CMS.JoinGraduation.SourceCap`),
  so the field and its join table never count past each other.
  """
  @spec lock_target(Ash.UUID.t(), String.t(), String.t(), Ash.UUID.t()) :: :ok
  def lock_target(org_id, source_type, field, target_id) do
    # Keyed by the canonical id, so writers naming one target in either case
    # take the same lock.
    target = ReferenceSnapshots.canonical_id(target_id) || target_id

    KilnCMS.Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "kiln:reference_cap:#{org_id}:#{source_type}:#{field}:#{target}"
    ])

    :ok
  end

  # How many OTHER records connect to `target_id` through this field. Read as
  # the cms bookkeeping with `authorize_with: :error`: a refused read must
  # fail the write, not pass the cap as "nobody connects to it yet". Not
  # capped at `max`: after a cap is tightened the count may be above it, and
  # the message says so.
  defp connected_count(record, source_type, field, target_id) do
    target_id
    |> CMS.list_references_to!(%{field: field, source_type: source_type},
      actor: Bookkeeping.system(),
      authorize_with: :error,
      tenant: record.org_id,
      query: [select: [:id, :source_id]]
    )
    |> Enum.count(&(&1.source_id != record.id))
  end

  # Names the count and the target the writer chose — its title, from the
  # snapshot the writer just stored — and never the records already
  # connected, which the writer may not be able to read.
  defp full_error(definition, record, target_id, count) do
    title =
      record
      |> Map.get(:custom_fields, %{})
      |> Map.get(definition.name)
      |> List.wrap()
      |> Enum.find_value(fn
        %{"id" => id, "title" => title} when is_binary(title) and title != "" ->
          if ReferenceSnapshots.canonical_id(id) == target_id, do: title

        _other ->
          nil
      end)

    target = if title, do: "“#{title}”", else: "the chosen record"

    Ash.Error.Changes.InvalidAttribute.exception(
      field: :custom_fields,
      message:
        "#{definition.label} (#{definition.name}) — #{target} is full: it already has " <>
          "#{count} of #{definition.max_sources} connected through this field",
      value: definition.name
    )
  end

  @doc """
  Numbers `record`'s curated related links (`kind: :related`, #2025) in the
  order of `ids`: the first named target gets position 0, the next 1. A link
  `ids` does not name keeps its position. Only rows whose position moves are
  written.

  Called after a content write that set the related list as a whole — the
  editor's `related_<type>_ids`, or a working copy's held list as it is
  published — once `manage_relationship` has created and removed the rows,
  so the list relates exactly these targets by then. Written as the cms
  bookkeeping (`:set_position`), like the reference edges.
  """
  @spec order_related(struct(), [Ash.UUID.t()]) :: :ok
  def order_related(record, ids) do
    index = ids |> Enum.map(&to_string/1) |> Enum.uniq() |> Enum.with_index() |> Map.new()

    record
    |> related_links()
    |> Enum.each(fn link ->
      case Map.fetch(index, to_string(link.target_id)) do
        {:ok, position} when position != link.position -> set_position!(record, link, position)
        _unchanged_or_unnamed -> :ok
      end
    end)
  end

  @doc """
  Places the targets `ids` names that `before` did not hold at the end of
  `record`'s related list, in `ids` order (#2025): `add_related_<type>_ids`
  appends, so its links go after the ones already there rather than at the
  default position 0, ahead of them.
  """
  @spec append_related(struct(), [Ash.UUID.t()], [Ash.UUID.t()]) :: :ok
  def append_related(record, before, ids) do
    links = related_links(record)
    held = MapSet.new(before, &to_string/1)
    by_target = Map.new(links, &{to_string(&1.target_id), &1})

    {added, kept} = Enum.split_with(links, &(to_string(&1.target_id) not in held))
    start = kept |> Enum.map(& &1.position) |> Enum.max(fn -> -1 end)
    added_targets = MapSet.new(added, &to_string(&1.target_id))

    ids
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
    |> Enum.filter(&MapSet.member?(added_targets, &1))
    |> Enum.with_index(start + 1)
    |> Enum.each(fn {target_id, position} ->
      link = Map.fetch!(by_target, target_id)
      if link.position != position, do: set_position!(record, link, position)
    end)
  end

  @doc """
  The target ids of `record`'s curated related links, in their order:
  position, then id, so links from before positions were kept (all 0) still
  come back the same way every time — the order `related_<type>s` loads in
  (`KilnCMS.CMS.RelatedOrder`), read as the cms bookkeeping.
  """
  @spec related_order(struct()) :: [Ash.UUID.t()]
  def related_order(record) do
    record
    |> related_links()
    |> Enum.sort_by(&{&1.position, &1.target_id})
    |> Enum.map(& &1.target_id)
  end

  # Read as the cms bookkeeping and failing closed, like `existing/1`: a
  # refused read must fail the write, not number nothing.
  defp related_links(record) do
    CMS.list_content_links!(
      actor: Bookkeeping.system(),
      authorize_with: :error,
      tenant: record.org_id,
      query: [
        filter: [source_id: record.id, kind: :related],
        select: [:id, :target_id, :position]
      ]
    )
  end

  defp set_position!(record, link, position),
    do: CMS.set_content_link_position!(link, %{position: position}, write_opts(record))

  @doc "Delete every outgoing reference edge of `record` (its hard delete)."
  @spec clear(struct()) :: :ok
  def clear(record) do
    opts = write_opts(record)
    record |> existing() |> Enum.each(&CMS.destroy_content_link!(&1, opts))
  end

  defp existing(record) do
    CMS.list_reference_links!(record.id,
      actor: Bookkeeping.system(),
      authorize_with: :error,
      tenant: record.org_id
    )
  end

  defp write_opts(record), do: [actor: Bookkeeping.system(), tenant: record.org_id]

  @doc """
  "What links here": the edges pointing at `record`, each with its `source`
  record loaded, as the actor sees them.

  Both halves are the actor's: the edge read is policy-checked
  (`Checks.LinkEndsReadable` — an edge whose source the actor may not read is
  not returned at all), and the sources are read under the same
  authorization, so a link the actor could not open is never offered.
  Returns `[%{link: ContentLink.t(), source: struct()}]`, ordered by `kind`,
  `field`, `position`.
  """
  @spec backlinks(struct(), keyword()) :: [%{link: struct(), source: struct() | nil}]
  def backlinks(record, opts) do
    opts = Keyword.put_new(opts, :tenant, record.org_id)

    links =
      CMS.list_backlinks!(record.id, Keyword.take(opts, [:actor, :tenant, :authorize?]))
      |> Enum.reject(&(&1.source_id == record.id))

    sources = load_sources(links, opts)

    links
    |> Enum.map(&%{link: &1, source: Map.get(sources, &1.source_id)})
    |> Enum.reject(&is_nil(&1.source))
  end

  # The referrers, by id, across every content resource — a link written
  # before 1.1 carries no `source_type`, so the type is not trusted to route
  # the read. A handful of reads, one per resource.
  defp load_sources([], _opts), do: %{}

  defp load_sources(links, opts) do
    ids = links |> Enum.map(& &1.source_id) |> Enum.uniq()
    read_opts = Keyword.take(opts, [:actor, :tenant, :authorize?])

    ContentTypes.blocks_resources()
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.flat_map(fn resource ->
      resource
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.select(source_fields(resource))
      |> Ash.read(read_opts)
      |> case do
        {:ok, records} -> records
        {:error, _error} -> []
      end
    end)
    |> Map.new(&{&1.id, &1})
  end

  # Enough to list and link a referrer; a dynamic entry also needs its type
  # definition to name its editor route.
  defp source_fields(resource) do
    base = [:id, :title, :slug, :state, :org_id]

    if Ash.Resource.Info.attribute(resource, :type_definition_id),
      do: [:type_definition_id | base],
      else: base
  end

  @doc """
  The `record`'s reference edges whose target the actor can no longer read —
  trashed, purged, or (for a reader who sees published content only)
  unpublished. Editors see trashed and purged targets here; a published-only
  reader would never be shown the edge in the first place.
  """
  @spec broken(struct(), keyword()) :: [struct()]
  def broken(record, opts) do
    opts = Keyword.put_new(opts, :tenant, record.org_id)
    read_opts = Keyword.take(opts, [:actor, :tenant, :authorize?])

    links =
      record.id
      |> CMS.list_reference_links!(read_opts)

    readable =
      KilnCMS.CMS.Checks.LinkEndsReadable.readable_ids(
        Keyword.get(opts, :actor),
        opts[:tenant],
        Enum.map(links, & &1.target_id)
      )

    Enum.reject(links, &MapSet.member?(readable, &1.target_id))
  end
end
