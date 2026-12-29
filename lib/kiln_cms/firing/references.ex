defmodule KilnCMS.Firing.References do
  @moduledoc """
  Reference extraction + the re-fire wave (Kiln v2 — decision D13).

  References resolve/embed at fire time (decision A3), so a referrer's artifact
  goes stale when its target re-fires. This module:

    * `extract/1` / `references/1` — pull reference edges out of a typed block tree
    * `rebuild/4` — replace a document's outgoing edges (called on every fire)
    * `invalidate/3` — enqueue cycle-safe re-fire jobs for a changed doc's referrers

  References live in a block's DSL `:reference` field(s), for legacy content
  bridged to `Custom` in `data["ref"]` / `data["refs"]`
  (`%{"type" => "page"|"post", "id" => uuid}`), or in a `:reference` custom
  field's stored snapshot (`%{"id", "type", "slug", "title"}`).
  """
  alias KilnCMS.Blocks.{Columns, Custom, Gallery}
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ReferenceSnapshots
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.Firing
  alias KilnCMS.Firing.{Engine, RefireWorker}

  require Ash.Query
  require Logger

  # `"entry"` is the generic tier holding every admin-defined dynamic type
  # (D17) — one storage key, the dynamic name is recoverable from the row.
  # Compiled content types beyond these resolve through the ContentTypes
  # registry (see `type_atom/1`), so a `mix kiln.gen.content` type fires
  # without touching this module.
  @types %{"page" => :page, "post" => :post, "entry" => :entry}

  @doc "Reference edges out of a document: `[%{from: {type,id}, to: {type,id}}]`."
  @spec references(struct()) :: [%{from: {atom(), term()}, to: {atom(), term()}}]
  def references(document) do
    from = {Engine.document_type(document), document.id}

    document
    |> document_refs()
    |> Enum.map(&%{from: from, to: &1})
  end

  @doc """
  Every `{to_type, to_id}` a *document* references — its block tree plus the
  references that live on the document itself rather than in a block (#403).

  `extract/1` sees only blocks, which is all the re-fire wave ever needed. Media
  usage tracking needs the whole picture: an image can be a document's featured
  image or the value of a `:media` custom field without appearing in any block,
  and an editor asking "where is this used" before deleting it must be told
  about those too.
  """
  @spec document_refs(struct()) :: [{atom(), term()}]
  def document_refs(document) do
    blocks = document |> Map.get(:blocks) |> TypedBlocks.to_typed()

    targets(document, blocks)
  end

  # Everything a document points at, from its block tree and from itself. One
  # list for both `document_refs/1` and `rebuild/4`, so the usage view and the
  # re-fire graph cannot disagree about what a document references.
  defp targets(document, typed_blocks) do
    (extract(typed_blocks) ++
       media_refs(typed_blocks) ++
       document_media_refs(document) ++ document_content_refs(document))
    |> Enum.uniq()
  end

  # Media a document points at outside its blocks: the featured image, and any
  # `:media` custom field (whose stored shape is a resolved snapshot map, so the
  # id is read from it rather than from a bare uuid).
  defp document_media_refs(document) do
    featured = document |> Map.get(:featured_image_id) |> List.wrap()

    custom =
      document
      |> Map.get(:custom_fields)
      |> case do
        map when is_map(map) ->
          map |> Map.values() |> Enum.flat_map(&custom_field_media_id(&1, 0))

        _other ->
          []
      end

    (featured ++ custom)
    |> Enum.filter(&valid_uuid?/1)
    |> Enum.map(&{:media, &1})
  end

  # A `:media` custom field stores `%{"id", "url", "alt", ...}`; a `:reference`
  # field stores `%{"id", "type", "slug", "title"}` for a *document*. Both carry
  # an `"id"`, so matching on that alone recorded every content reference as a
  # media edge — asserting a media dependency on a row that is not a media item.
  # `"url"` is what distinguishes an asset from a document.
  defp custom_field_media_id(%{"id" => id, "url" => url}, _depth)
       when is_binary(id) and is_binary(url),
       do: [id]

  # A gallery media field stores a list of those snapshots.
  defp custom_field_media_id(list, depth) when is_list(list),
    do: Enum.flat_map(list, &custom_field_media_id(&1, depth))

  # An item of a `:flexible` field or a row of a `:group` keeps its media
  # sub-fields' snapshots in the map (#2282), found by shape down to
  # `ReferenceSnapshots.max_depth/0` levels, as the read-side walkers do. The
  # graph carries no path, only `{from, to}`: a media used only inside an item
  # is an edge of the document like any other, and counts as used.
  defp custom_field_media_id(value, depth) when is_map(value) and not is_struct(value) do
    if depth < ReferenceSnapshots.max_depth(),
      do: value |> Map.values() |> Enum.flat_map(&custom_field_media_id(&1, depth + 1)),
      else: []
  end

  defp custom_field_media_id(_value, _depth), do: []

  # Documents a document points at outside its blocks: its `:reference` custom
  # fields. A reference renders the target's slug and title into the referrer's
  # artifact, so it belongs in the re-fire graph exactly as a block reference
  # does — without the edge, renaming a target left every referrer firing the
  # old title (D13). The snapshot's `"type"` is the field's target type name
  # (`"page"`, a compiled type, or a dynamic type's name), the same vocabulary
  # block references use, so `type_atom/1` maps it to the storage-tier edge type.
  defp document_content_refs(document) do
    case Map.get(document, :custom_fields) do
      map when is_map(map) ->
        map |> Map.values() |> Enum.flat_map(&custom_field_content_ref(&1, 0))

      _other ->
        []
    end
  end

  # The full four-key snapshot `ApplyCustomFields` writes, and only that: a
  # `:json` custom field can hold any map, and `"type"` + `"id"` alone would
  # read an arbitrary JSON value as a content reference. A media snapshot never
  # matches (it has no `"type"`/`"slug"`/`"title"`, and carries a `"url"`), and
  # neither does an item of a flexible field, whatever its sub-fields are
  # called (`ReferenceSnapshots.snapshot?/1`).
  defp custom_field_content_ref(value, depth) when is_map(value) and not is_struct(value) do
    cond do
      ReferenceSnapshots.snapshot?(value) ->
        with id when is_binary(id) <- ReferenceSnapshots.canonical_id(value["id"]),
             atom when not is_nil(atom) <- type_atom(value["type"]) do
          [{atom, id}]
        else
          _not_a_reference -> []
        end

      depth < ReferenceSnapshots.max_depth() ->
        value |> Map.values() |> Enum.flat_map(&custom_field_content_ref(&1, depth + 1))

      true ->
        []
    end
  end

  # A multi-valued reference stores a list of those snapshots.
  defp custom_field_content_ref(list, depth) when is_list(list),
    do: Enum.flat_map(list, &custom_field_content_ref(&1, depth))

  defp custom_field_content_ref(_value, _depth), do: []

  @doc """
  Media referenced from a typed block tree.

  Separate from `extract/1` because a media id is *not* a DSL `:reference`
  field — image blocks carry a plain `media_id` string, and typing them as
  references would enrol media in the re-fire wave, which is a different
  decision from tracking usage.
  """
  @spec media_refs([struct()]) :: [{atom(), term()}]
  def media_refs(typed_blocks) do
    typed_blocks
    |> List.wrap()
    |> Enum.flat_map(&block_media_refs/1)
    |> Enum.uniq()
  end

  defp block_media_refs(%Columns{} = block),
    do: block |> Columns.child_blocks_flat() |> Enum.flat_map(&block_media_refs/1)

  # A gallery's ids sit inside an `{:array, :map}` field, so the field-name
  # convention below cannot see them — `images` does not end in `media_id`, and
  # the value is a list of maps rather than a list of ids. Left to the generic
  # clause a gallery records *no* media edges at all, which loses usage counts,
  # re-fire on media change, and delivery cache busts, all silently (#482).
  defp block_media_refs(%Gallery{} = block) do
    block
    |> Gallery.media_ids()
    |> Enum.filter(&valid_uuid?/1)
    |> Enum.map(&{:media, &1})
  end

  defp block_media_refs(%mod{} = block) do
    mod
    |> Kiln.Block.Info.fields()
    |> Enum.filter(&media_field?/1)
    |> Enum.flat_map(fn field -> block |> Map.get(field.name) |> List.wrap() end)
    |> Enum.filter(&valid_uuid?/1)
    |> Enum.map(&{:media, &1})
  end

  defp block_media_refs(_block), do: []

  # Named by convention (`media_id`, `image_id`, `poster_id`, …) because a media
  # pointer has no DSL type of its own. A block author gets tracking for free by
  # naming the field the way every existing block already does.
  defp media_field?(%{name: name}) do
    name = to_string(name)
    String.ends_with?(name, "media_id") or String.ends_with?(name, "image_id")
  end

  # A block's `media_id` is a free-text string field, so it can hold anything an
  # importer put there. Only a real uuid becomes an edge — `to_id` is a `:uuid`
  # column and a bulk insert of junk would fail the whole rebuild. A media id
  # is no reference, so it is not run through `ReferenceSnapshots.canonical_id/1`
  # (which content references above are): any form `Ecto.UUID.cast/1` takes is
  # one the column takes too, and media ids are only compared by the column.
  defp valid_uuid?(value) when is_binary(value), do: match?({:ok, _}, Ecto.UUID.cast(value))
  defp valid_uuid?(_value), do: false

  @doc "Distinct `{to_type, to_id}` targets referenced by a typed block list."
  @spec extract([struct()]) :: [{atom(), term()}]
  def extract(typed_blocks) do
    typed_blocks
    |> List.wrap()
    |> Enum.flat_map(&block_refs/1)
    |> Enum.uniq()
  end

  # The fire path has no request actor: it runs from `Engine.fire/2` inside
  # `FireWorker` / `RefireWorker` / `DeleteArtifacts`. `Firing.ReferenceEdge`'s
  # policies admit this actor by name (#1402) instead of the bypass that used
  # to be the only way into a `forbid_if always()` write path.
  defp system_actor, do: KilnCMS.SystemActor.new(:firing)

  @doc """
  Replace a document's outgoing edges to match its current references.

  Takes the `document` rather than its id because the edge set is no longer
  derivable from the block tree alone — a featured image, a `:media` custom
  field (#403) and a `:reference` custom field are references the document
  carries directly.
  """
  @spec rebuild(Ash.UUID.t(), atom(), struct(), [struct()]) :: :ok
  def rebuild(org_id, from_type, document, typed_blocks) do
    from_id = document.id

    # Tenant-scoped (epic #336): destroy/create only touch this org's edges, so a
    # rebuild can never delete or upsert across a tenant boundary. `org_id` is set
    # from the tenant (writable? false), so it's not in the built attrs maps.
    #
    # Both writes below run as the **system actor** (#1402) rather than
    # `authorize?: false`: `rebuild/4` is called from `Engine.fire/2` on the
    # fire path (workers, no request actor), and `Firing.ReferenceEdge`'s write
    # policy now admits that actor by name — the edge graph is system
    # bookkeeping derived from the document itself, closed to every person
    # (`forbid_if always()`), and the tenant bounds what it can touch.
    Firing.ReferenceEdge
    |> Ash.Query.filter(from_type == ^from_type and from_id == ^from_id)
    |> Ash.bulk_destroy!(:destroy, %{}, actor: system_actor(), tenant: org_id)

    document
    |> targets(typed_blocks)
    |> Enum.map(fn {to_type, to_id} ->
      %{from_type: from_type, from_id: from_id, to_type: to_type, to_id: to_id}
    end)
    |> Ash.bulk_create!(Firing.ReferenceEdge, :upsert,
      # Same fire-path actor as the destroy above (see that comment).
      actor: system_actor(),
      tenant: org_id,
      return_errors?: true,
      stop_on_error?: true,
      # The :edge identity spans every attribute, so a conflicting row is
      # already identical — bulk upsert just needs *some* field to "update".
      upsert_fields: [:to_id]
    )

    :ok
  end

  @doc """
  Enqueue re-fire jobs for everything that references `{to_type, to_id}`, skipping
  any node already in `visited` (cycle-safe). The originating doc's key should be
  in `visited` so it is not re-fired by its own wave.

  `through:` marks the jobs as passing through a node whose re-fire changed
  nothing, carrying that node's gated audiences (`KilnCMS.Firing.RefireWorker`
  explains why). Leave it out for a document that did change.

  `withdrawal: true` marks the wave as started by a write that took a document
  away from readers: an unpublish, a trash, an expiry, or a narrower audience.
  Its jobs drop each re-fired page's delivery cache on every node instead of
  on their own (`KilnCMS.Firing.RefireWorker`, "Which nodes drop the page").
  A re-fire passes on what its own job carried.
  """
  @spec invalidate(Ash.UUID.t(), atom(), term(), [String.t()], keyword()) :: :ok
  def invalidate(org_id, to_type, to_id, visited, opts \\ []) do
    # Always present, `nil` for a changed document, because Oban's unique check
    # matches the chosen keys by jsonb containment: a job without the key
    # would count as a duplicate of a pending pass-through job for the same
    # document, and that one may skip the fire this one needs.
    through =
      case Keyword.get(opts, :through) do
        nil -> nil
        audiences -> Enum.map(audiences, &to_string/1)
      end

    # Always present as well, `false` for an ordinary wave: a job without the
    # key is one queued by the release before it existed, and the worker runs
    # that as a withdrawal.
    withdrawal = Keyword.get(opts, :withdrawal, false) == true

    # Tenant-scoped `edges_to` (epic #336): a wave only ever sees same-org
    # referrers, so a re-fire can never cross a tenant boundary. `org_id` is
    # carried in the job args so the worker restores it as its tenant. Runs as
    # the system actor (#1402) — the wave is `FireWorker`/`RefireWorker` (and
    # `DeleteArtifacts`) with no request actor, `ReferenceEdge`'s read policy
    # admits it alongside editors, and only `{from_type, from_id}` pairs leave
    # this function, as job args.
    {:ok, edges} = Firing.edges_to(to_type, to_id, actor: system_actor(), tenant: org_id)

    edges
    |> Enum.map(&{&1.from_type, &1.from_id})
    |> Enum.uniq()
    |> Enum.reject(fn {ft, fid} -> key(ft, fid) in visited end)
    |> Enum.each(fn {ft, fid} ->
      %{
        "org_id" => org_id,
        "type" => to_string(ft),
        "id" => fid,
        "visited" => visited,
        "through" => through,
        "withdrawal" => withdrawal
      }
      |> RefireWorker.new()
      |> Oban.insert()
    end)

    :ok
  end

  @doc """
  The published documents whose fired artifacts embed `document`, as
  `%{type, id, slug, locale}` (#1925): what a consumer must refetch or purge
  when `document` changes, over and above the document itself.

  The same edges the re-fire wave walks (`invalidate/4`), read the same way:
  tenant-scoped, as the firing system actor. The referrers are then narrowed
  to the ones currently `:published`, because the list exists for a delivery
  consumer invalidating pages it serves, and a referrer that has since been
  unpublished or trashed has no page to invalidate. `type` is the public type
  name (`"recipe"`, not `"entry"`), as webhook event names use it.

  Best-effort by design: it runs inside a webhook notification after the
  write committed, so a failed read logs a warning and answers `[]` rather
  than cost the delivery.
  """
  @spec affected(struct()) :: [
          %{type: String.t(), id: Ash.UUID.t(), slug: String.t() | nil, locale: String.t() | nil}
        ]
  def affected(%{org_id: org_id} = document) do
    type = Engine.document_type(document)

    case Firing.edges_to(type, document.id, actor: system_actor(), tenant: org_id) do
      {:ok, edges} ->
        edges
        |> Enum.map(&{&1.from_type, &1.from_id})
        |> Enum.uniq()
        |> Enum.reject(&(&1 == {type, document.id}))
        |> Enum.group_by(fn {from_type, _id} -> from_type end, fn {_type, id} -> id end)
        |> Enum.flat_map(fn {from_type, ids} -> published_referrers(org_id, from_type, ids) end)
        |> Enum.sort_by(&{&1.type, &1.slug, &1.locale})

      {:error, error} ->
        Logger.warning(
          "affected-document lookup failed for #{type} #{document.id}: #{inspect(error)}"
        )

        []
    end
  end

  # The identity a consumer needs and nothing more: `org_id` and
  # `type_definition_id` only so `Engine.public_type/1` can name a dynamic
  # type. A select, so the bypass below cannot pull a block tree.
  @affected_select [:id, :slug, :locale, :org_id]

  defp published_referrers(org_id, type, ids) do
    case referrer_resource(type) do
      nil ->
        []

      resource ->
        select =
          if type == :entry, do: [:type_definition_id | @affected_select], else: @affected_select

        resource
        |> Ash.Query.filter(id in ^ids and state == :published)
        |> Ash.Query.select(select)
        # authorize?: false — ids the firing actor's edge read already
        # surfaced, tenant-scoped, published only, identity fields only; the
        # list goes to the operator's own webhook endpoints.
        |> Ash.read(authorize?: false, tenant: org_id)
        |> affected_rows(type)
    end
  end

  defp affected_rows({:ok, rows}, _type) do
    Enum.map(rows, fn row ->
      %{type: Engine.public_type(row), id: row.id, slug: row.slug, locale: row.locale}
    end)
  end

  defp affected_rows({:error, error}, type) do
    Logger.warning("affected-document load failed for #{type}: #{inspect(error)}")
    []
  end

  # A widely-used asset — a site logo, a shared stock photo — can be referenced
  # by every document on the site, and each referrer costs its own fetch. The
  # list is context for a delete decision, so a bounded sample plus a count is
  # worth more than a thousand-row list that blocks the LiveView to build.
  @usage_limit 25

  # What a usage row actually surfaces (`usage/3`'s map literal) — the select
  # pinned on every `load_any/3` read so the kept authorization bypass there
  # is structurally incapable of pulling more.
  @usage_select [:id, :title, :state]

  @doc """
  The documents that reference a media item (#403).

  Answers "where is this used" before a delete or a replace. Reads the same
  edges the fire path already maintains, so it costs one indexed lookup plus one
  fetch per referrer rather than a scan of every document's block tree. Returns
  at most `#{@usage_limit}` entries alongside the true total.

  > #### Published references only {: .warning}
  >
  > Edges are written when a document **fires**, which happens on publish. A
  > draft that has never been published references nothing as far as this is
  > concerned, so an image used only by drafts reports as unused. Deletes are
  > soft (AshArchival), so a restore covers the mistake either way.

  Referrers whose record has since been purged are dropped rather than reported
  as a broken row: an edge outlives a hard delete (`reference_source?: false` is
  the same trade the version tables make), and an editor asking what uses an
  image does not want to be told about documents that no longer exist.

  The edge read runs as `actor` under `Firing.ReferenceEdge`'s read policy
  (editors-and-up), so the caller's authorization decides whether the graph is
  visible at all (#1309). `actor` must be an actual actor — a system caller
  with no actor would silently get the same empty answer a denied one gets,
  and "confidently unused" is the one wrong answer this function must never
  give, so `nil` is rejected at the head. The per-referrer record loads keep
  a deliberate bypass — see `load_any/3`.

  `total` and `items` agree about referrers that no longer resolve (trashed or
  purged since their edge was written): both count only live referrers, so the
  drawer never claims "and 1 more" above rows it cannot show. A failed edge
  read logs a warning and reports zero usages — the caller surface is
  best-effort context, but the failure must not be silent.
  """
  @spec usages(Ash.UUID.t(), term(), map()) :: %{
          total: non_neg_integer(),
          items: [map()]
        }
  def usages(org_id, media_id, actor) when is_map(actor) do
    # Actor-authorized (#1309): `Firing.ReferenceEdge`'s read policy admits
    # editors-and-up (`OrgEditor`) — exactly `MediaLive`'s
    # `:live_editor_required` audience, so the `authorize?: false` this held is
    # gone. A denied read comes back `{:ok, []}` rather than `{:error,
    # Forbidden}` only because config.exs sets
    # `no_filter_static_forbidden_reads?: false` (Ash's own default errors), so
    # the error branch below is reachable — and must stay loud, because a
    # silent empty here reads as "safe to delete".
    case Firing.edges_to(:media, media_id, actor: actor, tenant: org_id) do
      {:ok, edges} ->
        referrers =
          edges
          |> Enum.map(&{&1.from_type, &1.from_id})
          |> Enum.uniq()
          |> live_referrers(org_id)

        items =
          referrers
          |> Enum.take(@usage_limit)
          |> Enum.flat_map(fn {type, id} -> usage(org_id, type, id) end)
          |> Enum.sort_by(& &1.title)

        %{total: length(referrers), items: items}

      {:error, error} ->
        Logger.warning("media usage lookup failed for #{media_id}: #{inspect(error)}")
        %{total: 0, items: []}
    end
  end

  @doc """
  How many published documents reference each of `media_ids` (#403).

  One query for a whole grid (plus one existence probe per referrer type), so
  the media library can warn *at the point of deletion* rather than only inside
  a drawer the editor may never open — which is what the issue asked for. Ids
  with no referrers are absent from the map. Reads as `actor` under
  `Firing.ReferenceEdge`'s read policy, like `usages/3`, and — also like
  `usages/3` — counts only referrers that still resolve, so this count and the
  drawer's list agree about referrers trashed or purged since their edge was
  written. A failed read logs and reports no counts; `nil` actors are rejected
  (see `usages/3`).
  """
  @spec usage_counts(Ash.UUID.t(), [term()], map()) :: %{
          optional(term()) => pos_integer()
        }
  def usage_counts(_org_id, [], actor) when is_map(actor), do: %{}

  def usage_counts(org_id, media_ids, actor) when is_map(actor) do
    Firing.ReferenceEdge
    |> Ash.Query.filter(to_type == :media and to_id in ^media_ids)
    |> Ash.Query.select([:to_id, :from_type, :from_id])
    # Actor-authorized (no more bypass), tenant-scoped — see `usages/3`, which
    # also explains why a denied read is `{:ok, []}` here (config-dependent)
    # and why the error branch logs instead of raising.
    |> Ash.read(actor: actor, tenant: org_id)
    |> case do
      {:ok, edges} ->
        edges = Enum.uniq_by(edges, &{&1.to_id, &1.from_type, &1.from_id})

        live =
          edges
          |> Enum.map(&{&1.from_type, &1.from_id})
          |> Enum.uniq()
          |> live_referrers(org_id)
          |> MapSet.new()

        edges
        |> Enum.filter(&MapSet.member?(live, {&1.from_type, &1.from_id}))
        |> Enum.frequencies_by(& &1.to_id)

      {:error, error} ->
        Logger.warning("media usage counts failed: #{inspect(error)}")
        %{}
    end
  end

  # Which of `referrers` still resolve to a live (unarchived) row — one
  # existence probe per distinct referrer type, ids only. Edges outlive both
  # trash and purge by design (see the moduledoc), so without this the grid's
  # count warns about referrers the drawer's list cannot show. On a failed
  # probe the referrers are kept: over-warning beats silently under-warning
  # at a delete decision.
  defp live_referrers(referrers, org_id) do
    referrers
    |> Enum.group_by(fn {type, _id} -> type end, fn {_type, id} -> id end)
    |> Enum.flat_map(fn {type, ids} ->
      ids |> live_ids(org_id, type) |> Enum.map(&{type, &1})
    end)
  end

  defp live_ids(ids, org_id, type) do
    case referrer_resource(type) do
      nil ->
        []

      resource ->
        resource
        |> Ash.Query.filter(id in ^ids)
        |> Ash.Query.select([:id])
        # authorize?: false — deliberately, as in `load_any/3` below: the
        # completeness argument is identical — a type-scoped editor must
        # still be warned about out-of-scope referrers — and only the id
        # comes back. Tenant-scoped like every read in this module.
        |> Ash.read(authorize?: false, tenant: org_id)
        |> case do
          {:ok, rows} -> Enum.map(rows, & &1.id)
          _error -> ids
        end
    end
  end

  # The storage-tier resource for a referrer type — the same mapping
  # `load_any/3` expresses through `CMS.get_*`.
  defp referrer_resource(:page), do: KilnCMS.CMS.Page
  defp referrer_resource(:post), do: KilnCMS.CMS.Post
  defp referrer_resource(:entry), do: KilnCMS.CMS.Entry

  defp referrer_resource(type) do
    case CMS.ContentTypes.get(type) do
      %{source: :compiled, resource: resource} -> resource
      _ -> nil
    end
  end

  defp usage(org_id, type, id) do
    case load_any(org_id, type, id) do
      {:ok, record} ->
        [
          %{
            type: type,
            id: id,
            title: record.title,
            state: record.state,
            kind: editor_kind(record)
          }
        ]

      :error ->
        []
    end
  end

  # The segment `/editor/content/:kind/:id` expects. `from_type` is the STORAGE
  # tier, so every dynamic type is stored as `:entry` — and `/editor/content/entry/…`
  # resolves to no descriptor and bounces the editor back to `/editor`. The
  # record itself knows its own dynamic name.
  defp editor_kind(%KilnCMS.CMS.Entry{} = record) do
    # A dynamic entry's editor segment is its own type's NAME, which lives on
    # its definition — `:entry` is only the storage tier.
    #
    # authorize?: false — editor-gated caller (see `load_any/3`), and
    # `TypeDefinition` reads are open to `OrgEditor` anyway; only `name` is
    # used. `tenant: record.org_id`
    # because `TypeDefinition` is org-scoped: the id comes off a same-org row,
    # and under strict tenancy a tenant-less read would error and leave `kind`
    # nil (#1309).
    case CMS.get_type_definition(record.type_definition_id,
           authorize?: false,
           tenant: record.org_id
         ) do
      {:ok, definition} -> definition.name
      _other -> nil
    end
  end

  defp editor_kind(%module{}), do: CMS.ContentTypes.type_name(module)

  # `load_published/3` deliberately answers only for published documents — the
  # re-fire wave has no business with drafts. This one loads whatever is there,
  # so a document unpublished since it last fired still shows as a usage.
  # Every head bypasses the content read policy — kept DELIBERATELY when the edge
  # reads gained an actor (#1309): the referrer list is context for a delete
  # decision and must be complete. Under the content read policy a type-scoped
  # editor (#332 `readable_types`) would not see draft referrers of an
  # out-of-scope type, and a referrer hidden here reads as "unused" — the exact
  # mistake the list exists to prevent. The fetch is by an id the (actor-
  # authorized) edge read already surfaced, tenant-scoped, and the select
  # below makes "only `title`/`state`/`kind` leave this module" structural
  # rather than comment-enforced: a bypassed read of a full row (block tree,
  # access hashes) would hand a future field addition a leak for free, and it
  # also loads up to @usage_limit whole documents to read one string each.
  #
  # authorize?: false — a complete referrer list for a delete decision: an id
  # the actor's edge read surfaced, tenant-scoped, and `@usage_select` only.
  defp load_any(org_id, :page, id),
    do: any(CMS.get_page(id, authorize?: false, tenant: org_id, query: [select: @usage_select]))

  # authorize?: false — a complete referrer list for a delete decision: an id
  # the actor's edge read surfaced, tenant-scoped, and `@usage_select` only.
  defp load_any(org_id, :post, id),
    do: any(CMS.get_post(id, authorize?: false, tenant: org_id, query: [select: @usage_select]))

  # An entry additionally carries its dynamic type's definition id, which
  # `editor_kind/1` resolves the editor segment from.
  defp load_any(org_id, :entry, id) do
    # authorize?: false — a complete referrer list for a delete decision: an id
    # the actor's edge read surfaced, tenant-scoped, and a narrow select.
    any(
      CMS.get_entry(id,
        authorize?: false,
        tenant: org_id,
        query: [select: @usage_select ++ [:type_definition_id, :org_id]]
      )
    )
  end

  defp load_any(org_id, type, id) do
    case CMS.ContentTypes.get(type) do
      %{source: :compiled, resource: resource} ->
        # authorize?: false — a complete referrer list for a delete decision,
        # as in the heads above: tenant-scoped, `@usage_select` only.
        resource
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.select(@usage_select)
        |> Ash.read_one(authorize?: false, tenant: org_id)
        |> any()

      _ ->
        :error
    end
  end

  defp any({:ok, %{} = doc}), do: {:ok, doc}
  defp any(_other), do: :error

  @doc "Stable wave key for a node."
  @spec key(atom(), term()) :: String.t()
  def key(type, id), do: "#{type}:#{id}"

  @doc "Map a stored type string to its atom (whitelisted; avoids dynamic atoms)."
  @spec type_atom(atom() | String.t()) :: atom() | nil
  def type_atom(type) when is_atom(type), do: type

  def type_atom(type) when is_binary(type) do
    case Map.get(@types, type) do
      nil ->
        # Any other content type registered on a content domain.
        # `ContentTypes.get/1` resolves strings via safe_existing_atom, so no
        # dynamic atoms are created.
        #
        # A **dynamic** type (D17) resolves to `:entry`, the storage tier its
        # records actually live in — which is also the type `Engine.fire/2`
        # stamps on the edge and the type `invalidate/4` looks edges up by. It
        # used to return `nil` here, so a reference *to* a dynamic entry (which
        # #479's fragment picker offers) recorded no edge at all and its
        # referrers never re-fired.
        case CMS.ContentTypes.get(type) do
          %{source: :compiled, type: atom} -> atom
          %{source: :dynamic} -> :entry
          _ -> nil
        end

      atom ->
        atom
    end
  end

  @doc """
  The published document to fire, or why there isn't one.

  The four outcomes are deliberately distinct, because callers must act on them
  differently (#664):

    * `{:ok, doc}` — fire it.
    * `:absent` — the row is gone, or exists and is not published. **Settled
      fact**: its artifacts are garbage and a caller may delete them.
    * `:unknown_type` — no compiled resource answers to this type, so the
      document cannot be addressed at all. Nothing to retry and nothing safe to
      delete.
    * `{:error, reason}` — the read itself failed. Says nothing about whether
      the document exists.

  Until #664 all three failures collapsed to a bare `:error`, and both callers
  read that as "nothing to fire, we're done". Two bugs lived in the gap: a
  transient read failure made a just-published document silently never fire
  (with `max_attempts: 3` never engaging, because the job had *succeeded*), and
  an orphan artifact could not be cleaned up because no caller could tell
  "definitely not published" from "we could not find out".
  """
  @spec load_published(Ash.UUID.t(), atom(), term()) ::
          {:ok, struct()} | :absent | :unknown_type | {:error, term()}
  # Every head bypasses the content read policy: callers are `FireWorker` /
  # `RefireWorker` only (Oban, no actor — the id and `org_id` come from job args
  # the publish path wrote). The read is tenant-scoped, and `published/1`
  # discards anything not `:published`, so a draft never leaves here.
  #
  # authorize?: false — firing worker, no actor; tenant-scoped, published only.
  def load_published(org_id, :page, id),
    do: published(CMS.get_page(id, [authorize?: false, tenant: org_id] ++ fire_opts()))

  # authorize?: false — firing worker, no actor; tenant-scoped, published only.
  def load_published(org_id, :post, id),
    do: published(CMS.get_post(id, [authorize?: false, tenant: org_id] ++ fire_opts()))

  # authorize?: false — firing worker, no actor; tenant-scoped, published only.
  def load_published(org_id, :entry, id),
    do: published(CMS.get_entry(id, [authorize?: false, tenant: org_id] ++ fire_opts()))

  # Any other compiled content type: resolve its resource from the registry.
  def load_published(org_id, type, id) do
    case CMS.ContentTypes.get(type) do
      %{source: :compiled, resource: resource} ->
        # authorize?: false — firing worker, no actor; tenant-scoped, published only.
        published(Ash.get(resource, id, [authorize?: false, tenant: org_id] ++ fire_opts()))

      _ ->
        :unknown_type
    end
  end

  # `KilnCMS.Firing.SchemaOrg.main_node/2` fires the type's #805 default
  # description where the record has no description of its own (#1102), and the
  # calculation's `load/3` is what makes `[category]` resolve to the same name
  # the delivered page shows. Without it the fired `:json_ld` and the page's
  # inline JSON-LD would disagree again — one token narrower, and just as
  # permanent, since re-firing would re-read the same unloaded relationship.
  defp fire_opts, do: [load: KilnCMS.Seo.Patterns.loads()]

  defp published({:ok, %{state: :published} = doc}), do: {:ok, doc}

  # It exists and is not published — settled, and the case unpublish intended to
  # purge artifacts for.
  defp published({:ok, %{}}), do: :absent

  defp published({:error, error}), do: if(not_found?(error), do: :absent, else: {:error, error})

  # Anything else is a shape we did not anticipate, which is not the same as
  # "no document" — treat it as a failed read rather than a licence to delete.
  defp published(other), do: {:error, other}

  # Ash wraps the not-found in an `Invalid`/`Query` envelope whose `errors` list
  # carries the real class, so the check has to recurse rather than match the
  # top-level struct.
  defp not_found?(%Ash.Error.Query.NotFound{}), do: true
  defp not_found?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &not_found?/1)
  defp not_found?(_other), do: false

  # A `columns` container has no refs of its own, but its nested children may —
  # recurse so a reference inside a column is tracked like a top-level one.
  defp block_refs(%Columns{} = block),
    do: block |> Columns.child_blocks_flat() |> Enum.flat_map(&block_refs/1)

  defp block_refs(%mod{} = block), do: dsl_refs(mod, block) ++ custom_refs(block)

  defp dsl_refs(mod, block) do
    mod
    |> Kiln.Block.Info.fields()
    |> Enum.filter(&reference_field?/1)
    |> Enum.flat_map(fn field -> block |> Map.get(field.name) |> normalize_refs() end)
  end

  defp reference_field?(%{type: :reference}), do: true
  defp reference_field?(%{type: {:array, :reference}}), do: true
  defp reference_field?(_), do: false

  defp custom_refs(%Custom{data: data}) when is_map(data) do
    normalize_refs(List.wrap(Map.get(data, "ref")) ++ (Map.get(data, "refs") || []))
  end

  defp custom_refs(_), do: []

  defp normalize_refs(nil), do: []
  defp normalize_refs(list) when is_list(list), do: Enum.flat_map(list, &normalize_refs/1)

  defp normalize_refs(%{"type" => type, "id" => id}) do
    case type_atom(type) do
      nil -> []
      atom -> [{atom, id}]
    end
  end

  defp normalize_refs(_), do: []
end
