defmodule KilnCMS.Firing.RefireWorker do
  @moduledoc """
  Re-fires one referrer document and propagates the wave (Kiln v2 — decision D13).

  Only published documents re-fire; everything else is a no-op.

  ## How a wave stays bounded

  The `visited` list a job carries is per *path*, not per wave, so on its own
  it only stops a cycle from looping. In a dense graph the number of distinct
  paths to a document grows exponentially, and a production catalogue of
  herbs that reference each other grew a wave to hundreds of thousands of jobs
  for about 1,500 documents. Four things bound it now:

    * **A wave stops where nothing changed.** The document's stored artifacts
      are read before the fire and compared with what it produces; only a
      changed document passes the wave on to its own referrers. A referrer
      usually embeds a target's title or slug, which a re-fire never changes,
      so most waves end one hop out.
    * **Pending jobs deduplicate with no time window** (`period: :infinity`,
      for `FireWorker` too). Oban measures a unique period from the pending
      job's `inserted_at`, so a 60-second window stopped deduplicating as soon
      as the queue fell a minute behind, and the backlog fed itself.
    * **A hop cap.** What a referrer takes from a target's *artifact* rather
      than its record reaches it only through fragments, which nest at most
      `KilnCMS.CMS.Fragments.max_depth/0` deep; one more hop covers a
      reference label at the bottom of that chain. A job further out than
      that cannot be affected by the change that started the wave.
    * **Below editors' saves.** `priority: 5` on the shared `:firing` queue, so
      a person's save (`FireWorker`, priority 0) is not queued behind a wave.

  ### A change made while a refire runs (#3675)

  A refire reads the live row and its targets' artifacts when it runs. A
  target that changes again meanwhile enqueues this document once more, and
  that job must not be absorbed by the running one, which read the target
  before the change: the referrer would keep the older expansion until the
  next change. So `:executing` is not among the unique states, and the new
  job waits for the running one (`KilnCMS.Jobs.OneAtATime`) by document,
  `[:org_id, :type, :id]`, so a pass-through job and one that must fire take
  turns as well. While it waits it sits in `:scheduled`, which still absorbs
  every further enqueue: one refire runs and at most one waits per document,
  `"through"` and `"withdrawal"`.

  That does not loosen the bound above. The extra job exists only because a
  target fired while this document ran, so it adds at most one fire per
  target fire, and a second fire of a document nothing changed for comes out
  the same and stops there (or passes through). The hop cap still holds,
  since the job carries the path it came by.

  ### Passing through an unchanged document

  A document's artifact is expanded with its own audience
  (`Engine.host_audiences/1`), so a public document leaves out a `:member`
  fragment it embeds. A `:member` page embedding *that* document expands the
  fragment, and can change when the public one did not. So an unchanged
  document still enqueues its referrers, marked `"through"` with its gated
  audiences, and such a job fires only a document whose audiences are not
  among them. Everyone else's view of the unchanged subtree is the same, or
  a truncation of it, and the job ends without firing or enqueueing anything.

  The wave also busts the referrer's **delivery** cache, not just its artifact.
  Since #479 an HTML payload can embed another document's body (a reusable
  fragment), and that payload is memoized under the *referrer's* own
  `{type, slug}` — a key nothing else touches when the target changes. Without
  this, unpublishing a fragment leaves its body on every page carrying it for
  the cache TTL, which is precisely the fail-closed leak fragments must not
  have. Same reasoning `Changes.BustMediaCache` already applies to media.

  ## Which nodes drop the page

  `KilnCMS.Cache` is per node. The write that withdraws a fragment busts the
  fragment's own key on every node (`Changes.BustContentCache`), but the body
  is cached under each *referrer's* key, and only this job names those. So
  which nodes this job reaches depends on what started the wave, carried in
  the job as `"withdrawal"`:

    * **A withdrawal** (`true`): an unpublish, a trash, a scheduled expiry
      (`Changes.DeleteArtifacts`), or a change of audience or passphrase that
      leaves the document gated or locked (`Changes.FireArtifacts`). Readers
      who could see the body may no longer, so the bust goes to every node
      (`KilnCMS.Cache.bust_everywhere/3`). On this node alone, every other
      node would serve the page with the withdrawn body until the TTL.
    * **Anything else** (`false`): an edit, a publish, a sweep, a media
      change. The bust stays on this node (`KilnCMS.Cache.bust/3` says why:
      a wave can be thousands of documents, and one message each would queue
      ahead of the security busts in `KilnCMS.Cache.ClusterBust`). The other
      nodes serve the older page until the TTL, which was never withdrawn.

  The reason travels with the wave: a re-fire passes its own `"withdrawal"`
  on to the jobs it enqueues, changed or passing through, and Oban keeps a
  job's args across retries and snoozes.

  A withdrawal's job that is passing through and has nothing to fire (see
  "Passing through an unchanged document") still busts the document on every
  node and passes the wave on. The document may be unchanged only because
  another fire of it got in first, from an ordinary wave, a sweep or an edit;
  that fire busted on its own node and passed an ordinary wave on, so this
  job is the one that reaches the other nodes, here and further up. An
  ordinary job in the same place ends without doing anything, as before.

  It is in the unique key, and `References.invalidate/5` always writes it, so
  a pending job of an ordinary wave never absorbs a withdrawal's for the same
  document: both run, in turn. That is at most one more re-fire per document
  and wave, and the second comes out unchanged.

  ### While two releases run

  A job with no `"withdrawal"` at all was queued by a release from before the
  key existed. Whether a withdrawal started its wave cannot be known, so its
  own bust goes to every node, and it passes the wave on as an ordinary one:
  a sweep in flight at the deploy would otherwise send a message per document
  out to the hop cap, and the release that queued it busted on one node at
  every hop anyway.

  Everything above holds once every node runs this release, not during the
  deploy. Until then a node on the older release enqueues re-fires without
  the key, which a pending ordinary job for the same document absorbs; and an
  older node that picks up a withdrawal's job ignores the key, busts on its
  own node and passes the wave on without it. A document withdrawn during
  that window can stay on some nodes until the TTL, as it did before.
  """
  use Oban.Worker,
    queue: :firing,
    priority: 5,
    max_attempts: 3,
    unique: [
      period: :infinity,
      # `:org_id` in the dedup key so a fan-in in one org can't collapse another
      # org's refire of the same `{type, id}` (epic #336). The per-path
      # `visited` list is left out, so a fan-in doesn't enqueue the same node
      # once per route. `"through"` is in, so a pass-through job — which may
      # skip the fire — never absorbs a job that must fire. `"withdrawal"` is
      # in for the same reason: a job that busts this node only never absorbs
      # one that must bust every node.
      keys: [:org_id, :type, :id, :through, :withdrawal],
      # No `:executing`: a running refire read its targets before the change
      # that queued this one (#3675). `OneAtATime` makes the new job wait.
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.Cache
  alias KilnCMS.CMS.Fragments
  alias KilnCMS.Firing
  alias KilnCMS.Firing.{Engine, References, Surfaces}
  alias KilnCMS.Jobs.OneAtATime

  # What two refires must not run beside each other for: the document they
  # write. Narrower than the unique key, which keeps `"through"` apart.
  @turn_keys [:org_id, :type, :id]

  @doc """
  How many hops from the document that started a wave a re-fire still runs.
  `visited` holds one key per hop taken, the origin's included.
  """
  @spec max_hops() :: pos_integer()
  def max_hops, do: Fragments.max_depth() + 1

  @impl Oban.Worker
  def perform(
        %Oban.Job{
          args: %{"org_id" => org_id, "type" => type_str, "id" => id, "visited" => visited} = args
        } = job
      ) do
    type = References.type_atom(type_str)
    node_key = type && References.key(type, id)

    cond do
      is_nil(type) ->
        :ok

      node_key in visited ->
        :ok

      length(visited) > max_hops() ->
        :ok

      true ->
        with :ok <- OneAtATime.wait_turn(__MODULE__, job, keys: @turn_keys),
             do: refire(org_id, type, id, visited ++ [node_key], wave(args))
    end
  end

  # Back-compat (epic #336): a re-fire job enqueued by the pre-multi-tenancy
  # release has no `"org_id"`. Default it to the sole org and re-dispatch instead
  # of crashing across the deploy boundary. Re-fire waves fan out widely, so many
  # such jobs can be in flight at cutover.
  def perform(%Oban.Job{args: %{"type" => _, "id" => _, "visited" => _} = args} = job) do
    perform(%{job | args: Map.put(args, "org_id", KilnCMS.Accounts.default_org_id())})
  end

  # What a job carries on behalf of its wave: the audiences of an unchanged
  # document it is passing through (`nil` when it must fire), whether a
  # withdrawal started it, and so whether its bust goes to every node. A job
  # without the key predates it: its own bust goes everywhere, and it passes
  # the wave on as an ordinary one (see the moduledoc).
  defp wave(args) do
    withdrawal = Map.get(args, "withdrawal")

    %{
      through: args["through"],
      withdrawal?: withdrawal == true,
      everywhere?: withdrawal != false
    }
  end

  defp refire(org_id, type, id, visited, wave) do
    case References.load_published(org_id, type, id) do
      {:ok, document} ->
        cond do
          sees_more_than?(document, wave.through) ->
            fire(org_id, type, id, document, visited, wave)

          wave.withdrawal? ->
            pass_withdrawal_through(org_id, type, id, document, visited, wave)

          true ->
            :ok
        end

      # Settled-gone, or a type no compiled resource answers to. A wave reaches
      # documents that merely *reference* the one that changed, so hitting an
      # unpublished neighbour is routine, not an error — this is the common case
      # and stays a clean no-op.
      settled when settled in [:absent, :unknown_type] ->
        :ok

      # The read failed. Unlike the case above this says nothing about whether
      # the document is there, and swallowing it would silently drop a referrer
      # from the wave — its artifact keeps the pre-change body with nothing
      # queued to fix it (#664).
      {:error, reason} ->
        {:error, reason}
    end
  end

  # A job that is not passing through an unchanged document always fires. One
  # that is fires only a document holding an audience the unchanged one left
  # out of its own expansion (see the moduledoc).
  defp sees_more_than?(_document, nil), do: true

  defp sees_more_than?(document, through) when is_list(through) do
    document
    |> Engine.host_audiences()
    |> Enum.any?(&(to_string(&1) not in through))
  end

  defp fire(org_id, type, id, document, visited, wave) do
    before = stored_bodies(org_id, type, id)
    {:ok, artifacts} = Engine.fire(document)
    bust_delivery_cache(org_id, document, wave.everywhere?)

    if changed?(before, artifacts) do
      enqueue_indexing(org_id, type, id, document)
      References.invalidate(org_id, type, id, visited, withdrawal: wave.withdrawal?)
    else
      # Same artifacts, so the same expansion: nothing to re-index, and only a
      # referrer that sees more of the subtree than this document can change.
      References.invalidate(org_id, type, id, visited,
        through: Engine.host_audiences(document),
        withdrawal: wave.withdrawal?
      )
    end
  end

  # A withdrawal's job that has nothing to fire here. "Nothing changed below"
  # can mean that another fire got in first: a job of an ordinary wave, a
  # sweep or an edit re-fired the document in between, busted on its own node
  # and passed an ordinary wave on. This job is then the only one that will
  # tell the other nodes, for this document and for the ones above it. So it
  # still busts everywhere and passes the wave on, with the `"through"` it
  # came with, and fires nothing: the page is rendered from the live rows, and
  # the artifacts are whatever the other fire left.
  defp pass_withdrawal_through(org_id, type, id, document, visited, wave) do
    bust_delivery_cache(org_id, document, true)
    References.invalidate(org_id, type, id, visited, through: wave.through, withdrawal: true)
  end

  # `%{surface => {format_version, body}}` as stored, or `nil` when the read
  # fails, which counts as changed: a failed comparison must not end a wave.
  defp stored_bodies(org_id, type, id) do
    case Firing.artifacts_for(type, id, actor: KilnCMS.SystemActor.new(:firing), tenant: org_id) do
      {:ok, rows} -> Map.new(rows, &{&1.surface, {&1.format_version, &1.body}})
      {:error, _reason} -> nil
    end
  end

  # Compared as JSON, because that is what is stored: the fresh bodies may
  # carry atom keys and the stored ones come back with string keys. A missing
  # surface or an older format version is a change.
  defp changed?(nil, _artifacts), do: true

  defp changed?(before, artifacts) do
    version = Engine.format_version()

    Enum.any?(Surfaces.all(), fn surface ->
      case Map.get(before, surface) do
        {^version, body} -> as_json(body) != as_json(Map.get(artifacts, surface))
        _missing_or_stale -> true
      end
    end)
  end

  defp as_json(body), do: body |> Jason.encode!() |> Jason.decode!()

  # The public type name is what the delivery cache keys on (`ContentController`
  # passes `to_string(ct.type)`), which for a dynamic entry is its definition's
  # name rather than `"entry"`.
  #
  # Every node for a withdrawal's wave, this node for any other (see the
  # moduledoc). Unconditional either way: an unchanged artifact does not show
  # that the cached payload, rendered for a wider audience, is unchanged too.
  defp bust_delivery_cache(org_id, document, true = _everywhere?) do
    Cache.bust_everywhere(org_id, Engine.public_type(document), document.slug)
  end

  defp bust_delivery_cache(org_id, document, false = _everywhere?) do
    Cache.bust(org_id, Engine.public_type(document), document.slug)
  end

  defp enqueue_indexing(org_id, type, id, document) do
    if KilnCMS.Search.semantic?() do
      %{"org_id" => org_id, "type" => to_string(type), "id" => id}
      |> KilnCMS.Search.BlockEmbeddingWorker.new()
      |> Oban.insert()
    end

    if KilnCMS.Search.Meilisearch.enabled_for?(org_id) do
      %{"org_id" => org_id, "op" => meili_op(document), "type" => to_string(type), "id" => id}
      |> KilnCMS.Search.MeilisearchWorker.new()
      |> Oban.insert()
    end

    :ok
  end

  defp meili_op(document) do
    if KilnCMS.CMS.Audiences.public_to_anonymous?(document), do: "upsert", else: "delete"
  end
end
