defmodule KilnCMS.Ask do
  @moduledoc """
  "Ask your content" — retrieval-augmented answering over **published** content
  (RAG, issue #339). The retrieval half of the pipeline, plus a pluggable
  generation seam.

  `answer/2` retrieves the most relevant published passages via
  `KilnCMS.Search.global/2` (keyword + semantic RRF, reranked when `rerank?/0`
  says so — degrading to keyword when semantic search is disabled, so it works
  with no model stack), assembles them into cited `sources`, and — if a
  generator is configured (see `KilnCMS.Ask.Generator`) — synthesizes an
  answer grounded in those sources.

  Retrieval is **anonymous, always** — it runs the read policies with no actor,
  so only published, `:public` content is ever retrieved, for every caller. That
  is what makes the promise in `docs/rag.md` and `config/runtime.exs` true:
  no draft or member-gated record can reach the model or the citations,
  whatever credential the request carried.

  ## Why this endpoint doesn't widen for a bearer token (#916)

  Every other headless read surface widens with the caller's role, and this one
  used to as well — it forwarded `conn.assigns[:current_user]` as the `:actor`.
  That was a leak with two independent causes, either of which was sufficient:
  `Content`'s read policy authorizes `ReadableContentType` *before* the
  published+public clause, and an `OrgAdmin` **bypass** sits above the whole
  block. So an editor's or admin's token pulled drafts and gated records into
  the prompt, and `/api/ask` shipped their excerpts to the configured provider.

  Flooring generation alone would have been the narrower fix, but it breaks the
  thing that makes a citation API usable: the model is told to cite by index,
  and the client renders `sources` by index, so the array in the prompt and the
  array in the response must be the same array. Retrieving anonymously keeps
  them identical **and** reuses the authorization path that was already correct,
  rather than adding a second filter that has to stay in step with the first.

  It also costs nothing real. `/api/ask` is the public site's Q&A endpoint;
  searching drafts is what `/editor/search` and the editor palette are for.
  Consequently `answer/2` takes no `:actor` — see #869 for why an ignored
  `:actor` option is worse than no option at all.

  With no generator configured (the default), it returns retrieval-only:
  `answer: nil`, `generated: false`, `generation: :disabled`, `sources: [...]`.
  `generation` is what separates that permanent state from a transient one —
  see `t:generation/0`.

  ## Enabling generation

      config :kiln_cms, KilnCMS.Ask,
        generator: KilnCMS.Ask.Generator.ReqLLM,
        model: "ollama:llama3.1"

  **Off by default** (`generator: nil`): a default install calls no module and
  sends nothing anywhere. The shipped adapter is provider-agnostic — `req_llm`
  carries `ollama` and `vllm` alongside the hosted providers, and every
  provider's `base_url` is overridable, so an on-prem endpoint needs no Kiln
  code. `egress?/0` reports which choice the operator actually made, resolved
  from the endpoint host rather than the provider name (`KilnCMS.LLM`).

  A site can bring its own provider, key and answer model (#1557, `route/1`,
  `KilnCMS.LLM.SiteProvider`). It then uses those and nothing of the
  operator's; a blank answer model is `generation: :disabled` for the site;
  and a provider that is set but unusable is `generation: :failed` — never an
  answer from the operator's provider.

  ## Why this one is budgeted harder than the other AI features

  `KilnCMS.Seo` and `KilnCMS.Assist` are reached by an authenticated editor
  clicking a control. `/api/ask` is **public and anonymous**: the per-IP
  pipeline limiter allows 120 requests a minute, which is a fine ceiling for a
  search query and an absurd one for model inference. So generation carries its
  own `KilnCMS.LLM.Budget` buckets, and the caller-side bucket falls back to the
  client address when there is no user to key on — see `answer/2`'s
  `:caller_id`. Exhausting a bucket degrades to retrieval-only; it never fails
  the request, because the sources are still a useful answer.

  ## Telling an anonymous caller they were throttled (#853)

  `generation: :rate_limited` is reported to anonymous callers too, and that is
  a decision rather than an oversight — a bucket's state is information about
  traffic, and one of the two buckets is shared.

  The per-caller bucket is keyed on the caller's address, which is *mostly*
  their own traffic reflected back — but not reliably. Everyone behind one NAT
  or proxy egress shares a key, and `KilnCMSWeb.RateLimit.client_key/1`
  collapses an unresolvable address to a single shared `"unknown"` bucket, so
  even the per-caller bucket can tell one stranger about another. The per-org
  bucket is shared by construction.

  And `retry_after` says which bucket it was, whether or not it means to. The
  two windows differ by default — a minute per caller, an hour per org — so any
  value above the per-caller window can only have come from the shared one, and
  it also says how far into that hour the org currently is.
  `KilnCMS.LLM.Budget.check/4` does not label the bucket, but the number gives
  it away, so treat this as disclosed rather than assuming it is not.

  Reported anyway, on two grounds: the pipeline's own per-IP limiter already
  answers 429 to the same anonymous caller and discloses more than an aggregate
  window position; and withholding it would preserve exactly the ambiguity #853
  exists to remove, in the case an operator most needs to diagnose — generation
  silently off for everyone because the shared bucket is spent. Clamping the
  reported value to the per-caller window was the alternative, and it is worse:
  it would tell a client to retry in a minute when the real wait is most of an
  hour, turning a disclosure into a lie the client acts on.
  """
  require Logger

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Ask.Answer
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.FetchError
  alias KilnCMS.I18n
  alias KilnCMS.LLM
  alias KilnCMS.LLM.Budget
  alias KilnCMS.LLM.Route
  alias KilnCMS.LLM.SiteProvider
  alias KilnCMS.Search

  @default_limit 6
  @max_limit 12

  @type source :: %{
          type: String.t(),
          title: String.t(),
          url: String.t(),
          excerpt: String.t() | nil
        }
  @typedoc """
  Why there is no generated answer, or `nil` when there is one (#853).

  `generated: false` on its own cannot be acted on: a client cannot tell "this
  deployment does not do generated answers, stop showing the spinner" from "you
  asked too fast, try again in a moment", and only the second has a recovery.

    * `:disabled` — no generator configured. The default install; permanent
      until an operator changes it.
    * `:rate_limited` — a `KilnCMS.LLM.Budget` bucket is exhausted. Transient;
      `retry_after` says for how long.
    * `:failed` — the generator errored, timed out, or returned nothing usable.
      Transient, but the caller cannot know when it clears.
    * `:no_question` — `q` was blank, so nothing was retrieved or generated.
      Not in #853's list, but the alternative was reporting `nil` (which means
      success) for a request that produced no answer at all.

  This is deliberately **coarser** than the `{:error, reason}` vocabulary
  `KilnCMS.Assist` and `KilnCMS.Seo` use internally, which separates `:crashed`
  from `:empty` from `:too_short`. Those two are reached by an authenticated
  editor who can act on the distinction; this one is public and anonymous, and
  the difference between "the model raised" and "the model returned whitespace"
  is not the caller's to act on — both mean *try again, we don't know when*.
  So they collapse into `:failed`, and only `:disabled` and `:rate_limited`,
  which carry genuinely different recoveries, stay apart.
  """
  @type generation :: :disabled | :rate_limited | :failed | :no_question | nil

  @typedoc """
  What `answer/2` returns. `answer` is plain text when present — see
  `KilnCMS.Ask.Answer` for exactly what that means.
  """
  @type result :: %{
          question: String.t(),
          answer: String.t() | nil,
          generated: boolean(),
          generation: generation(),
          retry_after: pos_integer() | nil,
          sources: [source()]
        }

  @doc "Whether a generator is configured. False on a default install."
  @spec enabled?() :: boolean()
  def enabled?, do: not is_nil(generator())

  @doc """
  The configured generator module, or `nil`.

  The shipped `KilnCMS.Ask.Generator.ReqLLM` additionally needs `model/0`; a
  bespoke module may well not, which is why `enabled?/0` keys on this alone.
  """
  @spec generator() :: module() | nil
  def generator, do: cfg(:generator, nil)

  @doc ~S(The `req_llm` model spec, e.g. `"ollama:llama3.1"`. `nil` unless set.)
  @spec model() :: String.t() | nil
  def model, do: cfg(:model, nil)

  @doc """
  Whether the retrieved candidates are reranked by the configured
  `KilnCMS.Search.Reranker` before the sources are picked.

  True under either switch: this module's own `rerank: true` (or
  `ASK_RERANK=true`), which reranks the ask path **alone**, or the global
  `KilnCMS.Search.rerank?/0`, which reranks every search surface and so this
  one too. The ask-only switch exists because the cost is so different: a
  cross-encoder is CPU inference over every candidate on every query, which a
  public search box or the editor palette cannot afford on a modest host, but
  a `/api/ask` question is a bounded call over at most `limit` candidates per
  registered content type. Either switch loads the model at boot
  (`KilnCMS.Application`); a default install loads nothing.

  Reranking fixes *ordering*, not recall: the cross-encoder can only promote
  a record the fused legs already returned. On the deployment that asked for
  this, the keyword leg's implicit AND and the semantic floor were dropping
  the right records before fusion, and no reranker can reorder a record that
  never arrived — so this stays default-off, and the recall defects come
  first. See docs/rag.md.
  """
  @spec rerank?() :: boolean()
  def rerank?, do: cfg(:rerank, false) or Search.rerank?()

  @doc """
  Where the ask path reranks, when `rerank?/0` says it does (#1937):

    * `:section` (the default) — each content type's candidates inside its
      own `KilnCMS.Search.hybrid/3` call, then a flat sort of every section
      by score. One reranker call per non-empty section.
    * `:union` — no section reranks; the sections are merged by fused score,
      the top `rerank_union/0` of that merge are reranked in **one** call
      (`KilnCMS.Search.rerank_records/3`), and the sources are taken from the
      result in that order.

  `:section` stays the default because adopting `:union` waits on a
  measurement (#1937's preregistered criteria, on a held-out real-traffic set
  none of its numbers have seen). `ASK_RERANK_SCOPE` (`section` / `union`)
  sets it in a release.
  """
  @spec rerank_scope() :: :section | :union
  def rerank_scope, do: cfg(:rerank_scope, :section)

  @doc """
  How the ask path's rerank combines with the fused order — `:replace` or
  `{:rrf, k}`, as `KilnCMS.Search.rerank_mode/0` describes — in either
  `rerank_scope/0`. Defaults to `KilnCMS.Search.rerank_mode/0`, so one
  setting covers both until this one is set. `ASK_RERANK_MODE` (`replace`,
  `rrf`, `rrf:<k>`) sets it in a release. #1937's candidate is the union
  scope at `{:rrf, 60}`.
  """
  @spec rerank_mode() :: Search.RerankOrder.mode()
  def rerank_mode, do: cfg(:rerank_mode, Search.rerank_mode())

  @doc """
  Whether the union rerank holds every source the question **names** — a
  hit whose legs include `:title` or `:alias` — at its fused position, and
  reorders only the rest (`KilnCMS.Search.RerankOrder.pin/3`). Off by
  default; `:union` scope only (a section has no cross-type fused rank to
  hold). `ASK_RERANK_PIN` sets it in a release.

  The cross-encoder prefers a record that *answers* a question to the record
  the question *names*: in #1937's simulation, "what does ST36 treat" moved
  from @1 to @3, behind point combinations. The pin is the preregistered fix
  for exactly that, specified before it was measured.
  """
  @spec rerank_pin?() :: boolean()
  def rerank_pin?, do: cfg(:rerank_pin, false)

  @doc """
  How many of the merged sections' strongest candidates the `:union` scope
  reranks — the union's size. Default 30, #1937's preregistered union. A
  candidate below it keeps its fused place after the reranked ones, which at
  the default per-section depth (6) and `limit` ≤ 12 it can never reach.
  """
  @spec rerank_union() :: pos_integer()
  def rerank_union, do: cfg(:rerank_union, 30)

  @doc "The configured provider name, from the `\"provider:model\"` spec."
  @spec provider() :: String.t() | nil
  def provider, do: LLM.provider(model())

  @doc """
  Whether answering sends content outside the deployment.

  Resolved from the endpoint host, not the provider name — see
  `KilnCMS.LLM.egress?/2`. `false` when no model is configured: a bespoke
  generator's destination is not ours to classify, and claiming egress we
  can't demonstrate is as misleading as denying egress we can.
  """
  @spec egress?() :: boolean()
  def egress?, do: enabled?() and LLM.egress?(model(), cfg(:base_url, nil))

  @doc "The endpoint host answering would talk to, as configured."
  @spec endpoint_host() :: String.t() | nil
  def endpoint_host, do: LLM.endpoint_host(model(), cfg(:base_url, nil))

  @doc """
  Largest answer kept, in characters. `KilnCMS.Ask.Answer` cuts to it after
  removing markup, so it bounds the plain text a caller receives.
  """
  @spec max_output_chars() :: pos_integer()
  def max_output_chars, do: cfg(:max_output_chars, 4_000)

  @doc "Request options for the shipped `req_llm` adapter."
  @spec request_opts() :: keyword()
  def request_opts, do: request_opts(Route.operator(model()))

  @doc """
  Request options for `route`. The operator's `base_url` is added only to the
  operator's route: a site's route (#1557) carries its own endpoint.
  """
  @spec request_opts(Route.t()) :: keyword()
  def request_opts(%Route{source: source}) do
    opts = [
      # Cooler than block assist's 0.6: this path restates retrieved facts, and
      # every degree of creativity here is a degree of confabulation.
      temperature: cfg(:temperature, 0.2),
      max_tokens: cfg(:max_tokens, 800),
      receive_timeout: cfg(:timeout_ms, 30_000)
    ]

    if source == :operator, do: put_base_url(opts, cfg(:base_url, nil)), else: opts
  end

  # `base_url` has to reach the request, not just `egress?/0`. Read only by the
  # classifier it would be a key that silences the egress warning without moving
  # a single byte — the same trap `KilnCMS.Assist` documents.
  defp put_base_url(opts, nil), do: opts
  defp put_base_url(opts, base_url), do: Keyword.put(opts, :base_url, base_url)

  @doc """
  Answer `question` from published content.

  Retrieval is anonymous whatever the caller — see the moduledoc. There is
  deliberately no `:actor` or `:authorize?` option (#916).

  Options:

    * `:tenant` — the organization to retrieve within (#336).
    * `:locale` — content locale (defaults to the configured default).
    * `:limit` — max sources to retrieve (clamped to #{@max_limit}).
    * `:generator` — override the configured generator module (mainly for tests).
    * `:caller_id` — an opaque identity for the caller's generation budget.
      The controller passes the signed-in user's id when there is one and the
      client address otherwise. Rate limiting, **not** authorization — it never
      widens what is retrieved. Omitted, the caller bucket is skipped, the way
      `KilnCMS.LLM.Budget` treats a `nil` id everywhere else.

  Retrieval always runs. Generation is skipped — leaving `answer: nil,
  generated: false` — when no generator is configured, when a budget bucket is
  exhausted, or when the generator errors. `generation` says which of those it
  was, and `retry_after` (seconds) is set for the one case that has a deadline.
  """
  @spec answer(String.t(), keyword()) :: result()
  def answer(question, opts \\ []) do
    question = question |> to_string() |> String.trim()

    if question == "" do
      result(question, nil, [], :no_question, nil)
    else
      locale = validate_locale(opts[:locale])

      # `actor: nil, authorize?: true` — pinned, not defaulted, and not taken
      # from `opts`. This is the endpoint's published-only floor (#916): it runs
      # the same read policies an anonymous HTTP caller runs, so `sources` is
      # world-readable content by construction rather than by a filter that
      # could drift. A caller cannot widen it.
      read_opts = [
        actor: nil,
        authorize?: true,
        # Tenant (#336): retrieval via `Search.global` scopes to this org.
        tenant: opts[:tenant],
        locale: locale,
        limit: clamp(opts[:limit])
      ]

      sources = retrieve(question, read_opts)

      case generate(pick_route(opts), question, sources, locale, opts) do
        {:ok, answer} ->
          result(question, answer, sources, nil, nil)

        :disabled ->
          result(question, nil, sources, :disabled, nil)

        # The only outcome with a deadline the caller can act on. Rounded
        # through `AccountThrottle.retry_after_seconds/1` rather than here:
        # it is exported precisely so the surfaces that answer "come back in N
        # seconds" round the same way, and it already never answers 0 — which
        # would invite an immediate retry straight into another refusal.
        {:error, {:budget, retry_after_ms}} ->
          result(question, nil, sources, :rate_limited, retry_after_seconds(retry_after_ms))

        _error ->
          result(question, nil, sources, :failed, nil)
      end
    end
  end

  # `generated` is kept, and kept as the plain boolean it always was: it is the
  # field existing clients read, and #853 is additive by construction.
  defp result(question, answer, sources, generation, retry_after) do
    %{
      question: question,
      answer: answer,
      generated: not is_nil(answer),
      generation: generation,
      retry_after: retry_after,
      sources: sources
    }
  end

  defp retry_after_seconds(ms), do: AccountThrottle.retry_after_seconds(ms)

  # --- retrieval -------------------------------------------------------------

  defp retrieve(question, read_opts) do
    limit = Keyword.fetch!(read_opts, :limit)

    hits =
      if rerank?() and rerank_scope() == :union do
        question
        |> candidates(read_opts, rerank: false)
        |> rerank_union(question)
        |> Enum.take(limit)
      else
        # `rerank:` is this path's own verdict (`rerank?/0`), not the global
        # switch's, which is what lets a deployment rerank here and nowhere
        # else. Each section reranks its own candidates (`rerank_scope/0`
        # `:section`), and every section's scores come from the same
        # cross-encoder for the same question, so the flat sort in
        # `candidates/3` is a rerank of the whole union — `limit` candidates
        # per registered content type through the model, per question, in one
        # call per section.
        question
        |> candidates(read_opts, rerank: rerank?(), rerank_mode: rerank_mode())
        |> Enum.take(limit)
      end

    Enum.map(hits, fn {record, type, ct} -> source(record, type, ct, read_opts[:locale]) end)
  end

  # Every content section's hits for `question`, as `{record, type, ct}`,
  # flat-sorted by score — fused, or the section's reranked score when
  # `rerank_opts` reranks per section.
  defp candidates(question, read_opts, rerank_opts) do
    # Only the sections this reads. `/api/ask` is public and anonymous, so the
    # sweep it triggers is the one most worth not paying for twice over — it
    # used to run media and every taxonomy resource and discard them (#960).
    # `:limit` is the per-section depth: each section contributes at most
    # `limit` hits, the depth #1937's union was preregistered at.
    sections =
      Search.global(
        question,
        read_opts ++ rerank_opts ++ [passage: true, sections: Search.content_sections()]
      )

    compiled =
      Enum.flat_map(ContentTypes.all(), fn ct ->
        sections
        |> Map.get(ct.section, [])
        |> Enum.map(&{&1, to_string(ct.type), ct})
      end)

    dynamic =
      Enum.flat_map(sections.entries, fn record ->
        # Resolve the entry's dynamic type within its own site (epic #336).
        case ContentTypes.get_dynamic(record.type_name, record.org_id) do
          nil -> []
          ct -> [{record, record.type_name, ct}]
        end
      end)

    # Each section comes back ranked within its type, and every hit carries
    # the score it was ranked by. Those scores are comparable across sections
    # — one `k` and one set of leg weights for the whole sweep, or one
    # reranker for the whole sweep — so the strongest sources *overall* are a
    # flat sort over all of them. This used to be `(compiled ++ dynamic) |>
    # Enum.take(limit)` under a comment claiming to interleave by strength;
    # what it did was flatten in registry order, and the registry sorts by
    # label, so every "Guide" hit outranked every "Recipe" hit however weak,
    # and a question about two recipes cited a guide page first and the recipes
    # seventh and eighth. Ties (two keyword-only rank-1 hits score the same)
    # keep the registry order — the sort is stable — so nothing about the old
    # order survives except as the tiebreak.
    Enum.sort_by(
      compiled ++ dynamic,
      fn {record, _type, _ct} -> Search.hit_score(record) || 0.0 end,
      :desc
    )
  end

  # The `:union` scope (#1937): the fused merge's top `rerank_union/0`,
  # reranked in ONE call, the rest after it in fused order. Per section, a
  # question touching eight content types paid up to eight padded batches, and
  # a blend with the fused order was impossible — the cross-type fused rank is
  # not visible inside a section. Here it is the candidate's position in the
  # merge, which is exactly what `{:rrf, k}` and the pin read.
  #
  # A failed call hands the union back as it came — fused order, fused scores
  # — rather than the per-section path's partial mix, where one failed section
  # kept its RRF scores (~0.01–0.05) beside the others' 0–1 reranker scores and
  # the flat sort ranked every reranked source above every fused one.
  defp rerank_union(candidates, question) do
    {union, rest} = Enum.split(candidates, rerank_union())

    meta =
      Map.new(union, fn {record, type, ct} -> {{record.__struct__, record.id}, {type, ct}} end)

    reranked =
      question
      |> Search.rerank_records(Enum.map(union, &elem(&1, 0)),
        mode: rerank_mode(),
        pin: rerank_pin?()
      )
      |> Enum.map(fn record ->
        {type, ct} = Map.fetch!(meta, {record.__struct__, record.id})
        {record, type, ct}
      end)

    reranked ++ rest
  end

  defp source(record, type, ct, locale) do
    %{
      type: type,
      title: record.title,
      url: I18n.localized_path(locale, "#{ContentTypes.public_prefix(ct)}/#{record.slug}"),
      excerpt: excerpt(record),
      # Additive (the proposal's P6): the fused score and the legs that
      # matched, so a client can threshold, debug a ranking, or build an
      # evaluation set against the public API instead of the internals.
      score: Search.hit_score(record),
      legs: Search.hit_legs(record)
    }
  end

  # The `passage` calc: a grounding-sized, mark-free excerpt (see the calc in
  # `KilnCMS.CMS.Content`), already plain text. It replaced the search page's
  # `highlight` snippet here — 18 words with the `<mark>` tags stripped —
  # which on a query naming the record degenerated to its title and a heading
  # or two, and a generator grounded on "Pad Thai Ingredients Method Sen
  # Lek" correctly answered that its sources said nothing.
  defp excerpt(record) do
    case Map.get(record, :passage) do
      text when is_binary(text) and text != "" -> text
      _none -> nil
    end
  end

  # --- generation seam -------------------------------------------------------

  @doc """
  Where generation goes for the site `org_id` — the same contract as
  `KilnCMS.Seo.route/1`, except that a module-only operator configuration
  (a bespoke generator with no `model:`) counts as on, as `enabled?/0` says.
  """
  @spec route(term()) ::
          {:ok, module(), Route.t()} | {:error, :disabled | {:site_provider, term()}}
  def route(org_id) do
    case SiteProvider.resolve(org_id, :ask) do
      :operator ->
        if enabled?(),
          do: {:ok, generator(), Route.operator(model())},
          else: {:error, :disabled}

      :off ->
        {:error, :disabled}

      {:site, route} ->
        {:ok, KilnCMS.Ask.Generator.ReqLLM, route}

      {:error, reason} ->
        {:error, {:site_provider, reason}}
    end
  end

  # `:generator` in `opts` is a test override of the operator's module, and
  # takes the operator's path whatever the site has.
  defp pick_route(opts) when is_list(opts) do
    case Keyword.fetch(opts, :generator) do
      {:ok, nil} -> {:error, :disabled}
      {:ok, module} -> {:ok, module, Route.operator(model())}
      :error -> route(opts[:tenant])
    end
  end

  defp generate({:error, :disabled}, _question, _sources, _locale, _opts), do: :disabled

  # The site's own provider is set but unusable (#1557): no answer, reported
  # as `:failed` like any other transient generation failure — and never sent
  # to the operator's provider instead. See `KilnCMS.LLM.SiteProvider`.
  defp generate({:error, {:site_provider, reason}}, _question, _sources, _locale, _opts) do
    Logger.warning(
      "Ask generation refused: this site's AI provider is set but #{SiteProvider.describe_error(reason)}"
    )

    {:error, {:site_provider, reason}}
  end

  defp generate({:ok, module, route}, question, sources, locale, opts) when is_atom(module) do
    with :ok <- check_budget(opts) do
      module
      |> invoke(question, sources, locale, route)
      # Every generator's output reaches `answer` through
      # `KilnCMS.Ask.Answer`, which normalizes it to capped plain text: the
      # answer goes to an anonymous HTTP client and to front ends this repo
      # does not own.
      |> Answer.normalize_result(sources)
    end
  end

  # `generate/3` is the preferred arity — it carries the content locale — but
  # the behaviour's required callback is still `generate/2` (#361's contract),
  # so a generator written before this existed must keep working untouched.
  #
  # A site's route (#1557) always runs the shipped adapter, which has
  # `generate/3`; an operator's bespoke generator is handed what it was before.
  defp invoke(module, question, sources, locale, route) do
    if Code.ensure_loaded?(module) and function_exported?(module, :generate, 3) do
      module.generate(question, sources, generator_opts(route, locale: locale))
    else
      module.generate(question, sources)
    end
  rescue
    error ->
      # A generator failure must degrade to retrieval-only, never 500 the ask.
      # What it raised, not its message: that can quote the request.
      Logger.error("Ask generator #{inspect(module)} failed: #{FetchError.describe(error)}")
      {:error, FetchError.strip(error)}
  catch
    :exit, reason ->
      Logger.error("Ask generator #{inspect(module)} exited: #{FetchError.describe(reason)}")
      {:error, FetchError.strip(reason)}
  end

  defp generator_opts(%Route{source: :site} = route, opts), do: Keyword.put(opts, :llm, route)
  defp generator_opts(_route, opts), do: opts

  # The caller bucket falls back to the client address for anonymous callers;
  # without that the only real ceiling on a public endpoint would be the org
  # bucket, which one client could exhaust for everybody. The controller
  # resolves the identity, because it is the only layer that still knows who
  # signed in — retrieval here is deliberately actorless (#916).
  defp check_budget(opts) do
    case Budget.check("ask", opts[:tenant], opts[:caller_id], budget_limits()) do
      :ok ->
        :ok

      # Re-tagged, not passed through. `Answer.normalize_result/2` hands a
      # generator's own `{:error, reason}` back untouched, so an adapter
      # forwarding a provider 429 as `{:error, {:rate_limited, ms}}` would
      # otherwise land in the same clause and be reported as one of OUR
      # buckets — sending an operator to inspect `per_user_limit` for a limit
      # that lives at the provider.
      {:error, {:rate_limited, retry_after_ms}} ->
        Logger.info("Ask generation rate-limited; degrading to retrieval-only")
        {:error, {:budget, retry_after_ms}}
    end
  end

  defp budget_limits do
    [
      # Tighter than assist's per-user allowance: that bucket identifies a
      # signed-in editor, this one usually identifies an IP address.
      per_user: cfg(:per_user_limit, {5, :timer.minutes(1)}),
      per_org: cfg(:per_org_limit, {300, :timer.hours(1)})
    ]
  end

  defp cfg(key, default) do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end

  defp validate_locale(locale) do
    if locale in I18n.locales(), do: locale, else: I18n.default_locale()
  end

  defp clamp(nil), do: @default_limit
  defp clamp(n) when is_integer(n) and n > 0, do: min(n, @max_limit)
  defp clamp(_), do: @default_limit
end
