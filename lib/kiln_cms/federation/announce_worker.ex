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
      fan_out(settings, document, verb, org_id)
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
    case load(descriptor, document_id, org_id) do
      {:ok, record} -> {:ok, record}
      _other -> {:ok, %{id: document_id, title: nil, slug: nil, locale: nil, published_at: nil}}
    end
  end

  defp federatable_document(descriptor, document_id, org_id, _verb) do
    # Published, `:public`, and not passphrase-locked — the same three-part rule
    # the Meilisearch index and related-content suggestions apply, and now the
    # same expression of it (#1006). It used to be spelled here with
    # `Map.get(record, :audience, :public)`, which defaults a MISSING audience to
    # public: an Announce is a push to strangers' timelines with the title and a
    # link, so the one direction that must never fail open is this one. A lock
    # says the same thing more plainly, and federating past it is the loudest
    # possible way to ignore it (#496).
    with {:ok, record} <- load(descriptor, document_id, org_id),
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
  defp load(%{resource: resource}, document_id, org_id) when not is_nil(resource) do
    # authorize?: false — a content read (#1402): a `Delete` must find a record
    # that is no longer published (and sends only its id), and every other
    # verb must pass `public_to_anonymous?/1` above; a system grant on content
    # would be a standing read of every draft.
    case Ash.get(resource, document_id,
           authorize?: false,
           tenant: org_id,
           load: seo_loads(resource)
         ) do
      {:ok, record} -> {:ok, record}
      _other -> :skip
    end
  end

  defp load(_descriptor, _document_id, _org_id), do: :skip

  # Filtered against the resource rather than named flat: Ash *raises*
  # `NoSuchField` for an unknown load, which the `_other -> :skip` above cannot
  # catch — so a federating resource that did not come from the `Content` macro
  # would burn its Oban retries instead of skipping. An Announce is irrevocable;
  # its failure modes should stay boring.
  defp seo_loads(resource) do
    Enum.filter(KilnCMS.Seo.Patterns.loads(), &Ash.Resource.Info.calculation(resource, &1))
  end

  # ── fan-out ─────────────────────────────────────────────────────────────────

  defp fan_out(settings, document, verb, org_id) do
    identity = Actor.identity(settings)
    activity = build(verb, document, identity, settings, org_id)
    activity_type = verb |> String.downcase() |> String.to_existing_atom()

    Federation.deliver_to_followers(activity, activity_type, document.id, org_id)
  end

  # An unpublish keeps `published_at`, so the `Delete` is paired with the
  # publish it withdraws (#3677) — the same fallback `to_document/4` uses.
  defp build("Delete", document, identity, _settings, _org_id) do
    published_at = document.published_at || Map.get(document, :inserted_at)
    Activity.delete(%{id: document.id, published_at: published_at}, identity)
  end

  defp build(verb, record, identity, settings, org_id) do
    document = to_document(record, identity, settings, org_id)

    case verb do
      "Create" -> Activity.create(document, identity)
      "Update" -> Activity.update(document, identity)
    end
  end

  defp to_document(record, identity, _settings, org_id) do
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
