defmodule KilnCMS.CMS.Fragments do
  @moduledoc """
  Inlines reusable content fragments into a block tree (#479).

  A `KilnCMS.Blocks.Fragment` block holds a reference; `expand/3` replaces it
  with the referenced document's own blocks, so every consumer downstream — the
  four fired surfaces and live HTML delivery — sees one flat tree and needs no
  knowledge of fragments.

  ## What expansion does not reach (yet)

  Write-time derivations run over the raw tree: the `search_text` column, the
  block embeddings, `word_count` and `reading_time_minutes` are all computed in
  `Changes.SetSearchText` on save, before any org-scoped read is available. So a
  page whose body is one fragment reports zero words and is unfindable by its
  fragment's text. The editor's own preview, SEO grade and a11y report have the
  same gap. Tracked in #910 — expanding there means making a write depend on a
  read, which is a decision worth taking deliberately rather than in passing.

  ## Where it runs, and where it must not

  `KilnCMS.Firing.Engine.fire/2` (so artifacts carry the resolved body), the
  content editor's Preview tab, and `KilnCMSWeb.BlockViews`, through which live
  HTML delivery and every other preview render a document's block tree.

  It must run **after** `Firing.References.rebuild/4`, which reads the raw tree.
  Expansion removes the fragment block, and with it the `:reference` field the
  edge is extracted from — rebuild on an expanded tree would drop the edge that
  makes publishing a fragment re-fire its referrers, quietly turning the feature
  into a one-shot copy.

  ## Failing closed

  A reference expands only when the target is **published**, in the same org,
  and inside the caller's audience. Anything else — missing, draft, archived,
  trashed, gated, a type that no longer exists — expands to nothing. A fragment
  is a pointer; a pointer to something the caller may not see has no safe
  rendering, and a placeholder would leak its existence.

  ## Cycles and depth

  Fragments may nest — a fragment whose body embeds another — so expansion
  recurses, which means a cycle would not terminate. Two bounds, both needed:

    * an **ancestry list**: a fragment already being expanded on this branch is
      skipped, so `A → B → A` inlines `A`'s body once and stops rather than
      looping. Ancestry rather than a global seen-set, because the same fragment
      legitimately appearing twice on a page must render twice. A list rather
      than a `MapSet` because it is bounded by `max_depth/0` — three entries, so
      membership is trivial, and it avoids the OTP-29 opaque-type warning two
      MapSet construction paths produce (#599);
    * a **depth cap** (`max_depth/0`), so a long non-cyclic chain can't fan a
      page out without limit.

  Both are enforced here rather than at write time: a cycle needs two documents
  to point at each other, and either write is individually fine.

  Depth alone bounds *depth*, not *breadth*: a host with B fragments, each of
  whose targets has B more, costs `B + B² + B³` reads. So two more bounds sit
  alongside them — targets are **memoized per expansion** (the same fragment
  twice is one query) and the whole expansion has a **fetch budget**
  (`max_fetches/0`), past which further fragments expand to nothing rather than
  recursing. An anonymous page render is not a place to discover how many
  documents an editor chained together.

  ## Fetches are not the cost that matters (#917)

  Those two bounds together are not enough, because they bound the wrong
  quantity. The memo returns a cached target **without spending budget**, and
  inlining re-runs the expansion over that target's whole tree at *every*
  occurrence — so the emitted tree still grows as `B^(depth+1)` while
  `max_fetches/0` counts only *distinct* targets.

  Four published pages, three of them holding 200 fragment blocks each pointing
  at the next, cost **3** of 64 fetches and emit **eight million** block
  structs — which then flow through delivery's view building,
  `flatten_block_tree/1` and `enrich_block/3`, and get cached. `blocks` carries
  no length constraint and is writable over the headless API, so that is an
  anonymous `GET` away.

  So the real bound is `max_nodes/0`, charged against **blocks emitted by
  inlining** — the quantity that actually grows. It is checked before each
  inline and charged as each one returns, so exhaustion is detected part-way
  through a wide tree rather than after it has been built. Past it, further
  fragments expand to nothing, the same way an exhausted fetch budget behaves.

  Only inlined blocks are charged. A legitimately long page is not the problem
  this bounds, and charging its own blocks would truncate it.
  """

  require Ash.Query

  alias KilnCMS.Blocks.Columns
  alias KilnCMS.Blocks.Fragment
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Slugs
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.Firing.PointInTime

  # How deep fragments may nest. Three is already an unusual amount of
  # indirection for shared content; past that a page is assembled from pieces
  # nobody can reason about.
  @max_depth 3

  # Hard ceiling on target reads per expansion, whatever the shape. Well past
  # any real page (a busy one has a handful of fragments), and low enough that a
  # pathological tree costs a bounded number of queries rather than B³.
  @max_fetches 64

  # Hard ceiling on blocks *produced by inlining*, whatever the shape (#917).
  # A real page assembled from shared pieces contributes tens; this is three
  # orders of magnitude past that, and still small enough that the worst case is
  # a large list rather than an out-of-memory node.
  @max_nodes 5_000

  @doc "Deepest fragment nesting expansion follows."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "Most target reads one expansion will perform."
  @spec max_fetches() :: pos_integer()
  def max_fetches, do: @max_fetches

  @doc "Most blocks one expansion will produce by inlining."
  @spec max_nodes() :: pos_integer()
  def max_nodes, do: @max_nodes

  @doc """
  Replace every `Fragment` block in `typed_blocks` with its target's blocks.

  Returns the tree unchanged when it holds no fragments — the overwhelmingly
  common case, and worth the check because this runs on every fire and every
  page render.

  ## Options

    * `:overlay` — a map of `{type, id}` to the record that target **will** be,
      or `nil` for one that is coming down, consulted before any read. A target
      it names resolves to that record (still subject to the audience and
      passphrase rules) instead of to its published row; anything else reads as
      usual. `KilnCMS.CMS.ReleasePreview.fragment_overlay/1` builds one, so a
      release preview inlines the release's own version of a fragment target
      (#3289).
    * `:as_of` — a `DateTime` making every target resolve to the body it
      carried at that instant, via `KilnCMS.Firing.PointInTime.snapshot_state/4`,
      instead of to its current published body (#917). Only point-in-time reads
      pass it. A target that was not published then expands to nothing, exactly
      as an unpublished one does today.
    * `:audiences` — the **gated** tiers the reader holds, on top of `:public`.
      A widening, exactly as `Content`'s `public_by_slug` treats the same
      option: an anonymous reader passes `[]`, and `[]` has to mean "public
      content only", not "nothing at all". Because the target read runs
      `authorize?: false`, its filter is the whole security boundary — so it
      gates the audience axis as well as publish state.
  """
  @spec expand([struct()], Ash.UUID.t(), keyword()) :: [struct()]
  def expand(typed_blocks, org_id, opts \\ []) do
    blocks = List.wrap(typed_blocks)

    if any_fragment?(blocks) do
      with_memo(opts, &do_expand(blocks, org_id, &1, &2, 0))
    else
      blocks
    end
  end

  @doc """
  Like `expand/3`, but pairs every emitted block with the index of the
  **top-level** block it came from.

  An inlined fragment turns one host block into zero or more, so a position in
  the expanded list no longer names a block the editor can scroll to. The
  content editor's advisory findings ("block 3 has an empty heading") are
  attributed through this instead: content inlined from a fragment reports
  against the fragment's own card, and every block after it keeps its host
  index. Dropping the indexes yields exactly `expand/3`'s list — one expansion
  with one shared cache and node budget, not one per block.
  """
  @spec expand_indexed([struct()], Ash.UUID.t(), keyword()) :: [{struct(), non_neg_integer()}]
  def expand_indexed(typed_blocks, org_id, opts \\ []) do
    blocks = typed_blocks |> List.wrap() |> Enum.with_index()

    if blocks |> Enum.map(&elem(&1, 0)) |> any_fragment?() do
      with_memo(
        opts,
        &Enum.flat_map(blocks, fn indexed -> emit_indexed(indexed, org_id, &1, &2) end)
      )
    else
      blocks
    end
  end

  defp emit_indexed({block, index}, org_id, opts, ancestry) do
    block |> emit(org_id, opts, ancestry, 0) |> Enum.map(&{&1, index})
  end

  # One per-call memo (target cache, fetch count, node budget) around `fun`.
  #
  # `:ancestry` seeds the cycle guard with the document being expanded, so a
  # page embedding *itself* doesn't inline its own body a second time before
  # the guard catches it one level down.
  defp with_memo(opts, fun) do
    ancestry = opts |> Keyword.get(:ancestry, []) |> List.wrap()

    key = {__MODULE__, make_ref()}
    Process.put(key, %{targets: %{}, fetches: 0, emitted: 0})

    try do
      fun.(Keyword.put(opts, :memo, key), ancestry)
    after
      Process.delete(key)
    end
  end

  @doc """
  Whether a typed block list holds a fragment anywhere, nested `columns`
  included. The check `expand/3` makes before doing anything, public so a
  caller can skip the setup an expansion needs (a host's type and audiences)
  on the common tree that has none.
  """
  @spec any_fragment?([struct()]) :: boolean()
  def any_fragment?(blocks) do
    Enum.any?(blocks, fn
      %Fragment{} -> true
      %Columns{} = block -> block |> Columns.child_blocks_flat() |> any_fragment?()
      _other -> false
    end)
  end

  defp do_expand(blocks, org_id, opts, ancestry, depth) do
    Enum.flat_map(blocks, fn block ->
      # Checked per sibling, so a wide list inside an already-exhausted
      # expansion stops here rather than being built and then thrown away.
      if inlined?(depth) and exhausted?(opts),
        do: [],
        else: emit(block, org_id, opts, ancestry, depth)
    end)
  end

  # `depth > 0` means "inside an inlined target", which is exactly the content
  # the node budget bounds. A host's own blocks are never charged — a long page
  # is not what this bounds, and charging it would make the budget a page-length
  # limit.
  defp inlined?(depth), do: depth > 0

  defp emit(%Fragment{} = block, org_id, opts, ancestry, depth),
    do: inline(block, org_id, opts, ancestry, depth)

  # A fragment inside a column is inlined in place, so a shared CTA can live in a
  # layout cell. The children stay children — flattening them to the top level
  # would move the content out of its column.
  #
  # Charged as ONE block; its children are charged by the `do_expand/5` inside
  # `expand_columns/5`, at the same depth. Charging the *returned list's* length
  # instead is what let a `Columns`-wrapped target bypass the budget: a `Columns`
  # maps to exactly one element however many children it holds, so a target
  # whose whole payload sat inside one column cost 1 node while emitting the lot.
  defp emit(%Columns{} = block, org_id, opts, ancestry, depth) do
    expanded = expand_columns(block, org_id, opts, ancestry, depth)
    charge(opts, depth, 1)
    [expanded]
  end

  defp emit(block, _org_id, opts, _ancestry, depth) do
    charge(opts, depth, 1)
    [block]
  end

  defp inline(%Fragment{ref: ref}, org_id, opts, ancestry, depth) do
    # The node budget is checked FIRST, before the depth and reference guards:
    # once the expansion has emitted its ceiling there is nothing any further
    # fragment can legitimately add, and the check has to happen on the way in
    # so a wide sibling list stops part-way rather than after it has all been
    # built (#917).
    with false <- exhausted?(opts),
         false <- depth >= @max_depth,
         {type, id} when not is_nil(id) <- reference(ref),
         false <- {type, id} in ancestry,
         %{} = target <- fetch(type, id, org_id, opts) do
      target
      |> Map.get(:blocks)
      |> TypedBlocks.to_typed()
      |> do_expand(org_id, opts, [{type, id} | ancestry], depth + 1)
    else
      _ -> []
    end
  end

  defp exhausted?(opts) do
    opts |> Keyword.fetch!(:memo) |> Process.get() |> Map.fetch!(:emitted) >= @max_nodes
  end

  # Charged where a block is actually produced, once each. Charging the whole
  # returned list as an inline unwound billed nested content once per level of
  # the chain, so `max_nodes/0` cut in at roughly a (depth+1)-th of the number
  # it names — the knob did not mean what its `@doc` said.
  defp charge(opts, depth, count) do
    if inlined?(depth) do
      key = Keyword.fetch!(opts, :memo)
      state = Process.get(key)
      Process.put(key, %{state | emitted: state.emitted + count})
    end

    :ok
  end

  defp expand_columns(%Columns{} = block, org_id, opts, ancestry, depth) do
    columns =
      for column <- block.columns || [] do
        children =
          column
          |> child_blocks()
          |> TypedBlocks.to_typed()
          |> do_expand(org_id, opts, ancestry, depth)
          # Back to the raw string-keyed shape a column stores: `Columns` reads
          # its children straight out of jsonb, so writing structs here would
          # leave the block holding something its own renderer can't parse.
          |> Enum.map(&TypedBlocks.input_map/1)

        Map.put(column, "blocks", children)
      end

    %{block | columns: columns}
  end

  # jsonb columns arrive string-keyed; a column built in code (a test, a seed)
  # may use atoms.
  defp child_blocks(%{"blocks" => blocks}) when is_list(blocks), do: blocks
  defp child_blocks(%{blocks: blocks}) when is_list(blocks), do: blocks
  defp child_blocks(_column), do: []

  # The stored reference shape, `%{"type" => …, "id" => …}`. Atom keys are
  # accepted because a block built in code (a test, a seed) writes them.
  #
  # Guarded, and total. `:reference` is currently a bare `:map` with no
  # constraints, and the editor's param normalization only rewrites a *binary*
  # `ref` — so a crafted nested-map payload stores verbatim, and an unguarded
  # `to_string/1` on it would raise on every anonymous render of the page from
  # then on. Anything that isn't a `{binary type, binary id}` pair is a miss.
  defp reference(%{"type" => type, "id" => id})
       when (is_binary(type) or is_atom(type)) and is_binary(id),
       do: {to_string(type), id}

  defp reference(%{type: type, id: id})
       when (is_binary(type) or is_atom(type)) and is_binary(id),
       do: {to_string(type), id}

  defp reference(_other), do: nil

  # Published, same org, inside the caller's audience — the filter is the whole
  # boundary here, since the read is unauthorized. A dynamic type is additionally
  # scoped by `type_definition_id`: entries share one table, so a bare id read
  # could otherwise cross types.
  # Memoized and budgeted. The same fragment twice on a page is one query, and
  # once `max_fetches/0` distinct targets have been read the expansion stops
  # fetching — a page assembled from more references than that is a runaway, not
  # a document, and an anonymous render must not pay for it.
  defp fetch(type, id, org_id, opts) do
    key = Keyword.fetch!(opts, :memo)
    state = Process.get(key)

    case Map.fetch(state.targets, {type, id}) do
      {:ok, cached} ->
        cached

      :error when state.fetches >= @max_fetches ->
        nil

      :error ->
        target = read_target(type, id, org_id, opts)

        # `%{state | …}`, not a fresh map: the state also carries the node
        # budget, and rebuilding it here silently dropped that key.
        Process.put(key, %{
          state
          | targets: Map.put(state.targets, {type, id}, target),
            fetches: state.fetches + 1
        })

        target
    end
  end

  defp read_target(type, id, org_id, opts) do
    case {overlaid(opts, type, id), Keyword.get(opts, :as_of)} do
      {{:ok, target}, _as_of} -> read_target_overlay(target, opts)
      {:error, %DateTime{} = as_of} -> read_target_as_of(type, id, org_id, as_of, opts)
      {:error, _live} -> read_target_live(type, id, org_id, opts)
    end
  end

  # A target the caller's `:overlay` names resolves to the overlay's version of
  # it, never to the live row: a release preview asks what the page will show
  # once the release is live, and the release replaces (or takes down) exactly
  # the documents it holds (#3289).
  defp overlaid(opts, type, id) do
    case Keyword.get(opts, :overlay) do
      %{} = overlay -> Map.fetch(overlay, {type, id})
      _none -> :error
    end
  end

  # `nil` is a target the overlay takes down (or one that no longer exists): it
  # expands to nothing, as an unpublished target does live. Otherwise the same
  # visibility rules the live read filters on — audience and passphrase lock —
  # applied to the overlay's record, so a preview never inlines what the
  # published page will not. Publish state needs no check: the overlay's
  # version is the one that goes live.
  defp read_target_overlay(nil, _opts), do: nil

  defp read_target_overlay(%{} = record, opts) do
    audience = Map.get(record, :audience) || :public

    if audience in allowed_audiences(opts) and is_nil(Map.get(record, :access_password_hash)),
      do: %{id: Map.get(record, :id), blocks: Map.get(record, :blocks) || []},
      else: nil
  end

  # The historical path. It re-applies the SAME visibility rules the live path
  # applies, against the values that were live at `as_of` — publish state (via
  # `last_transition/4` inside `snapshot_state/4`), audience, and the dynamic
  # type scope.
  #
  # The first cut of this skipped the audience check, on the reasoning that
  # point-in-time reads are admin-gated. They are not: `ArtifactController.show/2`
  # dispatches to the point-in-time path on a bare `?as_of=` query parameter, on
  # a route in the unauthenticated `:api` pipeline, and serves the result with
  # `cache-control: public, max-age=300`. So an anonymous caller could append
  # `?as_of=` to any public URL and read — and have a CDN cache — the body of a
  # `:member` fragment embedded in it. A historical read must be no more
  # permissive than a live one; the point of the feature is *when*, not *who*.
  defp read_target_as_of(type, id, org_id, as_of, opts) do
    with %{} = ct <- ContentTypes.get(type, org_id),
         resource <- Slugs.storage_resource(ct),
         {:ok, state} <- PointInTime.snapshot_state(org_id, resource, id, as_of),
         true <- visible_then?(state, ct, opts),
         true <- unlocked_now?(resource, ct, id, org_id) do
      %{id: id, blocks: Map.get(state, "blocks") || []}
    else
      _ -> nil
    end
  end

  # The passphrase hash is not in version rows, so the historical path asks the
  # live row, as `PointInTime`'s index does ("discoverable NOW: public,
  # unlocked"). A target that is locked today is not inlined at any date; a
  # purged one is not either.
  defp unlocked_now?(resource, ct, id, org_id) do
    resource
    |> Ash.Query.filter(id == ^id and is_nil(access_password_hash))
    |> scope_dynamic(ct)
    # authorize?: false — an existence probe on the same public delivery read
    # as `read_target_live/4`; nothing of the row leaves here.
    |> Ash.exists?(authorize?: false, tenant: org_id)
  end

  # `audience` is on the version row's `changes` as a string. A replayed state
  # with no `audience` fails closed: it means the fold could not establish what
  # the target's audience was, and "unknown" must not read as "public" on a path
  # whose output is publicly cacheable.
  defp visible_then?(state, ct, opts) do
    allowed = opts |> allowed_audiences() |> MapSet.new(&to_string/1)

    MapSet.member?(allowed, Map.get(state, "audience")) and dynamic_scope_ok?(state, ct)
  end

  # Entries share one table, so a bare id read could otherwise cross dynamic
  # types — the live path applies this as `scope_dynamic/2`, and the historical
  # one has to as well, or a reference to a "recipe" resolves to an "event".
  defp dynamic_scope_ok?(state, %{source: :dynamic, definition: definition}),
    do: Map.get(state, "type_definition_id") == definition.id

  defp dynamic_scope_ok?(_state, _compiled), do: true

  # `:public` is always in the set — `:audiences` widens, it doesn't replace. An
  # anonymous reader arrives with `[]` (`reader_audiences/1`), and reading that
  # as "no audiences match" would make every fragment on the public site render
  # as nothing. Shared by both paths so they cannot drift apart.
  defp allowed_audiences(opts),
    do: [:public | List.wrap(Keyword.get(opts, :audiences, []))] |> Enum.uniq()

  defp read_target_live(type, id, org_id, opts) do
    audiences = allowed_audiences(opts)

    with %{} = ct <- ContentTypes.get(type, org_id),
         resource <- Slugs.storage_resource(ct) do
      resource
      # Unlocked, too: a passphrase-locked page is public by audience, and
      # inlining it into an unlocked host handed its body to every reader of
      # the host. No reader's unlock reaches here, so a locked target is never
      # inlined — the same rule every other public read applies.
      |> Ash.Query.filter(
        id == ^id and state == :published and audience in ^audiences and
          is_nil(access_password_hash)
      )
      |> Ash.Query.select([:id, :blocks])
      |> scope_dynamic(ct)
      # authorize?: false — a public delivery read: the filter above
      # (`:published`, the reader's audiences, by id, scoped to the type) is the
      # boundary, and only `:blocks` leaves for inlining. The system actor holds
      # no content read (#1402).
      |> Ash.read_one!(authorize?: false, tenant: org_id)
    else
      _ -> nil
    end
  rescue
    # A malformed id (an importer's junk in a `:reference` field) is a miss,
    # not a 500 on a public page.
    _ -> nil
  end

  defp scope_dynamic(query, %{source: :dynamic, definition: definition}),
    do: Ash.Query.filter(query, type_definition_id == ^definition.id)

  defp scope_dynamic(query, _compiled), do: query
end
