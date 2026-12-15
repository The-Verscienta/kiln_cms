defmodule KilnCMS.Federation.AnnounceWorker do
  @moduledoc """
  Builds one activity and fans it out to a site's followers (#491).

  Runs after the publish transaction has committed, so it reads the **live**
  record rather than the event payload. The payload is a snapshot that may
  already be stale, and an Announce is irrevocable — it lands in strangers'
  timelines — so this decides from the row, not from a copy of it. (The payload
  does now carry `audience`, since #1014; that closed a real gap for webhook
  subscribers but does not make a stale snapshot safe to federate from.)

  ## Every gate is checked here, not at enqueue time

  Federation on for the deployment and for the site; the type syndicates; the
  record is published, `:public`, and in the default locale. A job that fails
  any of them returns `:ok` and does nothing — these are ordinary outcomes, not
  errors to retry.

  ## Retrying is safe

  The fan-out (`KilnCMS.Federation.deliver_to_followers/5`) writes its ledger
  rows and delivery jobs in one transaction (#2753) and returns
  `{:error, reason}` when it rolls back, which is this job's result — so a
  retry re-sends to nobody an earlier attempt already queued. The one gap is a
  crash after that commit and before Oban records the job done: the retry then
  queues each inbox a second copy of the same activity. That copy keeps its
  id on purpose, so a receiver that deduplicates on it drops the copy. An
  `Update`'s id carries the edit's `updated_at` (#3401), so a retry of one
  edit repeats it and the next edit does not; a `Create`'s and a `Delete`'s
  carry the publish's `published_at` (#3677), so a re-publish after an
  unpublish is a new `Create`, and its unpublish a new `Delete`.
  """
  use Oban.Worker,
    queue: :federation,
    max_attempts: 3,
    unique: [
      period: 60,
      keys: [:org_id, :document_id, :verb],
      # Only jobs that have not read the row yet (#2757). A duplicate of one of
      # these loses nothing: it reads the live record when it runs, so it sends
      # the newer content. An `:executing` job has already read the row, so an
      # edit that lands while it fans out must queue its own job, or followers
      # keep the older copy. `:retryable` stays in: a retry reads the row again.
      # `:completed` stays out for the same reason as `:executing`.
      states: [:scheduled, :available, :retryable, :suspended]
    ]

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Federation
  alias KilnCMS.Federation.Activity
  alias KilnCMS.Federation.Actor

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    %{"org_id" => org_id, "type" => type, "verb" => verb, "document_id" => document_id} = args

    with true <- Federation.enabled?(),
         {:ok, settings} <- site_settings(org_id),
         {:ok, descriptor} <- syndicated_type(type, org_id),
         {:ok, document} <- federatable_document(descriptor, document_id, org_id, verb) do
      fan_out(settings, descriptor, document, verb, org_id)
    else
      _skip -> :ok
    end
  end

  # ── gates ───────────────────────────────────────────────────────────────────

  # One query for the three callers (#967) — `Federation.active_settings/2`.
  defp site_settings(org_id) do
    case Federation.active_settings(org_id) do
      {:ok, settings} -> {:ok, settings}
      :off -> :skip
    end
  end

  # An operator who chose not to syndicate a type in the site's feed did not
  # choose to broadcast it to the fediverse either.
  defp syndicated_type(type, org_id) do
    case Enum.find(KilnCMS.Feeds.syndicated_types(org_id), &(to_string(&1.type) == type)) do
      nil -> :skip
      descriptor -> {:ok, descriptor}
    end
  end

  # A `Delete` is the one verb that must work for a record that is no longer
  # readable as published — that is the whole point of it.
  defp federatable_document(descriptor, document_id, org_id, "Delete") do
    case load(descriptor, document_id, org_id, seo_loads(descriptor)) do
      {:ok, record} -> {:ok, record}
      _other -> {:ok, %{id: document_id, title: nil, slug: nil, locale: nil, published_at: nil}}
    end
  end

  defp federatable_document(descriptor, document_id, org_id, _verb),
    do: federatable(descriptor, document_id, org_id, seo_loads(descriptor))

  defp federatable(descriptor, document_id, org_id, loads) do
    # Published, `:public`, and not passphrase-locked — the same three-part rule
    # the Meilisearch index and related-content suggestions apply, and now the
    # same expression of it (#1006). It used to be spelled here with
    # `Map.get(record, :audience, :public)`, which defaults a MISSING audience to
    # public: an Announce is a push to strangers' timelines with the title and a
    # link, so the one direction that must never fail open is this one. A lock
    # says the same thing more plainly, and federating past it is the loudest
    # possible way to ignore it (#496).
    with {:ok, record} <- load(descriptor, document_id, org_id, loads),
         true <- KilnCMS.CMS.Audiences.public_to_anonymous?(record),
         true <- record.locale == KilnCMS.I18n.default_locale() do
      {:ok, record}
    else
      _other -> :skip
    end
  end

  # `effective_seo_description` (#1102) is what `summary/1` reads: a type that
  # defaults a description through a #805 pattern renders it on the document's
  # own page, and an Announce carrying the stored column instead landed in
  # strangers' timelines with no summary at all — irrevocably, since an Announce
  # is not re-sent when the pattern is noticed.
  defp load(%{resource: resource}, document_id, org_id, loads) when not is_nil(resource) do
    # authorize?: false — a content read (#1402): a `Delete` must find a record
    # that is no longer published (and sends only its id), and every other
    # verb must pass `public_to_anonymous?/1` above; a system grant on content
    # would be a standing read of every draft.
    case Ash.get(resource, document_id,
           authorize?: false,
           tenant: org_id,
           load: loads
         ) do
      {:ok, record} -> {:ok, record}
      _other -> :skip
    end
  end

  defp load(_descriptor, _document_id, _org_id, _loads), do: :skip

  # Filtered against the resource rather than named flat: Ash *raises*
  # `NoSuchField` for an unknown load, which the `_other -> :skip` above cannot
  # catch — so a federating resource that did not come from the `Content` macro
  # would burn its Oban retries instead of skipping. An Announce is irrevocable;
  # its failure modes should stay boring.
  defp seo_loads(%{resource: resource}) when not is_nil(resource) do
    Enum.filter(KilnCMS.Seo.Patterns.loads(), &Ash.Resource.Info.calculation(resource, &1))
  end

  defp seo_loads(_descriptor), do: []

  # ── fan-out ─────────────────────────────────────────────────────────────────

  # The object-id bookkeeping (#3712) and the fan-out commit together, one
  # document at a time:
  #
  #   * a tombstone recorded for a `Delete` whose fan-out then rolled back would
  #     make the next publish mint a new id while the old post is still live on
  #     every follower's server — so the row write and the queueing share a
  #     transaction (`deliver_to_followers/5`'s own nests in it), and a retry
  #     re-runs it whole and builds the same ids;
  #   * a `Create` and a `Delete` of one document can run at once (the unique
  #     keys include the verb, and the queue runs several jobs), and on a first
  #     withdrawal there is no row yet for `FOR UPDATE` to lock. So each job
  #     takes a transaction-scoped advisory lock on the document first, then
  #     checks again, under it, that its verb still fits the live record: a
  #     `Delete` whose document is published again is stale and would withdraw
  #     the re-publish; a `Create` or `Update` of a document unpublished since
  #     would re-announce it.
  #
  # The document is built before the transaction: `to_document/3` reads
  # through caches and fired artifacts, which must not hold a pool connection
  # and the lock while they do.
  defp fan_out(settings, descriptor, record, verb, org_id) do
    identity = Actor.identity(settings)
    document = prepare(verb, record, identity, org_id)

    KilnCMS.Repo.transaction(fn ->
      lock_document(org_id, document.id)

      with :ok <- still_current(verb, descriptor, document.id, org_id),
           {:ok, verb, object_suffix} <- object_suffix(verb, document, org_id),
           activity = build(verb, Map.put(document, :object_suffix, object_suffix), identity),
           :ok <-
             Federation.deliver_to_followers(activity, activity_type(verb), document.id, org_id) do
        :ok
      else
        :skip -> :ok
        {:error, error} -> KilnCMS.Repo.rollback(error)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp activity_type("Create"), do: :create
  defp activity_type("Update"), do: :update
  defp activity_type("Delete"), do: :delete

  # Released at commit or rollback. Keyed on org and document, so unrelated
  # documents never wait on each other (a hash collision only serializes two).
  defp lock_document(org_id, document_id) do
    KilnCMS.Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "kiln:federation_object:#{org_id}:#{document_id}"
    ])
  end

  # A `Delete` of a document that is federatable again (re-published since the
  # unpublish) is stale: skip it, and the post its followers have stays up. A
  # `Delete` of one gated out (a non-public audience, say) still goes, so a
  # re-publish behind a paywall withdraws the public copy. Any other verb must
  # still pass its own gate.
  #
  # The re-check reads the record with **no** calculation loads: it runs
  # inside the transaction that holds the lock and a pool connection, and the
  # SEO calculations `perform/1`'s gate loads resolve branding and slug
  # descriptors through Cachex, whose miss fallback checks out a second
  # connection from another process. The gate needs only `state`, `audience`,
  # the passphrase hash and `locale`, all plain attributes.
  defp still_current("Delete", descriptor, document_id, org_id) do
    case federatable(descriptor, document_id, org_id, []) do
      {:ok, _record} -> :skip
      _gone -> :ok
    end
  end

  defp still_current(_verb, descriptor, document_id, org_id) do
    case federatable(descriptor, document_id, org_id, []) do
      {:ok, _record} -> :ok
      _gone -> :skip
    end
  end

  # ── the object id (#3712) ───────────────────────────────────────────────────

  # A `Delete` records that the current object id is withdrawn, and withdraws
  # exactly that id. The upsert leaves `object_suffix` alone and returns it, so
  # a retry withdraws the same id.
  defp object_suffix("Delete", document, org_id) do
    case Federation.record_object_tombstone(document.id,
           actor: Federation.system(),
           tenant: org_id
         ) do
      {:ok, object} -> {:ok, "Delete", object.object_suffix}
      {:error, error} -> {:error, error}
    end
  end

  # A document whose current id is withdrawn gets a new one before anything
  # names it again, since Mastodon refuses a `Create` of a URI it tombstoned
  # and ignores an `Update` of one. An `Update` that finds it so — its
  # re-publish's `Create` was gated out, say, and the document only now
  # federates — is sent as the `Create` it stands for; that `Create`'s id is
  # the publish's, so the re-publish's own job, if it runs later, repeats it
  # and receivers drop the copy. Otherwise the id stays: bare for a document
  # that was never withdrawn.
  defp object_suffix(verb, document, org_id) do
    case Federation.federated_objects(org_id, [document.id]) do
      {:ok, objects} ->
        case objects[document.id] do
          %{tombstoned_at: %DateTime{}} = object -> mint(object, document, org_id)
          %{object_suffix: suffix} -> {:ok, verb, suffix}
          nil -> {:ok, verb, nil}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  # Stored, never re-derived: `backdate_published_at` can move `published_at`
  # after the `Create` went out, and the outbox and the object route must keep
  # naming the id that was delivered. A retry of this job finds the row no
  # longer tombstoned and reuses the suffix. `:mint` only applies to a row that
  # is still tombstoned, a second guard behind the advisory lock.
  defp mint(object, document, org_id) do
    case Federation.mint_object_suffix(object, next_suffix(document, object.object_suffix),
           actor: Federation.system(),
           tenant: org_id
         ) do
      {:ok, minted} -> {:ok, "Create", minted.object_suffix}
      {:error, error} -> {:error, error}
    end
  end

  # The publish's `published_at` in unix microseconds (`prepare/4` already
  # fell back to `inserted_at`). Suffixes only ever grow, and never go below
  # zero: a backdated `published_at` could otherwise mint one a receiver has
  # already tombstoned, or one before 1970 that is no valid suffix.
  defp next_suffix(document, previous) do
    at = document.published_at || DateTime.utc_now()
    candidate = max(DateTime.to_unix(at, :microsecond), 0)

    if is_integer(previous) and candidate <= previous, do: previous + 1, else: candidate
  end

  # ── building ────────────────────────────────────────────────────────────────

  # An unpublish keeps `published_at`, so the `Delete` is paired with the
  # publish it withdraws (#3677) — the same fallback `to_document/3` uses. A
  # hard-deleted record has none; its `Tombstone` still names the current
  # object id, which the row kept (#3712).
  defp prepare("Delete", record, _identity, _org_id),
    do: %{id: record.id, published_at: record.published_at || Map.get(record, :inserted_at)}

  defp prepare(_verb, record, identity, org_id), do: to_document(record, identity, org_id)

  defp build("Delete", document, identity), do: Activity.delete(document, identity)
  defp build("Create", document, identity), do: Activity.create(document, identity)
  defp build("Update", document, identity), do: Activity.update(document, identity)

  defp to_document(record, identity, org_id) do
    descriptor = ContentTypes.get(to_string(document_type(record)), org_id)

    %{
      id: record.id,
      type: to_string(document_type(record)),
      title: record.title,
      url: public_url(record, descriptor, identity),
      summary: summary(record),
      published_at: record.published_at || record.inserted_at,
      updated_at: record.updated_at,
      markdown: markdown(record, org_id)
    }
  end

  defp document_type(%module{}) do
    if function_exported?(module, :__kiln_content_type__, 0),
      do: module.__kiln_content_type__(),
      else: :entry
  end

  # Built from the actor's **pinned** origin, not from `Tenant.base_url/1`: a
  # federated object's `url` must keep resolving under the same host its `id`
  # was minted under, or a follower's click lands somewhere the actor never
  # claimed.
  defp public_url(record, descriptor, identity) do
    prefix = if descriptor, do: ContentTypes.public_prefix(descriptor), else: ""
    locale = locale_prefix(record.locale)

    identity.origin <> locale <> "#{prefix}/#{record.slug}"
  end

  defp locale_prefix(locale) do
    if locale in [nil, ""] or locale == KilnCMS.I18n.default_locale(), do: "", else: "/#{locale}"
  end

  defp summary(record) do
    [Map.get(record, :excerpt), KilnCMS.Seo.Patterns.effective(record, :seo_description)]
    |> Enum.find(nil, &(is_binary(&1) and &1 != ""))
  end

  # The `:llm` artifact is already clean chunked Markdown of exactly the
  # published content. Absent (the window before firing completes) is fine —
  # `source` is optional, and an activity without it still carries the title,
  # summary and link that a timeline actually renders.
  defp markdown(record, org_id) do
    case KilnCMS.Firing.Engine.read(org_id, document_type(record), record.id, :llm) do
      {:ok, %{"markdown" => markdown}} when is_binary(markdown) -> markdown
      _other -> nil
    end
  end
end
