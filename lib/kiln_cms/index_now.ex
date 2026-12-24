defmodule KilnCMS.IndexNow do
  @moduledoc """
  IndexNow (#2257): when a public page's URL changes what it serves, tell the
  participating search engines (Bing, Yandex, Seznam, Naver, Yep and the
  others behind `api.indexnow.org`) so they recrawl it now instead of whenever
  they next pass.

  ## Where the events come from

  `KilnCMS.Webhooks.dispatch/4` is the funnel every content lifecycle
  notification goes through (publish, publish changes, scheduled publish,
  a live edit, unpublish, archive, trash, restore, a release go-live), and it
  calls `handle_event/5` beside automation and federation. A notifying re-fire
  sweep (`announce: :delivery`), taxonomy events and domain events
  (`release.published`, `form.submitted`, …) never reach this module.

  ## What is submitted

  The document is re-read by id (the webhook payload has no `path_alias` and
  is a public contract), and its URL is `KilnCMS.PublicUrl`'s, the one
  `/sitemap.xml` lists. It is submitted when:

    * `published`, `updated`, `restored`: the document is published, public
      (audience `:public`, no passphrase) and not `noindex`;
    * `unpublished`, `deleted` (trash): it **was** published before the action
      (`withdraws?`) and was public and indexable, so an engine that has the
      page learns it is gone. An unpublish or an archive folds held edits into
      the row as it goes, so its URL and its gates are the live row's, which the
      dispatch hands over.

  A document whose `canonical_url` names another URL is skipped: the page says
  it is not the one to index.

  Nothing is sent from the request. The URL is upserted into
  `KilnCMS.CMS.IndexNowPending` (one row per site and URL, so repeated saves
  are one row) and `KilnCMS.IndexNow.FlushWorker` sends the site's queue in one
  request after `debounce_seconds/0`.

  ## When nothing is submitted

    * The site has not turned it on (`KilnCMS.CMS.SiteIndexNow`, off by default).
    * The deployment does not submit (`submit?/0`): only production builds with
      no `KILN_ENV_LABEL`, unless `KILN_INDEXNOW` says otherwise. A demo never
      submits. A staging clone loses the setting in the scrub.

  `handle_event/5` never raises: a failure to queue a notification must not
  fail a publish.
  """
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.IndexNow.FlushWorker

  @default_endpoint "https://api.indexnow.org/indexnow"

  # Events that may change what a public URL serves.
  @submitting_verbs ~w(published updated restored)
  @withdrawing_verbs ~w(unpublished deleted)

  @doc """
  Whether this deployment submits at all. `config :kiln_cms, KilnCMS.IndexNow,
  submit:` is `true`, `false` or `:auto` (production runtime default): `:auto`
  submits only when the deployment carries no `KILN_ENV_LABEL` (a staging,
  preview or demo label means "not the real site").
  """
  @spec submit?() :: boolean()
  def submit? do
    case Keyword.get(config(), :submit, false) do
      true -> true
      :auto -> is_nil(KilnCMS.Environment.label())
      _off -> false
    end
  end

  @doc "The IndexNow endpoint submissions are POSTed to."
  @spec endpoint() :: String.t()
  def endpoint, do: Keyword.get(config(), :endpoint, @default_endpoint)

  @doc "How long a queued URL waits for others before the site's flush runs."
  @spec debounce_seconds() :: non_neg_integer()
  def debounce_seconds, do: Keyword.get(config(), :debounce_seconds, 60)

  @doc "Queued URLs older than this are dropped instead of sent."
  @spec stale_after_seconds() :: pos_integer()
  def stale_after_seconds, do: Keyword.get(config(), :stale_after_seconds, 7 * 24 * 3600)

  @doc "The protocol's ceiling on URLs per request."
  @spec max_urls() :: pos_integer()
  def max_urls, do: Keyword.get(config(), :max_urls, 10_000)

  @doc """
  Whether a failed submission's URLs stay queued, from the engine's HTTP
  `status` (`nil` when no answer came): the same request can succeed later
  after a network error, a `403`, a `429` or a `5xx`. Any other refusal is for
  good, and `KilnCMS.IndexNow.FlushWorker` drops the batch.
  """
  @spec keeps_batch?(pos_integer() | nil) :: boolean()
  def keeps_batch?(nil), do: true
  def keeps_batch?(status), do: status in [403, 429] or status >= 500

  @doc "The path of the key file on every site (`KilnCMSWeb.IndexNowController`)."
  @spec key_path() :: String.t()
  def key_path, do: "/indexnow.txt"

  @doc false
  # Extra Req options (a `Req.Test` plug in the test env).
  def req_options, do: Keyword.get(config(), :req_options, [])

  @doc "The actor the IndexNow pipeline reads and writes as (`docs/policy-matrix.md`)."
  @spec system() :: KilnCMS.SystemActor.t()
  def system, do: KilnCMS.OrgSettings.system(:index_now)

  @doc """
  The site's IndexNow row when it is enabled and has a key, else `nil`. Read
  as the system actor with `authorize_with: :error`, so a refused read is an
  error rather than a silent "off".
  """
  @spec settings(Ash.UUID.t()) :: struct() | nil
  def settings(org_id) when is_binary(org_id) do
    case CMS.list_site_index_now(actor: system(), tenant: org_id, authorize_with: :error) do
      {:ok, [%{enabled: true, key: key} = row | _]} when is_binary(key) -> row
      {:ok, _none} -> nil
      {:error, error} -> raise Ash.Error.to_ash_error(error)
    end
  end

  @doc """
  Called from `KilnCMS.Webhooks.dispatch/4` for each content event: queue the
  document's URL when it should be submitted (see the moduledoc). `live` is the
  row a withdrawn document was live as, when the caller has it; the document is
  re-read otherwise. Never raises.
  """
  @spec handle_event(String.t(), map(), Ash.ToTenant.t() | nil, boolean(), struct() | nil) :: :ok
  def handle_event(event, payload, org, withdraws?, live \\ nil) do
    with true <- submit?(),
         {type, verb} <- parse(event),
         false <- event in KilnCMS.CMS.WebhookEndpoint.domain_events(),
         org_id when is_binary(org_id) <- org_id(org),
         id when is_binary(id) <- field(payload, :id),
         %{} <- settings(org_id),
         %{} = descriptor <- ContentTypes.get(type, org_id),
         %{} = record <- live || fetch(descriptor, id, verb, org_id),
         true <- eligible?(verb, record, withdraws?),
         url = url(org_id, record, descriptor),
         true <- canonical?(record, url) do
      enqueue(org_id, url)
    end

    :ok
  rescue
    error ->
      Logger.warning("IndexNow.handle_event/5 failed for #{event}: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Queue `url` for `org_id` and make sure a flush is coming. The upsert is the
  per-URL debounce; the job is unique per site while one is waiting, running
  or retrying, so a burst of publishes is one request.
  """
  @spec enqueue(Ash.UUID.t(), String.t()) :: :ok
  def enqueue(org_id, url) do
    CMS.enqueue_index_now_url!(url, actor: system(), tenant: org_id)
    schedule_flush(org_id, debounce_seconds())
  end

  @doc "Insert the site's flush job (deduplicated while one is pending)."
  @spec schedule_flush(Ash.UUID.t(), non_neg_integer()) :: :ok
  def schedule_flush(org_id, in_seconds) do
    %{org_id: org_id} |> FlushWorker.new(schedule_in: in_seconds) |> Oban.insert!()
    :ok
  end

  # `<type>.<verb>`; the type may itself contain dots in no case we serve, so
  # split on the last one.
  defp parse(event) when is_binary(event) do
    case String.split(event, ".") do
      [_, _ | _] = parts ->
        {verb, type} = List.pop_at(parts, -1)
        type = Enum.join(type, ".")
        if verb in @submitting_verbs or verb in @withdrawing_verbs, do: {type, verb}, else: nil

      _other ->
        nil
    end
  end

  defp parse(_event), do: nil

  # The document whose lifecycle event just committed, re-read for its URL
  # fields, audience and flags (an unpublished or trashed one included, which
  # no public read returns).
  defp fetch(descriptor, id, "deleted", org_id) do
    # authorize?: false — a system read by id of a just-trashed document,
    # tenant-scoped; only its URL fields, audience and flags are used.
    case ContentTypes.list_trashed!(descriptor,
           authorize?: false,
           tenant: org_id,
           query: [filter: [id: id], limit: 1]
         ) do
      [record | _] -> record
      _none -> nil
    end
  end

  defp fetch(descriptor, id, _verb, org_id) do
    # authorize?: false — a system read by id of the document just written,
    # tenant-scoped; only its URL fields, audience and flags are used.
    case ContentTypes.get_record(descriptor, id, authorize?: false, tenant: org_id) do
      {:ok, record} -> record
      _error -> nil
    end
  end

  defp eligible?(verb, record, _withdraws?) when verb in @submitting_verbs,
    do: record.state == :published and indexable?(record)

  defp eligible?(verb, record, withdraws?) when verb in @withdrawing_verbs,
    do: withdraws? == true and indexable?(record)

  # Public to an anonymous visitor (`KilnCMS.CMS.Audiences.public_to_anonymous?/1`
  # without its state test, which the verb decides) and not hidden from search.
  # Fails closed: a field the record does not carry is not public.
  defp indexable?(record) do
    Map.get(record, :audience) == :public and
      is_nil(Map.get(record, :access_password_hash, :absent)) and
      Map.get(record, :noindex) == false
  end

  defp url(org_id, record, descriptor) do
    org_id
    |> KilnCMSWeb.Tenant.base_url()
    |> KilnCMS.PublicUrl.url(record, ContentTypes.public_prefix(descriptor))
  end

  # A document whose canonical URL is another page is that page's duplicate.
  defp canonical?(record, url) do
    case Map.get(record, :canonical_url) do
      canonical when is_binary(canonical) and canonical != "" -> canonical == url
      _none -> true
    end
  end

  defp field(payload, key) when is_map(payload),
    do: Map.get(payload, key) || Map.get(payload, Atom.to_string(key))

  defp field(_payload, _key), do: nil

  defp org_id(org_id) when is_binary(org_id), do: org_id
  defp org_id(%{id: id}) when is_binary(id), do: id
  defp org_id(_org), do: nil

  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
