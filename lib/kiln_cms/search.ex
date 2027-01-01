defmodule KilnCMS.Search do
  @moduledoc """
  Semantic / hybrid search facade and config access.

  All knobs live under `config :kiln_cms, KilnCMS.Search` (see
  `docs/semantic-search-plan.md`). With `semantic: false` (the default) the
  embedding model never loads and content writes skip embedding work, so the
  default install pays nothing.
  """
  require Logger

  alias KilnCMS.Limits
  alias KilnCMS.Search.Budget
  alias KilnCMS.Search.NameTerms
  alias KilnCMS.Search.RerankOrder
  alias KilnCMS.Search.Synonyms

  @doc "Whether semantic search is enabled."
  @spec semantic?() :: boolean()
  def semantic?, do: cfg(:semantic, false)

  @doc "The configured embedder adapter module."
  @spec embedder() :: module()
  def embedder, do: cfg(:embedder, KilnCMS.Search.Embedder.Bumblebee)

  @doc "Hugging Face model id used for embeddings."
  @spec model() :: String.t()
  def model, do: cfg(:model, "BAAI/bge-small-en-v1.5")

  @doc "Embedding vector dimension (must match the model)."
  @spec dim() :: pos_integer()
  def dim, do: cfg(:dim, 384)

  @doc """
  Hidden-state pooling for the embedding serving. `:cls_token_pooling` (the
  default) suits the bge family; multilingual models like
  `paraphrase-multilingual-MiniLM-L12-v2` and the e5 family use
  `:mean_pooling`. Must match how the configured model was trained.
  """
  @spec pooling() :: atom()
  def pooling, do: cfg(:pooling, :cls_token_pooling)

  @doc """
  Compiled batch size of the embedding serving.

  `Nx.Serving` **pads a partial batch up to this size**, so a lone
  interactive query costs a full batch's compute. Throughput is largely
  unaffected by the choice (the per-token matmuls dominate, and they are
  already large at batch 1), so an install that embeds one query at a time —
  a semantic search box, a related-content section — wants this small even
  though a bulk backfill does not care. Default 8.
  """
  @spec batch_size() :: pos_integer()
  def batch_size, do: cfg(:batch_size, 8)

  @doc """
  Compiled sequence length of the embedding serving. Inputs are padded (or
  truncated) to it, so cost is driven by this number and *not* by the real
  input length.

  A **list** compiles one computation per length and routes each input to the
  smallest one that fits it. That is usually what you want: queries are a
  handful of tokens while documents run to the full window, and a single
  fixed length has to serve both — so `[64, 128, 512]` keeps long documents
  at full fidelity while letting a short query skip the padding it does not
  need. The cost is compile time and memory per extra bucket.

  Default 512 (single length, the model's full window).
  """
  @spec sequence_length() :: pos_integer() | [pos_integer()]
  def sequence_length, do: cfg(:sequence_length, 512)

  @doc """
  How many of `global/2`'s sections may run concurrently — and so how many
  pooled connections one search can hold at once. Default 2.

  Each section checks a connection out per query, not for its whole run, so
  this is a ceiling on a search's queries *in flight*. At 1 the sections run
  one after another in the caller's process; above 1 they fan out over that
  many tasks.

  It was 4 until #1712 measured it. Four in flight per search fill a
  10-connection pool (`POOL_SIZE`, the default) at two and a half concurrent
  searches, and then every request on the node, search or not, queues for a
  connection; under enough load the pool drops them. At 2 a lone search is
  still about twice as fast as at 1 (a sweep is eight or so sections of a
  couple of milliseconds each), and a busy node was no slower. Raise it only
  on a node whose pool is sized for `section_concurrency × concurrent
  searches` on top of everything else; see `docs/performance.md`.
  """
  @spec section_concurrency() :: pos_integer()
  def section_concurrency, do: cfg(:section_concurrency, 2)

  @doc """
  How long one `global/2` sweep may take before it answers with what it has,
  in milliseconds. Default 1500; `:infinity` turns the budget off.

  A sweep normally takes tens of milliseconds, so the budget is not a target.
  It caps the tail: a query embedded while the serving is still compiling, a
  nearest-neighbor scan on a cold index, a pool queue during a deploy. Those
  used to hold a request for as long as they took (27.6 s was measured in
  production around a deploy, #2166). The query embedding gets half of the
  budget, and at most `embed_slots/0` budgeted embeddings (and
  `rerank_slots/0` reranks) are in a serving at once: a call the budget gave
  up on still runs there, so past that a search skips the leg instead of
  queueing behind abandoned work. A leg still running at the deadline is dropped, and the legs that
  finished are fused as usual. The sweep says what was dropped
  (`global_report/2`), and `GET /api/search` passes that on as `partial`.
  A reranker that has not finished by the deadline leaves its section in
  fused order.

  The budget is checked between legs, so a section stops at the next leg
  after the deadline. At `section_concurrency/0` above 1 it is also
  enforced: a section still running `cut_grace/0` after the deadline is
  killed. At 1 the sections run in the caller's process, and a single leg
  already running is not interrupted: a later leg simply does not start.
  """
  @spec query_budget() :: pos_integer() | :infinity
  def query_budget, do: cfg(:query_budget, 1_500)

  @doc """
  How long a sweep that `query_budget/0` cut waits for its running sections
  to return on their own before killing them, in milliseconds. Default 100.

  A section checks the deadline between its legs, so most stop within one
  query of it. Killing one mid-query instead makes Postgrex cancel the query
  and DBConnection reconnect: one new connection (a TLS handshake and
  authentication against a remote database) for each section killed while
  it held one (#2614). The grace spares that for every query that finishes
  inside it; a query still running after it is killed as before. The cost
  is the tail: a cut search may answer up to this long after the budget.
  Only applies at `section_concurrency/0` above 1.
  """
  @spec cut_grace() :: non_neg_integer()
  def cut_grace, do: cfg(:cut_grace, 100)

  @doc """
  How many budgeted query embeddings may be in the embedding serving at once,
  node-wide. Default: `batch_size/0`, and never less than 4.

  A search that finds this many still in the serving skips its semantic, block
  and tag legs at once, reported in `global_report/2`, instead of queueing
  behind work a budget may already have given up on. Unbudgeted calls
  (`budget: :infinity`, `hybrid/3`) do not count against it.

  Not the same thing as `batch_size/0`, which is the serving's compiled shape.
  An install that embeds one query at a time wants a batch of 1, and still has
  overlapping searches: a client that sends a query beside its synonyms sends
  several at once. When the batch was also the limit, all but the first of them
  lost their vector legs. Past one batch the embeddings run one after another,
  so keep `embed_slots / batch_size × one inference` well inside half of
  `query_budget/0`, which is all the time an embedding gets.
  """
  @spec embed_slots() :: pos_integer()
  def embed_slots, do: cfg(:embed_slots, max(batch_size(), 4))

  @doc """
  How many budgeted rerank calls may be in the reranker at once, node-wide.
  Default 4.

  A rerank the budget stops waiting for is not cancelled: the call stays in
  the serving's queue and the model runs it. So under load, a budget alone
  turns slow reranks into abandoned ones, and the abandoned ones take the CPU
  the next searches need. A section that finds this many reranks still in
  the serving skips its rerank — fused order, reported as `:rerank` in
  `global_report/2` — instead of queueing behind them. Unbudgeted calls
  (`budget: :infinity`, `hybrid/3`) do not count against it.
  """
  @spec rerank_slots() :: pos_integer()
  def rerank_slots, do: cfg(:rerank_slots, 4)

  @doc """
  Instruction prefixes some retrieval models expect, prepended before
  embedding. Asymmetric models (e.g. multilingual-e5) need `query: ` on the
  query and `passage: ` on the document; bge query instructions go here too.
  Both default to `""` (no prefix), preserving the bge-small default.
  """
  @spec query_prefix() :: String.t()
  def query_prefix, do: cfg(:query_prefix, "")

  @spec document_prefix() :: String.t()
  def document_prefix, do: cfg(:document_prefix, "")

  @doc """
  Embed a **search query** — applies `query_prefix/0` before the adapter. Use
  this for the query side of semantic search; `embed_document/1` for content.
  """
  @spec embed_query(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed_query(text) when is_binary(text), do: embed(query_prefix() <> text)

  @doc "Embed a **document** (content) — applies `document_prefix/0` before the adapter."
  @spec embed_document(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed_document(text) when is_binary(text), do: embed(document_prefix() <> text)

  @doc """
  Embed a single string into a list of floats via the active adapter (no
  instruction prefix). Prefer `embed_query/1` / `embed_document/1` on the
  search and indexing paths so instruction-tuned models work correctly.
  """
  @spec embed(String.t()) :: {:ok, [float()]} | {:error, term()}
  def embed(text) when is_binary(text), do: embedder().embed(text)

  @doc """
  Whether reranking is enabled on **every** search surface — the public
  `/search` page, the editor palette, `GET /api/search` and `/api/ask` alike.

  This is `global/2`'s default for its `:rerank` option, and one of the two
  switches that load the reranker model at boot. The other is
  `KilnCMS.Ask.rerank?/0`, which turns the same reranker on for the ask path
  alone: reranking is CPU inference over every candidate of every section on
  every query, which a modest host cannot afford on its search box but can on
  a bounded, per-question `/api/ask` call.
  """
  @spec rerank?() :: boolean()
  def rerank?, do: cfg(:rerank, false)

  @doc "The configured reranker adapter module."
  @spec reranker() :: module()
  def reranker, do: cfg(:reranker, KilnCMS.Search.Reranker.Bumblebee)

  @doc "Hugging Face model id used for reranking."
  @spec rerank_model() :: String.t()
  def rerank_model, do: cfg(:rerank_model, "BAAI/bge-reranker-base")

  @doc """
  Compiled batch size of the reranker serving (`KilnCMS.Search.RerankerServing`),
  the reranker's counterpart of `batch_size/0`. Default 8.

  A rerank call is (query, document) pairs, and `Nx.Serving` pads a partial
  batch up to this size, so the batch is the floor on what one call costs:
  six candidates at batch 8 pay for eight. Measured on an M5 laptop CPU (torch,
  6 threads, #1938), eight `bge-reranker-base` pairs take 170 ms at 128
  tokens, 313 ms at 256 and 652 ms at 512, and a smaller model is several
  times cheaper again (`ms-marco-MiniLM-L6`: 31 / 61 / 132 ms) — read the
  licence note in docs/rag.md before choosing one.
  """
  @spec rerank_batch_size() :: pos_integer()
  def rerank_batch_size, do: cfg(:rerank_batch_size, 8)

  @doc """
  Compiled sequence length of the reranker serving — the window a (query,
  document) pair is padded or truncated to — the reranker's counterpart of
  `sequence_length/0`, and like it, a **list** compiles one computation per
  length and routes each batch to the smallest that fits (`[128, 256, 512]`).
  Default 512, `bge-reranker-base`'s full window.

  The pair shares the window: a long document is cut where the query plus
  the document reach it, by the tokenizer. `rerank_text_limit/0` caps the
  characters handed over before that, so a monograph's whole `search_text`
  never travels to the serving to be thrown away there.
  """
  @spec rerank_sequence_length() :: pos_integer() | [pos_integer()]
  def rerank_sequence_length, do: cfg(:rerank_sequence_length, 512)

  @doc """
  The most characters of a document the reranker is handed: eight per token
  of the longest `rerank_sequence_length/0` (4096 at 512).

  The tokenizer truncates at the window anyway; this only stops a long
  document's text from being copied into the serving's input to be cut
  there. Eight characters a token is generous — English runs nearer four or
  five — so the cap binds before the window only on text with unusually
  long tokens, and never cuts what the model would have read in ordinary
  prose.
  """
  @spec rerank_text_limit() :: pos_integer()
  def rerank_text_limit, do: 8 * Enum.max(List.wrap(rerank_sequence_length()))

  @doc """
  How the reranker's order combines with the fused one (#1938): `:replace`
  (the default — the reranker's order and its 0–1 score outright) or
  `{:rrf, k}` (Reciprocal Rank Fusion of the fused rank and the rerank rank).
  See `KilnCMS.Search.RerankOrder` for both, and for what score a blended hit
  carries. `hybrid/3`'s `:rerank_mode` option overrides it per call;
  `SEARCH_RERANK_MODE` (`replace`, `rrf` or `rrf:<k>`) sets it in a release.
  `KilnCMS.Ask` has its own (`KilnCMS.Ask.rerank_mode/0`).
  """
  @spec rerank_mode() :: KilnCMS.Search.RerankOrder.mode()
  def rerank_mode, do: cfg(:rerank_mode, :replace)

  @doc """
  Parses a rerank mode as an operator writes it — `"replace"`, `"rrf"`
  (k = 60, the constant fusion uses, and the one #1937 preregistered) or `"rrf:<k>"` with `k` a positive
  integer up to 10000 — trimmed and case-insensitive. `:error` for anything
  else: the caller (`config/runtime/prod/ai.exs`) keeps the configured mode
  and reports the value, the `KilnCMS.Config.Env` contract. A whitelist, never
  an atom minted from the input.

      iex> KilnCMS.Search.parse_rerank_mode(" RRF:30 ")
      {:ok, {:rrf, 30}}

      iex> KilnCMS.Search.parse_rerank_mode("rrf")
      {:ok, {:rrf, 60}}

      iex> KilnCMS.Search.parse_rerank_mode("blend")
      :error
  """
  @spec parse_rerank_mode(String.t()) :: {:ok, KilnCMS.Search.RerankOrder.mode()} | :error
  def parse_rerank_mode(raw) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "replace" ->
        {:ok, :replace}

      # A literal, not `@rrf_k`: that attribute is defined further down, with
      # fusion, and reads as nil up here.
      "rrf" ->
        {:ok, {:rrf, 60}}

      "rrf:" <> k ->
        case Integer.parse(k) do
          {k, ""} when k > 0 and k <= 10_000 -> {:ok, {:rrf, k}}
          _other -> :error
        end

      _other ->
        :error
    end
  end

  @doc """
  Whether `hybrid/3` runs the block leg — the semantic leg at block grain.

  A document's embedding is computed over its whole `search_text`, of which
  the model reads the first ~512 tokens: a long monograph's vector describes
  its opening section and nothing after it, so a paraphrase or a question
  about a section deep in the body embeds far from it. The per-block
  embeddings the fire pipeline already writes (`KilnCMS.Search.BlockIndexer`,
  Kiln v2 decision D16) describe each section on its own; this leg ranks
  documents by their nearest block, so the section the query is about can
  vouch for the document whatever its opening says. On by default wherever
  semantic search is on, because the rows are already there; one extra
  indexed nearest-neighbor query per content type per search is the cost.
  `block_leg: false` switches it off. Block rows exist for **fired**
  (published) documents only, so a draft is reached by the other legs alone.
  """
  @spec block_leg?() :: boolean()
  def block_leg?, do: semantic?() and cfg(:block_leg, true)

  @doc """
  Whether long documents are embedded in chunks (#1940) — `chunk_long_documents`,
  off by default; `SEARCH_CHUNK_LONG_DOCUMENTS` overrides it at runtime in a
  release.

  A document's own vector sees the first window of its `search_text` (512
  tokens) and nothing after it, and a record with no blocks — all of its
  text in custom fields — has no block vectors to make up for that. With
  this on, `KilnCMS.Search.EmbeddingWorker` also embeds the text past the
  window as overlapping windows of its own (`KilnCMS.Search.Chunker`, stored
  as `KilnCMS.Search.DocumentChunkEmbedding`), and the block leg of
  `hybrid/3` reaches a document through its nearest chunk as well as its
  nearest block — so the relevance floor judges it by the nearest of its
  head, block and chunk distances.

  The cost is inference: one more embedding per window past the first on
  every re-embed of a long record, roughly 2× the embedding work for a corpus
  whose long records run to two or three windows. Off, nothing is written and
  no stored vector changes. Turning it on affects records as they are next
  embedded; run `mix kiln.embed_all` to backfill the rest — see
  `docs/semantic-search-plan.md`, "Long documents".
  """
  @spec chunk_long_documents?() :: boolean()
  def chunk_long_documents?, do: semantic?() and cfg(:chunk_long_documents, false) == true

  @doc """
  How many tokens consecutive chunks (and the first chunk and the document's
  own window) share — `chunk_overlap`, default 64. A sentence cut by a window
  boundary is then whole in one of the two. Counted the way
  `KilnCMS.Search.Chunker` counts tokens, which is an estimate.
  """
  @spec chunk_overlap() :: non_neg_integer()
  def chunk_overlap, do: cfg(:chunk_overlap, 64)

  @doc """
  The most chunks one document gets — `chunk_max_per_document`, default 8,
  which with the default window covers roughly the next 2,000 words past the
  first window. Text beyond the cap stays unembedded, as all of it was before
  #1940; the cap is what bounds a single huge record's inference.
  """
  @spec chunk_max_per_document() :: non_neg_integer()
  def chunk_max_per_document, do: cfg(:chunk_max_per_document, 8)

  @doc """
  The window, in tokens, a chunk is sized to: the largest compiled
  `sequence_length/0`, since an input longer than that is what the serving
  truncates.
  """
  @spec chunk_window_tokens() :: pos_integer()
  def chunk_window_tokens do
    case sequence_length() do
      lengths when is_list(lengths) -> Enum.max(lengths)
      length -> length
    end
  end

  @doc """
  Whether `hybrid/3` runs the tag leg: documents carrying a tag whose name
  embeds within `tag_leg_threshold/0` of the query.

  A tag is an editor's statement of what a document is *about*, so a query
  near a tag's name — "immune support" near a tag named "immunity" — is
  corroborated by every document carrying it, whatever their prose. The
  tag-name vectors are the ones `KilnCMS.Search.TagEmbedding` holds (written
  on tag create and rename, and by `mix kiln.embed_all`); at most
  `tag_leg_limit/0` tags per query, each contributing its documents, at half
  the semantic weight — a topic match, not an entity match. On wherever
  semantic search is on; `tag_leg: false` switches it off.
  """
  @spec tag_leg?() :: boolean()
  def tag_leg?, do: semantic?() and cfg(:tag_leg, true)

  @doc """
  Cosine-distance ceiling for a tag to count as named by the query — the tag
  leg's floor. Defaults to `suggest_tags_threshold/0`: the same model, the
  same tag-name vectors, and the same measured band between "a tag a human
  would tick" and one they would not.
  """
  @spec tag_leg_threshold() :: float()
  def tag_leg_threshold, do: cfg(:tag_leg_threshold, suggest_tags_threshold())

  @doc "At most this many tags feed the tag leg per query (nearest first). Default 5."
  @spec tag_leg_limit() :: pos_integer()
  def tag_leg_limit, do: cfg(:tag_leg_limit, 5)

  @doc """
  Maximum cosine distance a semantic hit may have and still count as a match,
  or `nil` (the default) for no floor.

  Nearest-neighbor search always returns neighbors. Without a floor the
  semantic leg answers *every* query with its full candidate set, however
  unrelated — a search for gibberish comes back as confident-looking as a real
  one, and because `hybrid/3` fuses that leg in, "no results" becomes
  unreachable. The floor is what lets a semantic search legitimately return
  nothing (#871).

  ## Where it applies

  `hybrid/3` — and so `global/2`, the search page, `/api/search` and
  `/api/ask` — applies it **after fusion, to the hits of the judged legs**:
  a record that only judged legs returned is dropped when its nearest
  distance exceeds the floor, while a record any other leg also found is
  kept whatever its distance. The judged legs are `semantic_floor_legs/0`;
  by default the semantic legs alone (document, block, tag), so a record
  any lexical leg (keyword, its any-term relaxation, title, alias or fuzzy)
  also found needs no distance alibi. A deployment whose junk arrives
  through the any-term relaxation can put `:keyword_any` (and `:fuzzy`)
  under the floor too; the full keyword match, the title and the alias legs
  always vouch. The per-type semantic actions
  (`:search_semantic` / `:search_semantic_published`, the `semantic-search`
  JSON:API routes) have no fusion to leave it to, so they filter the leg
  themselves — with what the title and alias legs give hybrid search: a row
  the query names is kept whatever its distance, and ranks first
  (`KilnCMS.CMS.Content`). A row vouched only by the keyword, any-term or
  fuzzy legs is still floored there.

  The distinction matters because a short query naming a record embeds far
  from that record's long prose. Filtering the leg *before* fusion made the
  floor the judge of every row, including the rows the keyword leg was about
  to vouch for: on an entity-heavy corpus, "pad thai tom yum" kept two
  marginal neighbors and dropped both named records, so the leg fed fusion
  noise and withheld the answers (the 2026-09-04 search-ranking report, D2).
  A junk query still returns nothing — with no lexical hit every fused hit is
  semantic-only, and every one of them is over the floor.

  "No lexical hit" is the catch on a corpus of long prose: a several-word
  junk query shares one ordinary word with dozens of documents, and the
  any-term relaxation returns every one of them, unjudged. Measured on a
  production deployment (#1936), that leg was how most junk queries came
  back non-empty, and no floor value within the v1.1.0 rule could fix it —
  the semantic-only hits it governs overlapped the junk band. That is what
  `semantic_floor_legs/0` is for, with `keyword_any_idf_coverage/0` as an
  opt-in variant to measure alongside it.

  ## Measuring it

  pgvector's `<=>` yields cosine distance in `[0, 2]`: `0` identical, `1`
  orthogonal (no relationship), `2` opposed. The useful cutoff is **model and
  corpus specific** — instruction-tuned embedders like bge sit in a narrow,
  high baseline band, so a value that filters well for one model can silently
  discard everything under another, and a value measured on a sample drifts
  as the corpus grows around it. That is why this defaults to `nil` rather
  than a guess. Measure your own:

      mix kiln.search.measure_floor golden.json

  takes the same golden set `mix kiln.search.eval` scores (`KilnCMS.Search.Eval`
  — rows of `query`, `expected` slugs, `class`, and optionally `type` and
  `locale`; a `junk` row expects nothing) and reports each expected record's
  distance against its nearest competitor, each junk query's nearest
  neighbor, and the cutoff between the two bands, per class
  (`Mix.Tasks.Kiln.Search.MeasureFloor`; the numbers behind it are
  `semantic_neighbors/3`, which runs the same leg hybrid search does).
  Re-run it when the corpus has grown or the embedder changes, then set the
  value between the bands:

      config :kiln_cms, KilnCMS.Search, semantic_max_distance: 0.55

  The two surfaces want slightly different edges. Hybrid search never floors
  a corroborated hit, so for it the number to set is where the junk band
  starts; the per-type semantic actions exempt only a title match, so a
  record the query reaches by its prose alone is returned there only if the
  floor sits at or beyond its distance. The task prints both edges,
  labelled.

  `SEARCH_SEMANTIC_MAX_DISTANCE` overrides it at boot
  (`config/runtime/prod/search.exs`), so a retune — or a model-swap window,
  which runs the floor at `0.0` while the corpus re-embeds into the new
  model's space and every distance between the two spaces is meaningless —
  is a restart rather than a deploy each way. `0.0` is a legal value: it
  drops every judged hit with any distance at all. During such a window keep
  `:keyword_any` out of `semantic_floor_legs/0`, or every any-term hit with a
  stale vector goes too.

  A non-numeric value **raises** on first use rather than being ignored.
  Erlang orders `number < atom < bitstring`, so a string or atom here — a
  `System.get_env/1` wired in without `String.to_float/1`, or `:none` for
  "off" — would compare as greater than every distance and quietly admit
  everything, reopening #871 on every hybrid surface while the per-type
  actions, which cast the value in SQL, kept working. `nil` is the one
  spelling of "no floor".
  """
  @spec semantic_max_distance() :: float() | nil
  def semantic_max_distance do
    case cfg(:semantic_max_distance, nil) do
      nil ->
        nil

      value when is_number(value) ->
        value

      other ->
        raise ArgumentError,
              "config :kiln_cms, KilnCMS.Search, semantic_max_distance: must be a number " <>
                "or nil, got #{inspect(other)}. A non-number would compare as greater than " <>
                "every cosine distance and quietly floor nothing."
    end
  end

  # The legs the floor always judges — the same embedder's distance at three
  # grains — and the two it may be told to judge as well. `semantic_floor_legs/0`
  # accepts nothing outside the union; `@floor_vouching_legs` are named in its
  # error because they are the likeliest mistake.
  @floor_semantic_legs [:semantic, :block, :tag]
  @floor_optional_legs [:keyword_any, :fuzzy]
  @floor_vouching_legs [:keyword, :han, :title, :alias, :compound]

  @doc """
  The legs whose hits the relevance floor judges (#1936). A fused hit is
  floored only when **every** leg that returned it is in this list and its
  nearest distance exceeds `semantic_max_distance/0`; one leg outside the list
  vouches for it, whatever its distance.

  Defaults to `[:semantic, :block, :tag]`, the v1.1.0 rule: only a hit the
  semantic legs alone returned is judged.

  The list must contain those three — a floor that stopped judging
  semantic-only hits would reopen #871, and the way to have no floor is
  `semantic_max_distance: nil` — and may add:

    * `:keyword_any`, the any-term (OR) relaxation of the keyword leg. On a
      corpus of long, prose-heavy documents it is where junk comes from: a
      several-word query shares one ordinary word, or a prefix of its last
      word, with dozens of documents, `:search_any` admits every one, and the
      v1.1.0 floor never looks at them. Listing it puts those hits under the
      floor too. Read "Long documents" below before you do.
    * `:fuzzy`, the trigram title leg, which runs only when the full match
      came up short. It is a typo guess rather than a match: "databse" is
      near "Database Guide", and also near every title sharing a few
      trigrams with the junk. Listing it judges those guesses by distance
      too. A fuzzy hit on a record with no embedding yet is kept (below).

  `:keyword`, `:han`, `:title`, `:alias` and `:compound` cannot be listed,
  and listing one **raises**, as does any leg `hybrid/3` does not have. Each
  is a lexical claim strong enough to stand without a distance alibi — every
  query term matched (`:han` is that claim for Han text), or the query
  naming the record — and those are exactly the hits a short query embeds
  far from: judging them would bring back the defect the
  floor's post-fusion placement fixed (see `semantic_max_distance/0`).

  ## How a lexical hit is judged

  By the nearest distance it has: its document's distance (loaded for it if
  the semantic leg did not return it), its nearest block's or chunk's (every
  block and chunk of the hits themselves, read by id, so none is lost to the
  approximate index walk), and its tag's when the tag leg found it. A hit
  whose record has no embedding — not yet embedded, or the query could not be
  embedded at all — is **kept**: a lexical match with nothing to judge it by
  is still a match, whereas the v1.1.0 rule floors a semantic-only hit with
  no distance because that can only be a misconfigured resource.

  ## Long documents

  A document's vector covers only the first ~512 tokens of its text. A query
  that matches only a late passage is therefore judged by a vector that never
  saw that passage, and a real hit can be floored. Before listing
  `:keyword_any`, either turn on chunked document vectors (#1940,
  `chunk_long_documents`), so the late passage has a vector the floor can
  find, or accept that blind spot. The measurement that motivated this knob
  put half of a 100-document late-passage probe beyond the floor it chose.

  `SEARCH_SEMANTIC_FLOOR_LEGS` (comma-separated) overrides it at boot —
  `config/runtime/prod/search.exs`.
  """
  @spec semantic_floor_legs() :: [leg()]
  def semantic_floor_legs do
    legs = cfg(:semantic_floor_legs, @floor_semantic_legs)
    allowed = @floor_semantic_legs ++ @floor_optional_legs

    cond do
      not is_list(legs) ->
        raise_floor_legs(legs, "must be a list of legs")

      Enum.any?(legs, &(&1 in @floor_vouching_legs)) ->
        raise_floor_legs(
          legs,
          "cannot list #{inspect(Enum.filter(legs, &(&1 in @floor_vouching_legs)))}: those legs " <>
            "vouch for a hit (every term matched, or the query names the record), and judging " <>
            "them by distance floors the records a short query names"
        )

      not Enum.all?(legs, &(&1 in allowed)) ->
        raise_floor_legs(
          legs,
          "unknown leg(s) #{inspect(Enum.reject(legs, &(&1 in allowed)))}; the floor can " <>
            "judge #{inspect(allowed)}"
        )

      not Enum.all?(@floor_semantic_legs, &(&1 in legs)) ->
        raise_floor_legs(
          legs,
          "must include #{inspect(@floor_semantic_legs)}: a floor that stops judging " <>
            "semantic-only hits answers every query again (#871). Set " <>
            "semantic_max_distance: nil for no floor"
        )

      true ->
        legs
    end
  end

  defp raise_floor_legs(legs, why) do
    raise ArgumentError,
          "config :kiln_cms, KilnCMS.Search, semantic_floor_legs: #{why}, got #{inspect(legs)}."
  end

  @doc """
  The **IDF-coverage** variant of the `:keyword_any` floor, or `nil` (the
  default) for off — the variant preregistered on #1936 for a replica
  measurement, shipped opt-in so a deployment can measure it rather than
  adopted as a rule.

  A number `x` in `(0, 1]` turns it on. It acts only while `:keyword_any` is
  in `semantic_floor_legs/0`, and only on a judged hit `:keyword_any` returned
  that the floor would drop: that hit is **kept** when the query lexemes it
  matches carry at least `x` of the query's IDF mass. The preregistration's
  grid is `0.5`, `0.6` and `0.7`; a larger `x` keeps fewer hits.

  The definition — all of it part of the variant, so a measurement of it is a
  measurement of exactly this:

    * **Lexemes** are the query's, parsed the way the keyword legs parse it:
      `plainto_tsquery(kiln_regconfig(locale), query)` — the real
      `to_tsvector` parse, Han and hyphen handling included, with no extra
      splitting — each counted once.
    * **The last lexeme matches as a prefix** (`'x':*`), as in `:search_any`.
    * **IDF** is per section — one content type, in the query's locale — over
      its **published** documents' `search_vector`, as the caller can read
      them: `idf = ln(1 + (N - df + 0.5) / (df + 0.5))`, the smoothed
      (BM25/Lucene) form, where `N` is the published count and `df` the
      published documents matching the lexeme. It is positive for every `df`,
      so a lexeme every document carries weighs almost nothing rather than
      negatively, and one no document carries weighs most — a query whose
      distinctive word matches nothing leaves every hit with low coverage.
    * **Coverage** is the matched lexemes' IDF over all of the query's.

  Computed only when it can change an answer — the variant on, and a
  `:keyword_any` hit beyond the floor — in two queries per section: one
  aggregate for `N` and every `df`, one read of the hits' matches. Both run
  through the content resource's own read under the caller's read options,
  so tenancy and policies scope them exactly as they scope the keyword legs:
  a count never spans another organisation, or rows the caller cannot read.

  `SEARCH_KEYWORD_ANY_IDF_COVERAGE` overrides it at boot. A value outside
  `(0, 1]` raises here.
  """
  @spec keyword_any_idf_coverage() :: float() | nil
  def keyword_any_idf_coverage do
    case cfg(:keyword_any_idf_coverage, nil) do
      nil ->
        nil

      value when is_number(value) and value > 0 and value <= 1 ->
        value

      other ->
        raise ArgumentError,
              "config :kiln_cms, KilnCMS.Search, keyword_any_idf_coverage: must be nil or a " <>
                "number greater than 0 and at most 1, got #{inspect(other)}."
    end
  end

  @doc """
  The **term-evidence gate** (A6): what separates a typo from junk when no
  score can — `KilnCMS.Search.TermEvidence` judges the query's own words
  against the section's vocabulary. On by default; `false` turns it off.

  A typo and a junk query look alike to every number `hybrid/3` has. Both
  come back with an empty keyword leg, both are answered by the legs that
  always answer — the semantic legs' nearest neighbors, the any-term
  relaxation's one shared word, the trigram guesses — and both score in the
  same band. Measured on a production deployment's held-out set, a cutoff
  that rejected junk rejected every typo with it, in Kiln and in Meilisearch
  alike. Their words are what differ: every word of "gui zi tang" is in the
  corpus or one edit from a record's name, and most words of "taylor swift
  tour dates" are nowhere in it.

  So the gate runs where the floor cannot tell them apart — a section whose
  keyword leg came back **empty** (a keyword hit means every term is in the
  vocabulary, and the gate is never consulted) — and reads, for each term,
  whether the section's vocabulary holds it, whether a record's name holds
  it, and whether a record's name holds a word within `d(len)` edits of it.
  Then:

    * **junk** — fewer than `:min_share` of the terms have any of that
      evidence (fewer than `:min_share_named` when one term is a record's
      name outright). Only the legs that vouch for a hit — `:keyword`,
      `:title`, `:alias` — may answer it; a hit the semantic, block, tag,
      any-term or fuzzy legs alone returned is dropped. With the keyword leg
      empty, that is almost always every hit: the query returns nothing.
    * **typo** — not junk, and some term is near a name without being one.
      The fuzzy leg runs on the corrected query as well ("gui zi tang" →
      "gui zhi tang"), its hits first, still at the fuzzy weight.
    * otherwise nothing changes.

  The settings, as a keyword list (each optional):

    * `:min_share` — default `0.6`: a four-term query needs three terms with
      evidence, a two-term one both.
    * `:min_share_named` — default `0.5`, the bar when a term names a record:
      "ban qwerty" has said which record it is about.
    * `:one_typo_length` — default `2`: terms this long get one edit
      ("xa" → "xia", "zi" → "zhi"). Romanised names are short; a longer
      bound loses exactly the probes the gate exists for.
    * `:two_typo_length` — default `8`: terms this long get two.

  Unlike `semantic_max_distance/0` there is nothing model-specific here to
  measure first — vocabulary membership is read off the corpus at query
  time, which is why this ships on where the floor ships `nil`. What it costs
  is the case the vocabulary cannot see: a query in none of the corpus's
  words that a semantic leg would still have answered well (a synonym-only
  paraphrase, "automobile" for a corpus that says "car"). That query now
  returns nothing where it returned the semantic leg's guess. A site's
  synonym rules (`KilnCMS.Search.Synonyms`) are the remedy that keeps the
  gate: a hit the `:synonym` leg returns vouches for itself under a junk
  verdict, so "automobile → car" answers it. Otherwise turn the gate off, or
  lower `:min_share`, if your users search that way. Measure with
  `mix kiln.search.eval`, whose `junk`, `typo` and `paraphrase` classes are
  the three it moves.

  The cost: nothing when the keyword leg found anything; otherwise one
  `exists` aggregate per section, and one read of up to twenty names when
  the verdict is a typo. Both run through the content resource's read under
  the caller's read options, like `keyword_any_idf_coverage/0`'s.

  Two environment variables override it at boot, each through a key of its
  own so neither drops an overlay's settings
  (`config/runtime/prod/search.exs`): `SEARCH_TERM_GATE` (`false` or `true`,
  as `:term_gate_enabled`) turns it off or on, and
  `SEARCH_TERM_GATE_MIN_SHARE` (as `:term_gate_min_share`) sets `:min_share`
  over whatever else is configured. Anything but `false`, `true` or a
  keyword list of the four settings above **raises** on first use, as does a
  share outside `(0, 1]` or a length below `1`.
  """
  @spec term_gate() :: KilnCMS.Search.TermEvidence.gate() | nil
  def term_gate do
    settings = cfg(:term_gate, true)

    unless is_boolean(settings) or is_list(settings),
      do: raise_term_gate(settings, "must be true, false or a keyword list")

    # `:term_gate_enabled` is `SEARCH_TERM_GATE`'s key: it wins either way.
    case {cfg(:term_gate_enabled, nil), settings} do
      {false, _settings} -> nil
      {nil, false} -> nil
      {_enabled, opts} when is_list(opts) -> term_gate_settings(opts)
      {_enabled, _on} -> term_gate_settings([])
    end
  end

  @term_gate_defaults [
    min_share: 0.6,
    min_share_named: 0.5,
    one_typo_length: 2,
    two_typo_length: 8
  ]

  defp term_gate_settings(opts) do
    unless Keyword.keyword?(opts) and
             Keyword.keys(opts) -- Keyword.keys(@term_gate_defaults) == [],
           do: raise_term_gate(opts, "takes only #{inspect(Keyword.keys(@term_gate_defaults))}")

    gate =
      @term_gate_defaults
      |> Keyword.merge(opts)
      |> Keyword.merge(
        List.wrap(if(share = cfg(:term_gate_min_share, nil), do: {:min_share, share}))
      )
      |> Map.new()

    for key <- [:min_share, :min_share_named],
        not (is_number(gate[key]) and gate[key] > 0 and gate[key] <= 1),
        do: raise_term_gate(opts, "#{key} must be a number greater than 0 and at most 1")

    for key <- [:one_typo_length, :two_typo_length],
        not (is_integer(gate[key]) and gate[key] >= 1),
        do: raise_term_gate(opts, "#{key} must be a positive integer")

    gate
  end

  defp raise_term_gate(value, why) do
    raise ArgumentError,
          "config :kiln_cms, KilnCMS.Search, term_gate: #{why}, got #{inspect(value)}."
  end

  @doc """
  The term-evidence verdict `hybrid/3` would act on for `query` over `type`,
  read whatever the keyword leg finds — for measuring the gate
  (`term_gate/0`) on a golden set, or asking why a query came back empty.
  Takes `hybrid/3`'s `:locale` and read options. `nil` when the gate is off.
  """
  @spec term_evidence(atom() | String.t() | module(), String.t(), keyword()) ::
          KilnCMS.Search.TermEvidence.t() | nil
  def term_evidence(type, query, opts \\ []) when is_binary(query) do
    with gate when is_map(gate) <- term_gate() do
      resource = search_resource(type)
      locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()

      assess_terms(
        resource,
        query,
        locale,
        Keyword.take(opts, [:actor, :authorize?, :tenant]),
        gate
      )
    end
  end

  @doc """
  Cosine-distance ceiling on a tag suggestion — see
  `KilnCMS.Search.Related.suggest_tags/2`.

  Unlike `semantic_max_distance/0` this ships a real number rather than `nil`,
  because "no ceiling" is not a neutral choice here: the candidate set is the
  site's whole tag list, so on a site with five tags every tag is always
  suggested, however unrelated (#851). A wrong suggestion in a ranked list of
  search results costs a scroll; a wrong suggestion in a five-item panel that
  says "consider these" costs the panel its credibility.

  The number is model-specific, which is why it is a knob rather than a
  literal. `0.35` is **measured** against the default `BAAI/bge-small-en-v1.5`
  (#1086) over `KilnCMS.TagSuggestionCorpus` — eight documents, thirty-five
  tags, human labels for which of them a person would actually tick:

  | | cosine distance |
  |---|---|
  | tags a human would tick | 0.2119 – 0.4292 |
  | tags they would not | 0.2828 – 0.5626 |

  The bands **overlap**, and that is the result. No ceiling keeps every wanted
  tag and admits no unwanted one, so this is a choice about which error to make.
  0.35 keeps 21 of 27 wanted and admits 10 of 253 unwanted — about four
  suggestions per document, under `suggest_tags/2`'s `limit: 5`, so the ceiling
  rather than the limit is what decides what an editor sees.

  > #### What this replaced, and why it was wrong {: .warning}
  >
  > The first number came from the model's published behaviour on **sentence
  > pairs** — unrelated around 0.6-0.8 similarity, i.e. 0.2-0.4 distance — and
  > #1086 warned that band might not transfer to a one- or two-word tag label
  > against a whole-document centroid.
  >
  > It does not. Measured, an unrelated tag sits at 0.35 and up, and a wanted
  > one can sit at 0.43. Reasoning from the sentence-pair band produced `0.25`,
  > which keeps **3 of 27** wanted tags: the panel is empty for most documents,
  > which reads to an editor exactly like a broken feature.

  Measure your own with
  `KilnCMS.Search.Related.suggest_tags(record, threshold: 2.0)` — the ceiling of
  cosine distance, so nothing is filtered — which restores the pre-#851
  behaviour, and read the distances off the result. For a whole corpus at once,
  `test/kiln_cms/search/tag_suggestion_calibration_test.exs` carries the harness
  behind `--include calibration`.
  """
  @spec suggest_tags_threshold() :: float()
  def suggest_tags_threshold, do: cfg(:suggest_tags_threshold, 0.35)

  @doc """
  Cosine-distance ceiling on a near-duplicate — see
  `KilnCMS.Search.Related.near_duplicates/2`.

  Measured on the same corpus as `suggest_tags_threshold/0` (#1086), on the axis
  this one actually compares — document centroid against document centroid,
  which behaves nothing like a tag label against a centroid:

  | | cosine distance |
  |---|---|
  | the same document | 0.0000 |
  | a reworded copy of it | 0.0376 |
  | another document on the same subject | 0.1938 – 0.2097 |
  | an unrelated document | 0.3690 |

  `0.1` sits in the gap with room on both sides, which is what this feature
  needs it to do: "this is the same article rewritten" is a duplicate an editor
  wants flagged, "this is another article about sourdough" is not.

  A knob rather than the literal it used to be, for the reason its sibling is
  one: the number is a property of the model, and an operator who changes the
  model had no way to change this.
  """
  @spec near_duplicate_threshold() :: float()
  def near_duplicate_threshold, do: cfg(:near_duplicate_threshold, 0.1)

  @doc """
  Cosine-distance ceiling on two **tag names** being near-duplicates — the
  taxonomy-health check in `KilnCMS.Organize.Health` (#1596): "colour" and
  "color", "tutorial" and "tutorials".

  A third axis, measured on its own: a label against a label, which behaves
  like neither `suggest_tags_threshold/0` (a label against a document) nor
  `near_duplicate_threshold/0` (a document against a document). Measured
  2026-10-06 against the default `BAAI/bge-small-en-v1.5` over
  `KilnCMS.TermDuplicateCorpus` — 20 pairs a person would merge, 15 related but
  distinct pairs, 10 unrelated:

  | | cosine distance |
  |---|---|
  | the same term (spelling, plural, case, hyphenation, abbreviation) | 0.0000 – 0.2679 |
  | related but distinct terms ("tea" / "coffee", "frontend" / "backend") | 0.0893 – 0.3951 |
  | unrelated terms | 0.3917 – 0.5200 |

  The first two bands **overlap**, as the tag-suggestion ones do, so this is a
  choice of error. `0.08` keeps 11 of the 20 duplicates — every spelling,
  plural, case and hyphenation variant — and admits **none** of the 15 related
  pairs. What it misses are the abbreviations ("JS", "ML", "UX" at 0.13-0.27),
  which sit among the related-but-distinct pairs and cannot be told apart from
  them by distance alone. A health report that calls "recipes" and "cooking"
  the same tag (0.0893) is one an editor stops reading; one that misses "JS"
  is merely incomplete.
  """
  @spec near_duplicate_term_threshold() :: float()
  def near_duplicate_term_threshold, do: cfg(:near_duplicate_term_threshold, 0.08)

  @doc """
  Rate-limit budget for computing an embedding on demand — see
  `KilnCMS.LLM.Budget` and `KilnCMS.Search.Related`'s `centroid/2` fallback,
  which costs one model inference **per block** for a document that has no
  stored vector (#852), plus `suggest_tags/2`'s one inference per taxonomy tag
  not already in `KilnCMS.Search.VectorCache` (#1076).

  Sized well above `KilnCMS.Seo.draft/2`'s default per-user scale (20 calls a
  minute): a single local embedding is far cheaper than an LLM completion,
  and `suggest_tags/2` alone can spend one unit per untagged tag in the
  site's taxonomy in a single call.
  Like the SEO budget, this counts **calls that actually reach the model** —
  `VectorCache` hits are free and are not charged — not the token/compute
  volume behind each one.
  """
  @spec embedding_per_user_limit() :: {pos_integer(), pos_integer()}
  def embedding_per_user_limit, do: cfg(:embedding_per_user_limit, {60, :timer.minutes(1)})

  @doc "The org-wide half of `embedding_per_user_limit/0` — see there."
  @spec embedding_per_org_limit() :: {pos_integer(), pos_integer()}
  def embedding_per_org_limit, do: cfg(:embedding_per_org_limit, {600, :timer.hours(1)})

  @doc """
  The share of `embedding_per_org_limit/0` an unattended caller — the
  `flag_duplicates` / `suggest_tags` automation reactions — may spend before
  they stop, reserving the remainder for an editor's own panel. Mirrors
  `KilnCMS.Seo.unattended_share/0`, the #943 precedent this follows: see
  `KilnCMS.LLM.Budget` for the mechanism. `0.0` keeps these reactions off this
  budget entirely; `1.0` lets them spend the whole org allowance.
  """
  @spec embedding_unattended_share() :: float()
  def embedding_unattended_share, do: cfg(:embedding_unattended_share, 0.5)

  @doc """
  `KilnCMS.LLM.Budget` limits for the `"search_embedding"` feature, shared by
  every caller that computes an embedding on demand
  (`KilnCMS.Search.Related`, `KilnCMS.Search.BlockSearch`) — one assembly
  point so the two buckets and the unattended reserve share stay in sync
  across callers (#1076).

  `units` is the number of inferences the call will actually perform if the
  check passes — 1 for a single query or tag embedding, or an uncached
  block/tag count for a batch — so the budget is charged for real inference
  volume, not once per call regardless of how much work the call does.
  """
  @spec embedding_budget_limits(boolean(), pos_integer()) :: keyword()
  def embedding_budget_limits(unattended?, units \\ 1) do
    [
      per_user: embedding_per_user_limit(),
      per_org: embedding_per_org_limit(),
      unattended?: unattended?,
      unattended_share: embedding_unattended_share(),
      units: units
    ]
  end

  @doc """
  The embedding units a `"search_embedding"` charge could still spend now for
  this org and caller without being refused — `KilnCMS.LLM.Budget.remaining/4`
  over `embedding_budget_limits/2`. A bulk caller sizes its next batch to this
  rather than discovering the window with a refused (and still counted)
  charge (#1596).
  """
  @spec embedding_remaining(term(), term(), boolean()) :: non_neg_integer() | :infinity
  def embedding_remaining(org_id, user_id, unattended?) do
    KilnCMS.LLM.Budget.remaining(
      "search_embedding",
      org_id,
      user_id,
      embedding_budget_limits(unattended?)
    )
  end

  @doc """
  Nx `defn_options` for the local Bumblebee servings. Uses the EXLA compiler when
  the `:exla` dependency is compiled in (dev/test); otherwise returns `[]` so the
  servings fall back to Nx's default backend instead of crashing on a missing
  `EXLA` module. EXLA is required for acceptable embedding/rerank performance —
  restore it in prod (off-box image build) before enabling semantic search.
  """
  @spec defn_options() :: keyword()
  def defn_options do
    if Code.ensure_loaded?(EXLA), do: [compiler: EXLA], else: []
  end

  # `Ash.Query.filter/2` is a macro — for `semantic_neighbors/3`.
  require Ash.Expr
  require Ash.Query

  # What a leg reads: the id, which is all fusion keys on. Calculations a leg
  # loads (the semantic leg's distance) and the ones it sorts by are computed
  # in its SQL regardless; the rest of the row is read once, for the hits
  # fusion keeps — see `hydrate/4`.
  @leg_select [:id]

  # Top-N taken from each leg before fusion, and the RRF rank constant (the
  # standard k=60 dampens the contribution of low-ranked results).
  @hybrid_candidates 50
  @rrf_k 60

  # Ceiling on a single `global/2` section where the budget does not reach:
  # the fusion round, and a sweep run with `budget: :infinity`. Generous — it
  # exists to stop one wedged query hanging the request forever, not to bound
  # normal latency, and a timeout takes the whole call down rather than
  # silently dropping a section. Normal latency is `query_budget/0`'s.
  @section_timeout :timer.seconds(30)

  # The typo-tolerance fallback: when the keyword leg finds fewer hits than
  # this, a trigram leg joins the fusion — at reduced weight, so fuzzy
  # near-misses never outrank real keyword/semantic matches.
  @fuzzy_fallback_threshold 3
  @fuzzy_weight 0.5

  # The entity leg: records whose title the query contains — stemmed, at word
  # boundaries (`:search_title`). It runs on every query, and it outweighs the
  # keyword and semantic legs *together* (1.0 + 1.0), so a record the query
  # names by title outranks one that merely led both other legs — the
  # 2026-09-04 search-ranking report's P2: "a query that contains a record's
  # title verbatim should surface that record, full stop". At k = 60 the
  # margin holds down to title rank ~30, which no query reaches (a query
  # names a handful of titles at most). The named record still collects its
  # keyword and semantic contributions on top, so a single-entity query's
  # rank 1 is untouched — this leg changes which records *enter* fusion, and
  # only for the multi-entity queries `plainto_tsquery`'s AND fails closed on.
  @title_weight 3.0

  # The any-term fallback, the same shape: the keyword leg is an AND of every
  # lexeme (`plainto_tsquery`), which fails CLOSED on a query that names two
  # records — "pad thai tom yum" matches neither Pad Thai nor Tom Yum,
  # since no document contains all four words — and on a question form,
  # which ANDs eight lexemes and matches nothing at all. When the AND leg
  # finds fewer hits than this, `:search_any` (the same lexemes ORed, ranked
  # by how many of them a row matches) joins the fusion at reduced weight,
  # so a partial match never outranks a full one. A one-word query is never
  # relaxed: OR and AND are the same query there, and the leg would only
  # re-count the AND hits.
  @relaxed_fallback_threshold 3
  @relaxed_weight 0.5

  # The Han leg (`:search_han`, A8): the query's Han text as character
  # bigrams against the bigrams stored in `search_vector`
  # (`KilnCMS.Search.HanGrams`). It is the keyword leg for text Postgres
  # cannot segment — "every query term matched", read at the grain Chinese
  # is written in — so it carries the keyword leg's weight. Runs only for a
  # query that holds a Han ideograph; for any other it would match nothing.
  @han_weight 1.0

  # The block leg is the semantic leg at block grain — same embedder, same
  # distance, one more view of the document — so it carries the semantic
  # leg's weight: a document reached both by its whole and by a section is
  # corroborated the way a keyword-and-semantic hit is. Blocks outnumber
  # documents, so the leg reads a multiple of the candidate count in blocks
  # and keeps each document once, at its nearest block.
  @block_weight 1.0
  @block_candidates 4 * @hybrid_candidates

  # The tag leg says "this document is about the query's topic", which is
  # weaker evidence than "this document's text is near the query" — a tag
  # named "herbs" is near many queries — so it carries the fuzzy leg's
  # weight: enough to lift a tagged document among near-ties, never enough
  # to outrank a lexical or semantic hit on its own.
  @tag_weight 0.5

  # A site's synonyms (A7, `KilnCMS.Search.Synonyms`): each alternate wording
  # of the query runs the legs that read *wording* — keyword, title, alias —
  # at this fraction of the weight its own-wording counterpart carries, so a
  # record found by what the user typed outranks one found only by what a rule
  # said they might have meant, leg for leg. The semantic legs do not re-run:
  # one embedding of the query already carries its meaning, and an embedding
  # per alternate would multiply the dominant cost of a search.
  @synonym_factor 0.5

  # The facet arguments shared by `:search`, `:search_any`, `:search_title`
  # and `:search_semantic`.
  @facet_filters [:category_id, :author_id, :state, :tag_ids]

  # Facet counts scan at most this many top keyword matches per content type —
  # counts are exact for anything smaller and become "counts over the best N"
  # beyond it, keeping the scan bounded on large sites.
  @facet_scan_cap 500

  @doc """
  Hybrid search over any content type: fuse the keyword (`:search`, ts_rank),
  semantic (`:search_semantic`, cosine), block (the nearest per-block
  embedding per document — see `block_leg?/0`), title (`:search_title`,
  records the query names) and alias (`:search_alias`, records the query
  names by a field flagged as a name — `KilnCMS.CMS.NameFields`), Han
  (`:search_han`, a query's Chinese text matched as character bigrams —
  `KilnCMS.Search.HanGrams`; only for a query that holds Han), compound
  (`:search_compound`, records the query names with the words of a name
  spaced or joined differently — `KilnCMS.Search.NameTerms`) and tag
  (documents carrying a tag the query names — see `tag_leg?/0`) result lists
  by Reciprocal Rank Fusion and return the merged records, best first.

  `type` is anything the content registry resolves — `:page`, `:post`, a
  generated type's atom, a dynamic type's name string (searched on the shared
  entry tier) — or a content resource module directly.

  Degrades to keyword-only when semantic search is disabled — the semantic leg
  then returns nothing. The title leg returns every record whose title
  appears in the query (case-insensitive, stemmed, at word boundaries —
  "pad thai tom yum" names both "Pad Thai" and "Tom Yum"), at a weight
  above the other two legs combined: the keyword leg ANDs every query
  lexeme, so a query naming two records matches neither, and this leg is
  how each of them enters fusion. When the keyword leg finds almost nothing,
  two fallback legs join the fusion at reduced weight, so that a partial
  match never outranks a full one. A trigram fuzzy leg (the `:autocomplete`
  machinery — word similarity on titles) rescues typos: "databse" still
  surfaces "Database Guide". An any-term keyword leg (`:search_any` — the
  query's lexemes ORed instead of ANDed, ranked by how many a row matches)
  rescues what the AND fails closed on and no title names: a question form
  whose eight lexemes no document contains together, or a record the query
  names by a word of its title rather than the whole of it. A one-word
  query is never relaxed. Read options (`:actor`, `:authorize?`) pass
  through to every leg, so visibility is respected. `:limit` caps the result
  count (default 20); `:k` overrides the RRF constant; `:load` applies to
  all legs (e.g. the `highlight` snippet calc); `:select` limits the
  attributes read for the returned records (the primary key is always read,
  a field the type does not have is skipped, and omitted, every attribute is
  read — with `rerank: true` the select is widened to what the reranker
  reads, `:title`, `:search_text` and `:excerpt`, so a narrow caller cannot
  starve the model of its text); `rerank: true` reorders the
  fused results with the configured reranker, combining the two orders by
  `:rerank_mode` (default `rerank_mode/0`; see `KilnCMS.Search.RerankOrder`).
  That option is the whole gate:
  the *scope* decision — every surface, ask alone, nowhere — is made by
  `global/2` from `rerank?/0` and `KilnCMS.Ask.rerank?/0`, and a direct
  caller passing `rerank: true` is asking for inference it has checked it can
  afford.

  `:filters` (a map of the search actions' facet arguments — `:category_id`,
  `:author_id`, `:state`, `:tag_ids`) narrows the keyword, any-term,
  semantic and title legs; the fuzzy leg sits out under filters since
  `:autocomplete` can't apply them.

  `:synonyms` is the query's alternate wordings (`KilnCMS.Search.Synonyms`),
  each searched by the keyword, title and alias legs at `@synonym_factor` of
  their weight and fused as the `:synonym` leg. Omitted, they are read from the
  site's rules (`:tenant`); `global/2` reads them once and hands them down,
  and `synonyms: []` searches the user's wording alone.

  `:query_vector` supplies an already-embedded query, skipping the embedding
  the semantic leg would otherwise do. Only worth passing when you are calling
  this repeatedly for one query — `global/2` does, across every content type —
  since embedding dominates the cost of a semantic search. Pass `:unavailable`
  to declare the query unembeddable and skip the semantic leg outright.

  A configured `semantic_max_distance/0` is applied here, after fusion, to
  hits only the judged legs returned — the semantic legs, plus whichever
  of `:keyword_any` and `:fuzzy` `semantic_floor_legs/0` adds. The legs
  themselves run unfloored, so a record any other leg also found keeps its
  semantic contribution whatever its distance — see
  `semantic_max_distance/0` for why.

  Every record comes back carrying the score it was ranked by and the legs
  that returned it — read them with `hit_score/1` and `hit_legs/1`. The list
  itself is plain records, so nothing that reads one changes. `explain:
  true` adds why: each leg's rank, contribution and raw score, and which
  query terms the record matches (`hit_explain/1`). Off by default — it
  costs a query.
  """
  @spec hybrid(atom() | String.t() | module(), String.t(), keyword()) :: [struct()]
  def hybrid(type, query, opts \\ []) when is_binary(query) do
    query = Limits.cut_search(query)
    {hits, _report} = type |> search_resource() |> collect_legs(query, opts) |> fuse_legs(%{})
    hits
  end

  # The legs whose ranks `global/2` takes over the union of its sections
  # (#2175). Each ranks by a number that means the same thing in every
  # table: a cosine distance (`:semantic`, `:block`, `:tag`) or a keyword
  # rank over the same weighted `search_vector` (`:keyword`, `:keyword_any`,
  # `:han`).
  # Every content table fills that column from one shared trigger function,
  # `kiln_search_vector_refresh()` (`KilnCMS.Migrations.add_search_vector/1`),
  # from the same role buckets, so a keyword rank of 0.6 claims the same
  # match in any of them. The exception is a rollout: a row not saved or
  # re-fired since the role weights landed keeps the older title-`A`,
  # `search_text`-`B` vector, which ranks a body match higher, so until the
  # re-fire sweep has run, a section of stale rows can outrank re-weighted
  # ones on body matches.
  #
  # Ranked per section instead, a section holding one record put it at rank
  # 1 in every leg that returned it, whatever its relevance — the lone post
  # that outscored every two-term match of "heat interior". The fuzzy leg
  # ranks by trigram similarity to the title, which compares across tables
  # the same way, so a section's lone trigram guess no longer takes rank 1
  # either. The title, alias and compound legs keep their section ranks: a
  # title, alias or compound hit is a record the query names outright, which
  # is the same claim in any section, and they carry no measure to rank by.
  @global_rank_legs [:keyword, :keyword_any, :han, :semantic, :block, :tag, :fuzzy]

  # How a sweep hears from the legs it runs: the deadline each leg checks
  # before it starts, and `emit`, called with each leg's result the moment it
  # has one — so a section the sweep cuts off at the deadline keeps the legs it
  # finished (`KilnCMS.Search.Budget.run/3`). A direct `hybrid/3` call has neither.
  @unbudgeted %{deadline: :infinity, emit: nil}

  # The order the legs RUN in, which is not the order fusion lists them in
  # (`assemble_legs/2`; that order breaks exact ties). The legs that read the
  # query vector go last, so a sweep that spent its embedding budget has every
  # lexical leg in hand by then. `:fuzzy` reads `:keyword`'s result, so it
  # follows it. `:keyword` is the three legs over `search_vector`,
  # `:keyword`, `:keyword_any` and `:han` — one call reads them.
  # `:compound` and `:synonym` (A7) are lexical too — the query's names
  # rewritten, and each alternate wording through the keyword, title and
  # alias legs — so they run before the vector legs, after the user's own
  # wording.
  @leg_order [:keyword, :title, :alias, :compound, :synonym, :fuzzy, :semantic, :block, :tag]

  # What a leg that never ran contributes.
  @leg_defaults %{
    keyword: {[], [], []},
    fuzzy: {[], nil, nil},
    block: {[], %{}},
    tag: {[], %{}}
  }

  # The first half of `hybrid/3`: every leg's candidates, and what fusion
  # and the floor need, without fusing them. `global/2` collects every
  # content section before it fuses any, so it can hand each one ranks
  # taken over all of them (`global_ranks/1`).
  defp collect_legs(resource, query, opts, sweep \\ @unbudgeted) do
    context = leg_context(resource, query, opts)

    @leg_order
    |> Enum.reduce(%{}, &run_timed_leg(&1, &2, context, sweep))
    |> then(&assemble_legs(context, &1))
  end

  # One leg, unless the sweep's deadline has passed — then it never starts.
  defp run_timed_leg(leg, ran, context, sweep) do
    if Budget.past?(sweep.deadline) do
      ran
    else
      {micros, value} = :timer.tc(fn -> run_named_leg(leg, context, ran) end)
      timed = {value, leg_micros(leg, value, micros)}
      if sweep.emit, do: sweep.emit.(leg, timed)
      Map.put(ran, leg, timed)
    end
  end

  # A leg's own time. The fuzzy step's excludes the term-evidence gate it
  # also ran, which the sweep reports apart, as `:gate` (`leg_timings/1`).
  defp leg_micros(:fuzzy, {_fuzzy, _evidence, gate}, micros) when is_integer(gate),
    do: micros - gate

  defp leg_micros(_leg, _value, micros), do: micros

  # Everything a section's legs read, from its options alone — so the sweep
  # can rebuild it for a section it cut off, and assemble the legs that section
  # sent before it was stopped.
  defp leg_context(resource, query, opts) do
    # `:tenant` scopes the multitenant content legs to the request's org (#336).
    read_opts = Keyword.take(opts, [:actor, :authorize?, :tenant])
    locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()
    filters = opts |> Keyword.get(:filters, %{}) |> Map.take(@facet_filters)

    # One embedding per call, shared by the two semantic legs: a sweep hands
    # its vector down in `opts`; a direct caller gets it embedded here once,
    # rather than once in the semantic leg's prepare and again for the block
    # leg. `:unavailable` (semantic off, or the embedder failed) skips both.
    opts = Keyword.put_new_lazy(opts, :query_vector, fn -> global_query_vector(query) end)

    %{
      resource: resource,
      query: query,
      opts: opts,
      read_opts: read_opts,
      locale: locale,
      filters: filters,
      args: Map.merge(%{query: query, locale: locale}, filters),
      # Whether the legs load the measure they rank by (`ts_rank`, trigram
      # similarity): `global/2` ranks by it across sections, and `explain`
      # reports it. A direct `hybrid/3` call does neither, and skips the
      # per-row cost.
      rank_keys?: Keyword.get(opts, :rank_keys, false) or Keyword.get(opts, :explain, false)
    }
  end

  # The legs fetch ids alone (`@leg_select`). Fusion needs only ids and
  # order, so reading whole rows — or loading calcs — here would pay for up
  # to `@hybrid_candidates` rows *per leg* to keep `limit` of them.
  # `highlight` is a `ts_headline` over the whole document, so that is most
  # of the query's cost thrown away. The calcs a leg does load are the ones
  # its ORDER BY ranks by: the semantic leg's `semantic_distance` (see
  # `semantic_context/1`), and — when `rank_keys?` — the keyword legs'
  # `search_rank` / `search_rank_any`, the Han leg's `han_rank` and the fuzzy
  # leg's `title_similarity`, which a `global/2` sweep ranks across sections.
  # The kept hits are read whole, with `:load`,
  # in one query (`hydrate/4`) — before the reranker, which reads their
  # title and `search_text` (`rerank_text/1`).
  #
  # The keyword, any-term and Han legs read `search_vector`, so they share
  # one containment: a type without the column loses all three, and logs it
  # once.
  defp run_named_leg(:keyword, %{resource: resource} = c, _ran) do
    without_search_vector(resource, @leg_defaults.keyword, fn ->
      keyword_legs(resource, c.query, c.args, c.read_opts, c.rank_keys?)
    end)
  end

  defp run_named_leg(:title, c, _ran), do: run_leg(c.resource, :search_title, c.args, c.read_opts)

  defp run_named_leg(:alias, c, _ran) do
    without_name_lexemes(c.resource, fn ->
      run_leg(c.resource, :search_alias, c.args, c.read_opts)
    end)
  end

  defp run_named_leg(:synonym, c, _ran), do: synonym_legs(c.resource, c.args, c.read_opts, c.opts)

  defp run_named_leg(:compound, c, _ran) do
    without_name_lexemes(c.resource, fn ->
      compound_leg(c.resource, c.query, c.args, c.read_opts, c.opts)
    end)
  end

  # The fuzzy step also takes the term-evidence verdict (`term_gate/0`): both
  # read the keyword leg's result, and the verdict is consulted only when that
  # leg is empty — a keyword hit means every term is in the vocabulary. A
  # step the deadline cut leaves no verdict, so a partial answer is ungated.
  # The step carries the gate's own microseconds as its third element, `nil`
  # when the gate did not run; the verdict and that time arrive with the step
  # or not at all.
  defp run_named_leg(:fuzzy, c, ran) do
    {keyword, _relaxed, _han} = leg_value(ran, :keyword)
    {gate_micros, evidence} = gate_evidence(c, keyword)

    fuzzy =
      if c.filters == %{} and length(keyword) < @fuzzy_fallback_threshold do
        fuzzy_leg(c, evidence)
      else
        []
      end

    {fuzzy, evidence, gate_micros}
  end

  defp run_named_leg(:semantic, c, _ran),
    do: run_leg(c.resource, :search_semantic, c.args, c.read_opts, semantic_context(c.opts))

  defp run_named_leg(:block, c, _ran),
    do: block_leg(c.resource, c.query, c.locale, c.filters, c.read_opts, c.opts)

  defp run_named_leg(:tag, c, _ran),
    do: tag_leg(c.resource, c.locale, c.filters, c.read_opts, c.opts)

  defp leg_value(ran, leg) do
    case ran do
      %{^leg => {value, _micros}} -> value
      _never_ran -> Map.get(@leg_defaults, leg, [])
    end
  end

  # `ran` is `%{leg => {result, microseconds}}` for the legs that finished —
  # all of them, unless the sweep's deadline stopped some. The rest contribute
  # nothing and are listed in `:missing`.
  defp assemble_legs(c, ran) do
    {keyword, relaxed, han} = leg_value(ran, :keyword)
    semantic = leg_value(ran, :semantic)
    {blocks, block_distances} = leg_value(ran, :block)
    {tagged, tag_distances} = leg_value(ran, :tag)
    synonyms = leg_value(ran, :synonym)
    {fuzzy, evidence, _gate_micros} = leg_value(ran, :fuzzy)

    %{
      resource: c.resource,
      query: c.query,
      opts: c.opts,
      read_opts: c.read_opts,
      limit: Keyword.get(c.opts, :limit, 20),
      k: Keyword.get(c.opts, :k, @rrf_k),
      load: Keyword.get(c.opts, :load, []),
      # The term-evidence verdict, `nil` when the gate did not judge.
      evidence: evidence,
      # Order matters only for exact ties (`reciprocal_rank_fusion/3`): a
      # partial keyword match at rank n outranks a trigram guess at rank n.
      legs: [
        {:keyword, keyword, 1.0},
        {:keyword_any, relaxed, @relaxed_weight},
        {:han, han, @han_weight},
        {:semantic, semantic, 1.0},
        {:block, blocks, @block_weight},
        {:title, leg_value(ran, :title), @title_weight},
        {:alias, leg_value(ran, :alias), @title_weight},
        {:compound, leg_value(ran, :compound), @title_weight},
        {:fuzzy, fuzzy, @fuzzy_weight},
        {:tag, tagged, @tag_weight}
        | synonyms
      ],
      # What each leg ranked its candidates by, smaller first: the globally
      # ranked legs' keys (`global_ranks/1`), loaded only with `rank_keys?`
      # (nil without), which `explain_legs/3` also reports. The title, alias
      # and compound legs have none — a title the query contains is a yes or
      # no.
      keys: %{
        keyword: Map.new(keyword, &{&1.id, rank_key(&1.search_rank)}),
        keyword_any: Map.new(relaxed, &{&1.id, rank_key(&1.search_rank_any)}),
        han: Map.new(han, &{&1.id, rank_key(&1.han_rank)}),
        semantic: Map.new(semantic, &{&1.id, &1.semantic_distance}),
        block: block_distances,
        tag: tag_distances,
        fuzzy: Map.new(fuzzy, &{&1.id, rank_key(Map.get(&1, :title_similarity))})
      },
      locale: c.locale,
      floor: %{
        max_distance: semantic_max_distance(),
        legs: semantic_floor_legs(),
        distances: Map.merge(block_distances, tag_distances, fn _id, a, b -> min(a, b) end),
        semantic: semantic,
        filters: c.filters
      },
      timings: leg_timings(ran),
      missing: Enum.reject(@leg_order, &Map.has_key?(ran, &1))
    }
  end

  # Each finished leg's microseconds, plus `:gate` when the fuzzy step ran
  # the term-evidence gate. The gate is not a leg: it is never in `missing`.
  defp leg_timings(ran) do
    Enum.reduce(ran, %{}, fn
      {:fuzzy, {{_fuzzy, _evidence, gate}, micros}}, timings when is_integer(gate) ->
        Map.merge(timings, %{fuzzy: micros, gate: gate})

      {leg, {_value, micros}}, timings ->
        Map.put(timings, leg, micros)
    end)
  end

  # The floor's inputs: its own, plus the section's fields it reads, taken
  # from `collected` rather than copied into it, so the two cannot drift.
  defp floor_inputs(collected) do
    Map.merge(
      collected.floor,
      Map.take(collected, [:resource, :query, :locale, :read_opts, :opts])
    )
  end

  # `ts_rank` is better higher; every other key is a distance, better lower.
  # Negated, it sorts with them.
  defp rank_key(rank) when is_number(rank), do: -rank
  defp rank_key(_not_loaded), do: nil

  # The second half of `hybrid/3`: fuse the collected legs — at the ranks
  # `ranks` gives (`%{leg => %{id => rank}}`, from `global_ranks/1`), a
  # leg or record it does not name at its rank within its own list — then
  # floor, cut, read and rerank the hits. Returns the hits and what the sweep
  # reports about this half: its timings, and `:rerank` as missing when the
  # deadline left the section in fused order.
  defp fuse_legs(collected, ranks, deadline \\ :infinity) do
    %{resource: resource, query: query, opts: opts, read_opts: read_opts} = collected
    select = rerank_select(Keyword.get(opts, :select), opts)

    {fuse_micros, fused} =
      :timer.tc(fn ->
        collected.legs
        |> reciprocal_rank_fusion(collected.k, ranks)
        |> gate_hits(collected.evidence)
        |> floor_hits(floor_inputs(collected))
        |> Enum.take(collected.limit)
        |> hydrate(resource, {select, collected.load}, read_opts)
      end)

    {rerank_micros, {hits, reranked}} =
      :timer.tc(fn -> budgeted_rerank(fused, query, opts, deadline) end)

    timings =
      if reranked == :off,
        do: %{fuse: fuse_micros},
        else: %{fuse: fuse_micros, rerank: rerank_micros}

    attached =
      if Keyword.get(opts, :explain, false) do
        explain = explain(hits, collected, ranks)
        Enum.map(hits, &attach_hit(&1, explain))
      else
        Enum.map(hits, &attach_hit/1)
      end

    {attached, %{timings: timings, missing: if(reranked == :cut, do: [:rerank], else: [])}}
  end

  # The reranker inside what is left of the budget. One that misses it — or
  # starts with nothing left — leaves the fused order, which is what a
  # reranker that fails leaves too. A section with no hits is complete
  # whatever the clock says: `rerank/3` never calls the model on an empty
  # list, so there is no rerank to miss and nothing to report (#3630).
  defp budgeted_rerank(hits, query, opts, deadline) do
    cond do
      not Keyword.get(opts, :rerank, false) -> {hits, :off}
      hits == [] -> {hits, :ok}
      deadline == :infinity -> {maybe_rerank(hits, query, opts), :ok}
      Budget.past?(deadline) -> {hits, :cut}
      true -> rerank_within(hits, query, opts, deadline)
    end
  end

  # On `rerank_slots/0` slots: a rerank the deadline gave up on still runs in
  # the serving, so it keeps its slot, and a section that finds the slots
  # taken skips the reranker rather than queueing behind them.
  defp rerank_within(hits, query, opts, deadline) do
    case Budget.within_slots(:rerank, rerank_slots(), deadline, fn ->
           maybe_rerank(hits, query, opts)
         end) do
      {:ok, reranked} -> {reranked, :ok}
      _timeout_or_busy -> {hits, :cut}
    end
  end

  # `explain: true` — why each kept hit ranked where it did, by id: every
  # leg that returned it at the rank fusion used (`ranked/2`, the same
  # ranks `reciprocal_rank_fusion/3` summed), with the raw number that leg
  # ranked by, and the query terms the hit's `search_vector` matches. Built
  # from what fusion already had (`collected.keys`); the term match is the
  # one extra query, over the kept hits only.
  defp explain([], _collected, _ranks), do: %{}

  defp explain(hits, collected, ranks) do
    ids = Enum.map(hits, fn {record, _score, _legs} -> record.id end)
    legs = explain_legs(collected, ranks, MapSet.new(ids))
    {terms, matches} = explain_terms(collected, ids)

    Map.new(ids, fn id ->
      matched = Map.get(matches, id, Enum.map(terms, fn _term -> false end))
      hit_terms = Enum.zip_with(terms, matched, &Map.put(&1, :matched, &2))

      {id,
       %{
         legs: Map.get(legs, id, %{}),
         terms: hit_terms,
         matched_terms: for(%{matched: true, term: t} <- hit_terms, uniq: true, do: t),
         coverage: coverage(matched)
       }}
    end)
  end

  # What each leg's raw `score` is. `ts_rank_cd` (the keyword legs'
  # `search_rank`, with its phrase score) and trigram similarity are
  # better higher; a cosine distance is better lower. The title, alias and
  # compound legs match or don't, and report `nil`.
  @leg_measures %{
    keyword: :ts_rank_cd,
    keyword_any: :ts_rank_cd,
    semantic: :cosine_distance,
    block: :cosine_distance,
    tag: :cosine_distance,
    fuzzy: :trigram_similarity
  }

  # `%{id => %{leg => %{rank, score, measure, contribution}}}` for `ids`.
  defp explain_legs(collected, ranks, ids) do
    for {leg, list, weight} <- collected.legs,
        {record, rank} <- ranked(list, Map.get(ranks, leg, %{})),
        MapSet.member?(ids, record.id),
        reduce: %{} do
      acc ->
        entry = %{
          rank: rank,
          score: raw_score(leg, get_in(collected.keys, [leg, record.id])),
          measure: Map.get(@leg_measures, leg),
          contribution: weight / (collected.k + rank)
        }

        Map.update(acc, record.id, %{leg => entry}, fn legs ->
          Map.update(legs, leg, entry, &merge_leg_entry(&1, entry))
        end)
    end
  end

  # A leg that ran several lists — `:synonym`, one per alternate wording and
  # wording leg — is one entry, as it is one name in `hit_legs/1`: its best
  # rank, and the contributions summed, as fusion summed them.
  defp merge_leg_entry(first, next) do
    %{
      first
      | rank: min(first.rank, next.rank),
        contribution: first.contribution + next.contribution
    }
  end

  # `collected.keys` sorts smaller-first; the better-higher measures were
  # negated into it (`rank_key/1`) and are negated back here.
  defp raw_score(_leg, nil), do: nil
  defp raw_score(leg, key) when leg in [:keyword, :keyword_any, :han, :fuzzy], do: -key
  defp raw_score(_leg, key), do: key

  # The query's terms and each hit's matches (`IdfCoverage.term_matches/5`).
  # A type without a `search_vector` has no terms to match — its keyword
  # legs already logged that (`without_search_vector/2`).
  defp explain_terms(collected, ids) do
    KilnCMS.Search.IdfCoverage.term_matches(
      collected.resource,
      collected.query,
      collected.locale,
      ids,
      collected.read_opts
    )
  rescue
    error -> if missing_search_vector?(error), do: {[], %{}}, else: reraise(error, __STACKTRACE__)
  end

  defp coverage([]), do: nil
  defp coverage(matched), do: Enum.count(matched, & &1) / length(matched)

  @doc false
  # Ranks for `@global_rank_legs`, taken over every collected section at
  # once: `%{section => %{leg => %{id => rank}}}` from `%{section =>
  # collected}`. Ranks are competition ranks (1, 2, 2, 4) over the leg's
  # keys, then each record's position in its own leg, so two sections'
  # records at the same distance and position share a rank rather than one
  # winning on the order the sections finished in, while records that tie
  # within a section keep the leg's order. That matters for the tag leg,
  # whose key is the matched tag's distance and so ties for every document
  # carrying the tag: ranked by key alone, they would all take rank 1. And
  # a sweep of one section ranks exactly as `hybrid/3` does, each leg's
  # list being sorted by its key already.
  #
  # Each section offers at most `@hybrid_candidates` per leg, so a rank is
  # taken over the union of each section's best, not over every record: a
  # small section's record ranked behind a large section's fiftieth is
  # ranked ahead of that section's fifty-first, which was never offered.
  # The error still favours the small section, but by at most the
  # candidate count, where per-section ranks favoured it by the whole of
  # the large one.
  #
  # A candidate with no usable key (`Ash.NotLoaded`, which never happens on
  # the paths above, but would otherwise rank first) ranks after every
  # keyed one, in its section's own order. Public for its unit test only.
  @spec global_ranks(%{term() => %{keys: map(), legs: list()}}) :: %{term() => map()}
  def global_ranks(collected) do
    per_leg =
      Map.new(@global_rank_legs, fn leg ->
        collected
        |> Enum.flat_map(&leg_candidates(&1, leg))
        |> competition_ranks()
        |> then(&{leg, &1})
      end)

    Map.new(collected, fn {section, _collected} ->
      {section, Map.new(per_leg, fn {leg, ranked} -> {leg, Map.get(ranked, section, %{})} end)}
    end)
  end

  # One section's candidates in one leg: `[{section, id, sort key}]`.
  defp leg_candidates({section, %{legs: legs, keys: keys}}, leg) do
    keys = Map.get(keys, leg, %{})

    legs
    |> List.keyfind(leg, 0, {leg, [], 0})
    |> elem(1)
    |> Enum.with_index(1)
    |> Enum.map(fn {record, local} -> {section, record.id, sort_key(keys, record.id, local)} end)
  end

  defp sort_key(keys, id, local) do
    case Map.get(keys, id) do
      key when is_number(key) -> {0, key, local}
      _missing -> {1, 0, local}
    end
  end

  # `[{section, id, key}]` → `%{section => %{id => rank}}`, rank 1 at the
  # smallest key, ties sharing the better rank.
  defp competition_ranks(candidates) do
    candidates
    |> Enum.sort_by(&elem(&1, 2))
    |> Enum.with_index(1)
    |> Enum.reduce({%{}, nil, 0}, fn {{section, id, key}, position}, {acc, last_key, last_rank} ->
      rank = if key == last_key, do: last_rank, else: position

      {Map.update(acc, section, %{id => rank}, &Map.put(&1, id, rank)), key, rank}
    end)
    |> elem(0)
  end

  @doc """
  The relevance score `hybrid/3` ranked this record by, or `nil` for a record
  that did not come out of `hybrid/3` (a taxonomy or media hit, a plain read).

  It is the record's fused RRF score — `weight / (k + rank)` summed over every
  leg that returned it — or, when the fused list was reranked, the reranker's
  score, so that the number always agrees with the order it came in. The
  fused scores of one `global/2` sweep are **comparable across content
  types**: the sections share `k` and the leg weights, and the keyword,
  any-term, Han, semantic, block and tag legs are ranked over every section's
  candidates together, so a page scored `0.031` and a post scored `0.016`
  can be sorted against each other, which is how `KilnCMS.Ask` picks its
  sources. Before #2175 the ranks were taken per section, and a section
  holding one record put it at rank 1 in every leg that returned it — the
  lone post that outscored every full match of a two-word query. The title
  and alias legs still rank per section (see `@global_rank_legs`). Scores
  from two *separate* `hybrid/3` calls are not comparable: each ranks over
  its own type alone.

  A sweep that reranks each section under `rerank_mode: {:rrf, k}` loses
  that: the blend is built from ranks within the section's own list
  (`KilnCMS.Search.RerankOrder`), so a section's first hit carries nearly
  the top blend however weak it is. Rerank the union instead (`KilnCMS.Ask`'s
  `:union` scope) when the scores must compare; `:replace` carries the
  reranker's own 0–1 score, which does.

  They used to be computed and thrown away inside fusion, which left the
  sections' callers nothing to interleave on but the order of the registry —
  so `/api/ask` cited every "Guide" before any "Recipe", however weak the
  guide match.
  """
  @spec hit_score(struct()) :: float() | nil
  def hit_score(%{__metadata__: %{search: %{score: score}}}), do: score
  def hit_score(_record), do: nil

  @doc """
  Which legs of `hybrid/3` returned this record — a subset of
  `[:keyword, :keyword_any, :han, :semantic, :block, :title, :alias, :compound, :fuzzy, :tag, :synonym]`,
  in that order — or `[]` for a record that did not come out of `hybrid/3`.

  `:keyword` is the full-text leg, every query term matched; `:keyword_any`
  is its any-term relaxation, which runs only when the full match came up
  short on a multi-word query, so its presence on a hit means "matched some
  of the terms"; `:han` is the full-text leg for Han text, the query's
  ideographs matched as character bigrams wherever they sit in a longer
  run (`KilnCMS.Search.HanGrams`), which runs only for a query holding one;
  `:semantic` is the embedding leg over the whole document;
  `:block` the same embedding at block grain, a document reached through
  its nearest section (`block_leg?/0`) — a block or, with
  `chunk_long_documents?/0` on, a window of its text past the first;
  `:title` a record the query names outright (its whole title appears in
  the query, or — for a Han query — the title's Han text is exactly the
  query's: `黄连` names "Huang Lian 黄连" and not "黄连解毒汤"); `:alias` a
  record the query names by one of its other names — a custom field an
  admin flagged `names_record` (`KilnCMS.CMS.NameFields`), matched the way
  the title is and weighted the same; `:compound` a record the query names by its title
  or one of those names written spaced or joined differently — `huangqi` for
  Huang Qi, `xiao yao san` for Xiaoyaosan (`KilnCMS.Search.NameTerms`),
  weighted the same again; `:fuzzy` the trigram title leg that runs only when
  the full match came up short; `:tag` a record carrying a tag whose name
  the query is near (`tag_leg?/0`) — a topic match, the weakest claim here;
  `:synonym` a record one of the query's alternate wordings found — a site
  synonym rule (`KilnCMS.CMS.SearchSynonym`) rewrote a term of the query and
  the rewrite matched by keyword, title or alias, weighted below the same
  match on the user's own words.

  Provenance, for two readers: a client deciding how much to trust a hit (a
  keyword-and-semantic hit is a stronger claim than a fuzzy-only one, a
  `:keyword` hit a stronger one than a `:keyword_any`, and a `:title` hit
  is a record the query names outright), and anyone debugging
  why a result ranked where it did.
  """
  @spec hit_legs(struct()) :: [leg()]
  def hit_legs(%{__metadata__: %{search: %{legs: legs}}}), do: legs
  def hit_legs(_record), do: []

  @doc """
  Why this record ranked where it did, when it came out of `hybrid/3` or
  `global/2` called with `explain: true` — otherwise `nil`. Off by default:
  it costs one extra query per section, over the kept hits.

      %{
        legs: %{
          keyword: %{rank: 2, score: 0.0608, measure: :ts_rank_cd, contribution: 0.0161},
          semantic: %{rank: 1, score: 0.21, measure: :cosine_distance, contribution: 0.0164}
        },
        terms: [
          %{term: "heat", lexeme: "heat", matched: true},
          %{term: "interior", lexeme: "interior", matched: false}
        ],
        matched_terms: ["heat"],
        coverage: 0.5
      }

  `legs` has one entry per leg in `hit_legs/1`. `rank` is the rank fusion
  used — in a `global/2` sweep the rank over every section for the legs
  ranked that way (`hit_score/1`), else the rank within this type's leg —
  and `contribution` is what that rank added to the fused score,
  `weight / (k + rank)`, so the contributions sum to the fused score (not
  to a reranked one). `score` is the raw number the leg ranked by, named by
  `measure`: `:ts_rank_cd` (`:keyword`, `:keyword_any`; higher is better),
  `:cosine_distance` (`:semantic`, `:block`, `:tag`; lower is better), or
  `:trigram_similarity` (`:fuzzy`; higher is better). `:title` and `:alias`
  match or don't, and report `nil` for both.

  `terms` are the query's terms as the keyword legs parse them (stemmed to
  a `lexeme`, stop words dropped, the last term matched as a prefix), each
  with the query word it came from and whether this record's
  `search_vector` contains it. `coverage` is the matched share,
  `matched / terms` in `[0, 1]` — `nil` for a query with no terms — so a
  caller can rank full matches above partial ones without reading
  snippets. It is read for every hit, whichever legs returned it: a
  semantic-only hit reports the terms its text happens to contain.
  """
  @spec hit_explain(struct()) :: map() | nil
  def hit_explain(%{__metadata__: %{search: %{explain: explain}}}), do: explain
  def hit_explain(_record), do: nil

  @typedoc "A leg of `hybrid/3` — see `hit_legs/1`."
  @type leg ::
          :keyword
          | :keyword_any
          | :han
          | :semantic
          | :block
          | :title
          | :alias
          | :compound
          | :fuzzy
          | :tag
          | :synonym

  # A fused hit on its way out of `hybrid/3`: the record, the score it is
  # ordered by, and the legs that returned it.
  @typep hit :: {struct(), float(), [leg()]}

  # The score and legs ride on the record's metadata rather than in a tuple,
  # so `hybrid/3` and `global/2` keep returning plain record lists — every
  # existing caller reads them as such — and a caller that wants the number
  # asks `hit_score/1`.
  @spec attach_hit(hit()) :: struct()
  defp attach_hit({record, score, legs}) do
    Ash.Resource.put_metadata(record, :search, %{score: score, legs: legs})
  end

  # The same, with the hit's `explain/3` entry beside them (`hit_explain/1`).
  defp attach_hit({record, score, legs}, explain) do
    Ash.Resource.put_metadata(record, :search, %{
      score: score,
      legs: legs,
      explain: Map.get(explain, record.id)
    })
  end

  # The option alone decides. This used to also require `rerank?()`, which was
  # right while `global/2` hardcoded `rerank: true` for every section and the
  # config switch was the only scope there was; now `global/2` resolves the
  # scope and passes the verdict down, and a second gate here would silently
  # veto the ask-only scope (`KilnCMS.Ask.rerank?/0`) on every call.
  @spec maybe_rerank([hit()], String.t(), keyword()) :: [hit()]
  defp maybe_rerank(hits, query, opts) do
    if Keyword.get(opts, :rerank, false),
      do: rerank(query, hits, Keyword.get(opts, :rerank_mode, rerank_mode())),
      else: hits
  end

  # What `rerank_text/1` reads. `GET /api/search` selects the six fields it
  # renders (#1712), and that select used to be the reranker's too — its
  # `:excerpt` was all the reranker saw beyond the title, and a content type
  # whose substance lives in searchable custom fields (#1585) has none, so the
  # model judged "intensely bitter and cold" against the title "Huang Lian"
  # alone (#1938). Widened here rather than left to each caller to remember:
  # a select that forgets the field degrades the reranker silently.
  @rerank_fields [:title, :search_text, :excerpt]

  defp rerank_select(nil, _opts), do: nil

  defp rerank_select(select, opts) do
    if Keyword.get(opts, :rerank, false), do: Enum.uniq(select ++ @rerank_fields), else: select
  end

  # The legs read ids, not records (`@leg_select`); the records are read here,
  # once, for the hits fusion kept — with the caller's calculations (see the
  # note in `hybrid/3`) in the same query. A leg holds up to
  # `@hybrid_candidates` rows and a section runs up to eight legs, and a
  # whole content row is its block tree twice over (`blocks`,
  # `working_blocks`), its `search_text` and its embedding: decoding a few
  # hundred of those per search to keep ten was the largest share of a
  # search's CPU time (#1712).
  #
  # `:select` narrows even that read to the attributes the caller uses
  # (`GET /api/search` renders a title and a slug, not a block tree);
  # omitted, the records are whole, as they always were.
  #
  # Read through the resource's primary read under the caller's own read
  # options, so the rows pass the same policies the legs did. Re-paired with
  # each hit's score and legs by id, in the fused order; a row gone between
  # the legs and this read (deleted, unpublished) is dropped rather than
  # returned half-read.
  @spec hydrate([hit()], module(), {[atom()] | nil, list()}, keyword()) :: [hit()]
  defp hydrate([], _resource, _fields, _read_opts), do: []

  defp hydrate(hits, resource, {select, load}, read_opts) do
    ids = Enum.map(hits, fn {record, _score, _legs} -> record.id end)

    by_id =
      resource
      |> Ash.Query.new()
      |> then(&if(select, do: Ash.Query.select(&1, own_attributes(resource, select)), else: &1))
      |> Ash.Query.filter(id in ^ids)
      |> Ash.Query.load(load)
      |> Ash.read!(read_opts)
      |> Map.new(&{&1.id, &1})

    Enum.flat_map(hits, fn {record, score, legs} ->
      case Map.fetch(by_id, record.id) do
        {:ok, full} -> [{carry_distance(full, record), score, legs}]
        :error -> []
      end
    end)
  end

  # A `:select` names fields across every content type, and not every type
  # has every one (`excerpt` is optional); each type reads the ones it has.
  defp own_attributes(resource, fields),
    do: Enum.filter(fields, &Ash.Resource.Info.attribute(resource, &1))

  # The semantic leg's `semantic_distance` rides on the record it returned;
  # the fused hit keeps it, as it did when the leg's record was the one
  # returned.
  defp carry_distance(full, %{semantic_distance: distance}) when is_number(distance),
    do: %{full | semantic_distance: distance}

  defp carry_distance(full, _leg_record), do: full

  # The one embedding a search pays — a global sweep's, shared by every
  # section, or a single `hybrid/3` call's, shared by its semantic and block
  # legs. `:unavailable` (disabled, or the embedder failed) tells each
  # section's prepare to skip its semantic leg rather than retry the same
  # failing call once per type.
  defp global_query_vector(query) do
    with true <- semantic?(),
         {:ok, vector} <- embed_query(query) do
      vector
    else
      _ -> :unavailable
    end
  end

  # The semantic leg's query context. `semantic_floor: :caller` tells the
  # leg's prepare (`KilnCMS.CMS.Content.semantic_sort/1`) to leave the
  # `semantic_max_distance/0` filter to us and load each row's distance
  # instead — `floor_semantic_only/2` applies it after fusion. `:query_vector`
  # passes a caller-supplied embedding down (see `hybrid/3`); absent, the
  # prepare embeds for itself.
  defp semantic_context(opts) do
    case Keyword.fetch(opts, :query_vector) do
      {:ok, vector} -> %{semantic_floor: :caller, query_vector: vector}
      :error -> %{semantic_floor: :caller}
    end
  end

  # `{microseconds, verdict}` for this section's gate, or `{nil, nil}` when
  # there is nothing to judge: the gate off, or a keyword hit (every term
  # matched). A type with no `search_vector` has an empty keyword leg and
  # nothing for the gate to read either; it is answered ungated, as it was,
  # though the attempt is still timed.
  defp gate_evidence(c, []) do
    case term_gate() do
      gate when is_map(gate) ->
        :timer.tc(fn ->
          assess_terms(c.resource, c.query, c.locale, c.read_opts, gate, gate_terms(c))
        end)

      nil ->
        {nil, nil}
    end
  end

  defp gate_evidence(_c, _keyword), do: {nil, nil}

  # The query's terms are the same for every section the gate judges: the
  # query's words under one locale's text-search config, nothing of a section
  # or of the reader. So a sweep's first section to need them reads them and
  # the others reuse them (#3760). Read on first need, inside a leg, so a
  # sweep whose keyword legs all matched reads none, and the budget covers the
  # read. Two sections that need them at the same moment may each read them,
  # for the same answer. `nil` outside a sweep: `TermEvidence.assess/6` reads
  # its own.
  defp gate_terms(%{opts: opts} = c) do
    with shared when shared != nil <- Keyword.get(opts, :gate_terms),
         [] <- :ets.lookup(shared, :terms) do
      terms = KilnCMS.Search.TermEvidence.terms(c.query, c.locale)
      :ets.insert(shared, {:terms, terms})
      terms
    else
      [{:terms, terms}] -> terms
      nil -> nil
    end
  end

  defp assess_terms(resource, query, locale, read_opts, gate, terms \\ nil) do
    KilnCMS.Search.TermEvidence.assess(resource, query, locale, read_opts, gate, terms)
  rescue
    error ->
      if missing_search_vector?(error), do: nil, else: reraise(error, __STACKTRACE__)
  end

  # The trigram title leg. A typo verdict runs it on the corrected query too,
  # those hits first: "gui zi tang" is far from "Gui Zhi Tang" in trigrams
  # ("zi" shares one with "zhi"), and the corrected words are not.
  #
  # The trigram similarity the leg orders by is read only when something
  # consumes it (`rank_keys?`: a global sweep's ranks, or explain), and each
  # run reads it against its own prefix, so a corrected hit is ranked and
  # explained by the similarity it was found at.
  defp fuzzy_leg(c, evidence) do
    fuzzy = autocomplete_leg(c, c.query)

    case evidence do
      %{verdict: :typo, corrections: corrections} ->
        c
        |> autocomplete_leg(correct(c.query, corrections))
        |> Enum.concat(fuzzy)
        |> Enum.uniq_by(& &1.id)

      _ ->
        fuzzy
    end
  end

  defp autocomplete_leg(c, prefix) do
    # A correction can be longer than the word it replaces.
    prefix = Limits.cut_search(prefix)

    similarity =
      if c.rank_keys?,
        do: [title_similarity: %{prefix: prefix}],
        else: []

    run_leg(
      c.resource,
      :autocomplete,
      %{prefix: prefix, locale: c.locale},
      c.read_opts,
      %{},
      similarity
    )
  end

  # The query with each corrected word replaced, everything else as typed.
  defp correct(query, corrections) do
    Regex.replace(~r/[\p{L}\p{N}]+/u, query, fn word ->
      Map.get(corrections, KilnCMS.Search.TermEvidence.fold(word), word)
    end)
  end

  # A sweep judges the query against the whole site, not one section: a
  # section's junk verdict stands only when `TermEvidence.across/2` finds the
  # query junk over every content section's evidence together. Otherwise it
  # is lifted, and that section answers as it would without the gate — a
  # partial match ("heat" of "heat interior") is a match the site's other
  # vocabulary vouches for. A typo verdict is per section (its corrections
  # are that section's names) and stays.
  defp sweep_evidence(content) do
    with gate when is_map(gate) <- term_gate(),
         false <-
           content
           |> Enum.map(fn {_key, c} -> c.evidence end)
           |> KilnCMS.Search.TermEvidence.across(gate) do
      Map.new(content, fn
        {key, %{evidence: %{verdict: :junk} = evidence} = collected} ->
          {key, %{collected | evidence: %{evidence | verdict: :ok}}}

        other ->
          other
      end)
    else
      _junk_or_off -> content
    end
  end

  # A junk verdict: only a leg that vouches for a hit may answer it — the
  # floor's vouching legs, every term matched (`:keyword`, empty here by
  # construction) or the query naming the record (`:title`, `:alias`,
  # `:compound`) — and `:synonym`, which is those same matches on a wording
  # the site's own rules gave the query. A synonym rule is how a site answers
  # the query the gate cannot: "licorice" for a corpus that only says
  # "glycyrrhiza". Before the floor, so the floor's lookups never run for a
  # hit already gone.
  @gate_vouching_legs @floor_vouching_legs ++ [:synonym]

  defp gate_hits(hits, %{verdict: :junk}) do
    Enum.filter(hits, fn {_record, _score, legs} ->
      Enum.any?(legs, &(&1 in @gate_vouching_legs))
    end)
  end

  defp gate_hits(hits, _evidence), do: hits

  # The relevance floor, applied after fusion to hits only the judged legs
  # returned — the why is on `semantic_max_distance/0`, which legs are judged
  # on `semantic_floor_legs/0`. Runs before `limit` is taken, so a floored
  # hit does not hold a slot, and the legs are sorted by distance or rank, so
  # the rows this drops sit at their tails and dropping them moves no other
  # row's rank.
  #
  # The semantic legs are the document leg, the block leg and the tag leg
  # together: the same embedder's distance, at three grains, and a hit they
  # alone returned has no lexical alibi either. It is judged by the nearest
  # distance it has — the document's loaded `semantic_distance` calc, the
  # nearest block's distance the block leg kept, its tag's — so a section
  # within the floor keeps a document whose opening is not.
  #
  # `Ash.NotLoaded` is truthy, so a distance that is not a number is not a
  # pass: a semantic-only hit with no usable distance fails closed, with a
  # line in the log, because that is also what a resource whose semantic
  # prepare does not see the `:caller` context looks like, and the symptom
  # otherwise is a type whose semantic-only hits simply never appear. A
  # judged *lexical* hit with no distance (`:keyword_any`, `:fuzzy`) is the
  # opposite case — see `judged_distances/2`. The floor itself is a number or
  # nil by the time it gets here — `semantic_max_distance/0` raises on
  # anything else.
  #
  # With the default legs nothing below the `judged` filter reads the
  # database: every judged hit is semantic-only and carries its distances
  # already, so the v1.1.0 rule costs what it always did.
  @spec floor_hits([hit()], map()) :: [hit()]
  defp floor_hits(hits, %{max_distance: nil}), do: hits

  defp floor_hits(hits, floor) do
    judged = Enum.filter(hits, &judged?(&1, floor.legs))
    distances = judged_distances(judged, floor)

    beyond = Enum.filter(judged, &beyond?(&1, floor.max_distance, distances))

    kept = MapSet.new(idf_kept(beyond, floor))

    floored =
      MapSet.new(
        for {record, _score, _legs} <- beyond,
            not MapSet.member?(kept, record.id),
            do: record.id
      )

    Enum.reject(hits, fn {record, _score, _legs} -> MapSet.member?(floored, record.id) end)
  end

  # A hit is judged when every leg that returned it is a judged leg: one leg
  # outside the list — the full keyword match, the title or alias legs, or a
  # relaxation the operator did not list — vouches for it.
  defp judged?({_record, _score, legs}, floor_legs), do: Enum.all?(legs, &(&1 in floor_legs))

  # A judged hit some lexical leg returned. The semantic legs measured every
  # hit they returned; a lexical leg measured nothing.
  defp lexical?({_record, _score, legs}), do: Enum.any?(legs, &(&1 not in @floor_semantic_legs))

  # Every distance a judged hit can be measured by. The semantic legs' own
  # (a `:keyword_any` + `:semantic` hit's record is the keyword leg's, which
  # carries no `semantic_distance`, so the semantic leg's reading is folded in
  # by id), then, for every judged lexical hit, its nearest block's or
  # chunk's distance read for it here, and its document's distance too when
  # no semantic leg read that already.
  #
  # The sections are read for a lexical hit the semantic leg also returned
  # (#3646): that leg measured its head, and the block leg kept only its
  # nearest 50 documents' sections, so a long document whose matching
  # passage sits past its window, with that many documents' sections nearer
  # the query, would otherwise be judged by its head alone — #1936's blind
  # spot, reached through the semantic leg. The lookup is one read per grain
  # on the document-id index, filtered to the judged lexical hits' ids (at
  # most the lexical legs' candidates), and is timed in the section's
  # `:fuse` like the rest of the floor. With the default legs every judged
  # hit is semantic-only and nothing here reads the database.
  #
  # Such a hit has no distance of its own when its record is not embedded yet,
  # or when the query could not be embedded at all (semantic search off, the
  # embedder failing). It is then kept, not floored: a lexical match with
  # nothing to judge it by is still a match, and dropping every any-term hit
  # whenever the embedder hiccups would make the floor a new way to return
  # nothing for a real query.
  defp judged_distances(judged, floor) do
    semantic =
      for %{semantic_distance: distance} = record <- floor.semantic,
          is_number(distance),
          into: %{},
          do: {record.id, distance}

    distances = Map.merge(floor.distances, semantic, fn _id, a, b -> min(a, b) end)

    lexical = for {record, _score, _legs} = hit <- judged, lexical?(hit), do: record.id

    # No document reading yet — a tag distance alone is not one, so a
    # `:keyword_any` + `:tag` hit is measured too and judged by the nearer.
    unmeasured = Enum.reject(lexical, &Map.has_key?(semantic, &1))

    with [_ | _] <- lexical,
         {:ok, vector} <- leg_vector(nil, floor.opts) do
      nearer = fn _id, a, b -> min(a, b) end

      unmeasured
      |> document_distances(vector, floor)
      |> Map.merge(hit_block_distances(lexical, vector, floor), nearer)
      |> Map.merge(distances, nearer)
    else
      _ -> distances
    end
  end

  # The documents' own distances, read through the caller's read options like
  # every leg — the rows are hits the caller could already read.
  defp document_distances([], _vector, _floor), do: %{}

  defp document_distances(ids, vector, floor) do
    floor.resource
    |> Ash.Query.new()
    |> Ash.Query.select(@leg_select)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.load(semantic_distance: %{query_vector: vector})
    |> Ash.read!(floor.read_opts)
    |> Enum.flat_map(fn
      %{semantic_distance: distance} = record when is_number(distance) ->
        [{record.id, distance}]

      _unembedded ->
        []
    end)
    |> Map.new()
  end

  # The hits' nearest blocks and chunks, on the block leg's terms: only the
  # grains that leg reads, so a lexical hit is never measured by one a
  # semantic-only hit under the same query could not be. The chunks matter
  # most here: a `:keyword_any` match in a long document's late passage
  # (#1940) is exactly the hit whose head vector never saw that passage, and
  # judging it by the head alone is the blind spot `semantic_floor_legs/0`
  # documents.
  #
  # Every grain of these documents is read and measured, not the nearest
  # few: the hits are already known, so this is a lookup, not a search. A
  # nearest-first read filtered to the ids can be served by the HNSW index,
  # and that walk gives up after `hnsw.max_scan_tuples` rows. On a site with
  # that many grains nearer the query than the hit's own, the hit's chunk
  # never came back, and the hit was judged by its head and dropped (#2814).
  defp hit_block_distances(ids, vector, floor) do
    with true <- block_leg?() or chunk_long_documents?(),
         true <- floor.filters == %{},
         type when is_atom(type) and not is_nil(type) <-
           KilnCMS.CMS.ContentTypes.type_atom(floor.resource) do
      opts = [
        actor: KilnCMS.SystemActor.new(:search),
        tenant: floor.read_opts[:tenant],
        query: [select: [:document_id]],
        load: [semantic_distance: %{query_vector: vector}]
      ]

      [
        if(block_leg?(),
          do: KilnCMS.SearchIndex.block_embeddings_for_documents!(type, ids, opts),
          else: []
        ),
        if(chunk_long_documents?(),
          do: KilnCMS.SearchIndex.document_chunk_embeddings_for_documents!(type, ids, opts),
          else: []
        )
      ]
      |> Enum.concat()
      |> Enum.reduce(%{}, fn %{document_id: id, semantic_distance: distance}, acc ->
        Map.update(acc, id, distance, &min(&1, distance))
      end)
    else
      _ -> %{}
    end
  end

  # A semantic-only hit with no distance fails closed (above); a lexical one
  # is kept (`judged_distances/2`).
  defp beyond?({record, _score, _legs} = hit, max_distance, distances) do
    case nearest_distance(record, Map.get(distances, record.id)) do
      nil ->
        if lexical?(hit) do
          false
        else
          Logger.warning(
            "semantic-only hit #{inspect(record.__struct__)} #{record.id} carries no " <>
              "distance; floored. Does its :search_semantic prepare honour the " <>
              "semantic_floor: :caller context?"
          )

          true
        end

      distance ->
        distance > max_distance
    end
  end

  # The IDF-coverage variant (`keyword_any_idf_coverage/0`): of the
  # `:keyword_any` hits the floor is about to drop, the ids whose matched
  # lexemes carry enough of the query's IDF mass to stay. Nothing is computed
  # unless the variant is on, `:keyword_any` is judged, and such a hit exists
  # — the two queries it costs run only when they can change the answer.
  # A list, not a MapSet: the caller builds the set once. A helper returning
  # `MapSet.new()` on one branch and `MapSet.new(enum, fun)` on the other is
  # the union OTP 29's dialyzer strips opacity from (`call_without_opaque`).
  defp idf_kept(beyond, floor) do
    with coverage when is_number(coverage) <- keyword_any_idf_coverage(),
         true <- :keyword_any in floor.legs,
         [_ | _] = ids <-
           for({record, _score, legs} <- beyond, :keyword_any in legs, do: record.id) do
      floor.resource
      |> KilnCMS.Search.IdfCoverage.coverages(floor.query, floor.locale, ids, floor.read_opts)
      |> Enum.filter(fn {_id, share} -> share >= coverage end)
      |> Enum.map(fn {id, _share} -> id end)
    else
      _ -> []
    end
  end

  defp nearest_distance(%{semantic_distance: doc}, block)
       when is_number(doc) and is_number(block),
       do: min(doc, block)

  defp nearest_distance(%{semantic_distance: doc}, _block) when is_number(doc), do: doc
  defp nearest_distance(_record, block) when is_number(block), do: block
  defp nearest_distance(_record, _block), do: nil

  # The block leg: the nearest per-block embeddings for this content type,
  # one entry per document at its nearest block, then the documents read
  # through the caller's own read options — so the block rows, which are
  # read as the system (they hold only ids and distances, and every content
  # policy still applies to the document read), can never surface a record
  # the actor may not see. Returns the records nearest-block-first, and the
  # distance each was reached at for the floor.
  #
  # Sits out under facet filters, as the fuzzy leg does: the block rows carry
  # no facets, and applying them to the document read would give a leg whose
  # candidate count is decided after the fact. A resource that declares no
  # content type, or whose type the block index does not hold, gets no leg.
  #
  # With `chunk_long_documents?/0` on, the leg also reads the nearest chunk
  # embeddings (#1940) — the same embedder's distance over the text past a
  # long document's window — and keeps each document at the nearer of its
  # nearest block and its nearest chunk (`nearest_sections/1`). A chunk is a
  # section of `search_text` the way a block is a section of the tree, so
  # it rides this leg and its `:block` label rather than adding a leg: the
  # floor already judges `:block` hits by the distance this map carries, and
  # a ninth leg would be one more name every reader of `hit_legs/1` and of
  # the floor's leg list would have to learn. It runs with `block_leg: false`
  # too — the switch is about block rows; the chunk knob is its own.
  @spec block_leg(module(), String.t(), String.t(), map(), keyword(), keyword()) ::
          {[struct()], %{Ash.UUID.t() => float()}}
  defp block_leg(resource, query, locale, filters, read_opts, opts) do
    with true <- block_leg?() or chunk_long_documents?(),
         true <- filters == %{},
         {:ok, vector} <- leg_vector(query, opts),
         type when is_atom(type) and not is_nil(type) <-
           KilnCMS.CMS.ContentTypes.type_atom(resource) do
      nearest =
        nearest_sections([
          if(block_leg?(), do: nearest_blocks(vector, type, read_opts[:tenant]), else: []),
          if(chunk_long_documents?(),
            do: nearest_chunks(vector, type, read_opts[:tenant]),
            else: []
          )
        ])

      ids = Enum.map(nearest, &elem(&1, 0))

      by_id =
        resource
        |> Ash.Query.new()
        |> Ash.Query.select(@leg_select)
        |> Ash.Query.filter(id in ^ids and locale == ^locale)
        |> Ash.read!(read_opts)
        |> Map.new(&{&1.id, &1})

      records = ids |> Enum.map(&Map.get(by_id, &1)) |> Enum.reject(&is_nil/1)
      {records, Map.new(nearest)}
    else
      _ -> {[], %{}}
    end
  end

  # `[{document_id, distance}]`, nearest first, each document once — at its
  # nearest block. Reads a multiple of the candidate count in blocks because
  # a long document contributes many of them.
  defp nearest_blocks(vector, type, tenant) do
    KilnCMS.Search.BlockEmbedding
    |> Ash.Query.for_read(:nearest_to_vector, %{
      vector: vector,
      document_type: type,
      limit: @block_candidates
    })
    |> Ash.Query.load(semantic_distance: %{query_vector: vector})
    |> Ash.read!(actor: KilnCMS.SystemActor.new(:search), tenant: tenant)
    |> Enum.reduce({[], MapSet.new()}, fn row, {acc, seen} ->
      if MapSet.member?(seen, row.document_id) do
        {acc, seen}
      else
        {[{row.document_id, row.semantic_distance} | acc], MapSet.put(seen, row.document_id)}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.take(@hybrid_candidates)
  end

  @doc false
  # `[{document_id, distance}]` lists, each nearest first, merged into one:
  # nearest first, each document once — at the smallest distance any list
  # gave it — capped at the leg's candidate count. `Enum.sort_by/2` is
  # stable, so a single list (chunks off) keeps the order the database
  # returned it in, ties included. Public for its unit test only: this
  # min-per-document is what makes a chunk vouch for a document whose head
  # and blocks are far from the query.
  @spec nearest_sections([[{Ash.UUID.t(), float()}]]) :: [{Ash.UUID.t(), float()}]
  def nearest_sections(lists) do
    lists
    |> Enum.concat()
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.take(@hybrid_candidates)
  end

  # `[{document_id, distance}]`, nearest first, each document once — at its
  # nearest chunk. A long document has up to `chunk_max_per_document/0`
  # chunks, so the leg reads the block leg's multiple of the candidate count.
  defp nearest_chunks(vector, type, tenant) do
    %{vector: vector, document_type: type, limit: @block_candidates}
    |> KilnCMS.SearchIndex.nearest_document_chunk_embeddings!(
      actor: KilnCMS.SystemActor.new(:search),
      tenant: tenant,
      load: [semantic_distance: %{query_vector: vector}]
    )
    |> Enum.map(&{&1.document_id, &1.semantic_distance})
    |> then(&nearest_sections([&1]))
  end

  # The tag leg: the site's tags whose names embed within the threshold of
  # the query, nearest first, then — per tag, nearest first — the documents
  # of this type carrying it, read under the caller's own read options and
  # kept once each at the nearest tag. The tag rows are read as the system:
  # a tag's name is world-readable and the rows yield only ids and
  # distances. Sits out under facet filters like the block and fuzzy legs.
  #
  # The nearest tags are the same for every section of a sweep, so
  # `global_report/2` looks them up once and passes them in `:nearest_tags`
  # (the Verscienta report: one identical vector search per section, about
  # 17 a search). A direct `hybrid/3` call looks them up here.
  @spec tag_leg(module(), String.t(), map(), keyword(), keyword()) ::
          {[struct()], %{Ash.UUID.t() => float()}}
  defp tag_leg(resource, locale, filters, read_opts, opts) do
    with true <- tag_leg?(),
         true <- filters == %{},
         true <- Ash.Resource.Info.relationship(resource, :tags) != nil,
         {:ok, vector} <- leg_vector(nil, opts),
         [_ | _] = tags <-
           Keyword.get_lazy(opts, :nearest_tags, fn ->
             nearest_tags(vector, read_opts[:tenant])
           end) do
      resource
      |> tagged_by_tag(locale, tags, read_opts)
      |> Enum.zip(tags)
      |> Enum.reduce({[], %{}}, fn {records, tag}, acc ->
        Enum.reduce(records, acc, &keep_nearest(&1, tag.semantic_distance, &2))
      end)
      |> then(fn {records, distances} ->
        {records |> Enum.reverse() |> Enum.take(@hybrid_candidates), distances}
      end)
    else
      _ -> {[], %{}}
    end
  end

  # Per tag, in `tags` order, the newest `@hybrid_candidates` documents of
  # `resource` carrying it — in one query rather than one per tag (up to
  # `tag_leg_limit/0` per section, so about 85 a sweep in the Verscienta
  # report). The query reads every document carrying any of the tags, newest
  # first, with one `exists` per tag computed alongside to say which; while
  # that is fewer rows than the per-tag reads could return together, it is
  # all of them, and each tag's newest are exactly what its own read would
  # have returned. Past that, it falls back to one read per tag.
  #
  # The calculation names are `tagged_0` … `tagged_<n - 1>` for the `n`
  # nearest tags, `n` at most `tag_leg_limit/0`: the same few atoms on
  # every search, so the atom table does not grow with traffic.
  # sobelow_skip ["DOS.BinToAtom"]
  defp tagged_by_tag(resource, locale, tags, read_opts) do
    cap = @hybrid_candidates * length(tags)
    ids = Enum.map(tags, & &1.tag_id)

    calcs =
      tags
      |> Enum.with_index()
      |> Enum.map(fn {tag, index} -> {:"tagged_#{index}", tag.tag_id} end)

    rows =
      calcs
      |> Enum.reduce(tagged_query(resource, locale, ids), fn {name, tag_id}, query ->
        Ash.Query.calculate(query, name, :boolean, Ash.Expr.expr(exists(tags, id == ^tag_id)))
      end)
      |> Ash.Query.limit(cap)
      |> Ash.read!(read_opts)

    if length(rows) < cap do
      Enum.map(calcs, fn {name, _tag_id} ->
        rows |> Enum.filter(&(&1.calculations[name] == true)) |> Enum.take(@hybrid_candidates)
      end)
    else
      Enum.map(ids, &tagged_documents(resource, locale, &1, read_opts))
    end
  end

  # The documents of `resource` carrying one tag, newest first, under the
  # caller's own read options.
  defp tagged_documents(resource, locale, tag_id, read_opts) do
    resource
    |> tagged_query(locale, [tag_id])
    |> Ash.Query.limit(@hybrid_candidates)
    |> Ash.read!(read_opts)
  end

  defp tagged_query(resource, locale, tag_ids) do
    resource
    |> Ash.Query.new()
    |> Ash.Query.select(@leg_select)
    |> Ash.Query.filter(locale == ^locale and exists(tags, id in ^tag_ids))
    |> Ash.Query.sort(inserted_at: :desc)
  end

  # Tags arrive nearest first, so the first tag to bring a document in is
  # its nearest — keep that one, and that distance, for the floor.
  defp keep_nearest(record, distance, {records, distances}) do
    if Map.has_key?(distances, record.id),
      do: {records, distances},
      else: {[record | records], Map.put(distances, record.id, distance)}
  end

  defp nearest_tags(vector, tenant) do
    KilnCMS.SearchIndex.nearest_tag_embeddings_any!(
      %{vector: vector, threshold: tag_leg_threshold(), limit: tag_leg_limit()},
      actor: KilnCMS.SystemActor.new(:search),
      tenant: tenant
    )
  end

  # The query vector the block leg ranks by — the one embedding `hybrid/3`
  # resolved for both semantic legs; `:unavailable` means there is none.
  defp leg_vector(_query, opts) do
    case Keyword.fetch(opts, :query_vector) do
      {:ok, vector} when is_list(vector) -> {:ok, vector}
      _none -> :error
    end
  end

  @doc """
  The nearest rows of `type` to `query` with their raw cosine distances —
  `semantic_neighbors/3` reduced to titles, for a quick look in `iex`.

      iex> KilnCMS.Search.semantic_distances(:page, "reishi mushroom")
      {:ok, [{"Ling Zhi", 0.31}, {"Medicinal Mushrooms", 0.42}, {"Sitemap", 0.83}]}

  Same options and same caveats as `semantic_neighbors/3`; the measurement
  proper is `mix kiln.search.measure_floor`.
  """
  @spec semantic_distances(module() | atom() | Ash.Query.t(), String.t(), keyword()) ::
          {:ok, [{String.t(), float()}]} | {:error, term()}
  def semantic_distances(type, query, opts \\ []) when is_binary(query) do
    with {:ok, rows} <- semantic_neighbors(type, query, opts) do
      {:ok, Enum.map(rows, &{&1.title, &1.distance})}
    end
  end

  @typedoc """
  One row of `semantic_neighbors/3`: a record's identity and its raw cosine
  distance from the query.
  """
  @type neighbor :: %{
          id: Ash.UUID.t(),
          slug: String.t(),
          locale: String.t(),
          title: String.t() | nil,
          distance: float()
        }

  @typedoc "The old spelling of `t:neighbor/0`; use that instead."
  @type neighbour :: neighbor()

  @doc """
  The nearest embedded rows of `type` to `query`, nearest first, each with its
  `id`, `slug`, `locale`, `title` and raw cosine `distance` — the measurement
  behind `semantic_max_distance/0`, and what `Mix.Tasks.Kiln.Search.MeasureFloor`
  matches a golden set's expected slugs against.

  This runs **the semantic leg hybrid search runs** — the `:search_semantic`
  action, under the same `semantic_floor: :caller` context `hybrid/3` uses —
  so it sees exactly the rows that leg would: the query's locale only,
  embedded rows only, and (with `published: true`) published rows only. A
  measurement that read the table directly ranked a record's other-locale
  translations and drafts against the query, and could propose a floor from a
  distance the leg never computes. Any configured `semantic_max_distance/0`
  is ignored: you cannot tune a threshold that has already been applied.

  `type` is anything `hybrid/3` accepts, or an `Ash.Query` already scoped to
  the rows to measure — how the task narrows `Entry` to one dynamic type.

  Options: `:limit` (default 20); `:locale` (default the configured default,
  as the leg's); `:published` to run `:search_semantic_published` instead;
  `:slug` to measure one record's distance whatever its rank; `:query_vector`
  to reuse one embedding across several types (as `hybrid/3` accepts) instead
  of embedding the query here; plus `:actor` / `:authorize?` / `:tenant`.
  """
  @spec semantic_neighbors(module() | atom() | Ash.Query.t(), String.t(), keyword()) ::
          {:ok, [neighbor()]} | {:error, term()}
  def semantic_neighbors(type, query, opts \\ []) when is_binary(query) do
    query = Limits.cut_search(query)
    read_opts = Keyword.take(opts, [:actor, :authorize?, :tenant])
    locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()

    action =
      if Keyword.get(opts, :published, false),
        do: :search_semantic_published,
        else: :search_semantic

    type
    |> neighbor_base()
    |> neighbor_slug(Keyword.get(opts, :slug))
    |> Ash.Query.limit(Keyword.get(opts, :limit, 20))
    |> Ash.Query.set_context(semantic_context(opts))
    |> Ash.Query.for_read(action, %{query: query, locale: locale})
    |> Ash.read(read_opts)
    |> case do
      {:ok, rows} -> {:ok, Enum.map(rows, &neighbor_row/1)}
      error -> error
    end
  end

  @doc "The old spelling of `semantic_neighbors/3`."
  @deprecated "Use semantic_neighbors/3 instead"
  @spec semantic_neighbours(module() | atom() | Ash.Query.t(), String.t(), keyword()) ::
          {:ok, [neighbor()]} | {:error, term()}
  def semantic_neighbours(type, query, opts \\ []) when is_binary(query),
    do: semantic_neighbors(type, query, opts)

  defp neighbor_base(%Ash.Query{} = query), do: query
  defp neighbor_base(type), do: type |> search_resource() |> Ash.Query.new()

  defp neighbor_slug(query, nil), do: query
  defp neighbor_slug(query, slug), do: Ash.Query.filter(query, slug == ^slug)

  defp neighbor_row(row) do
    %{
      id: row.id,
      slug: row.slug,
      locale: row.locale,
      title: row.title,
      distance: row.semantic_distance
    }
  end

  # Resolve what to search: a registered content type (compiled → its
  # resource; dynamic → the shared entry tier) or a resource module as-is.
  defp search_resource(resource) when resource in [KilnCMS.CMS.Entry], do: resource

  defp search_resource(type) do
    case KilnCMS.CMS.ContentTypes.get(type) do
      %{source: :dynamic} -> KilnCMS.CMS.Entry
      %{resource: resource} when not is_nil(resource) -> resource
      nil when is_atom(type) -> type
    end
  end

  @doc """
  Every content resource a cross-content search sweeps: the compiled types from
  the registry (core and project domains alike — never a hardcoded module list)
  plus `Entry`, the shared tier backing dynamic types, which deliberately isn't
  in `ContentTypes.all/0`.

  Public because it is also the set `KilnCMS.Search.SchemaCheck` holds the
  database to: a resource in here whose table has no `search_vector` column is
  a resource whose keyword leg cannot run.
  """
  @spec content_resources() :: [module()]
  def content_resources do
    Enum.map(KilnCMS.CMS.ContentTypes.all(), & &1.resource) ++ [KilnCMS.CMS.Entry]
  end

  # Run a keyword leg, containing the one failure that is a *deployment* fact
  # rather than a fault in the query.
  #
  # `search_vector` is trigger-maintained in the database, not an Ash attribute
  # (`KilnCMS.Migrations.add_search_vector/1`), so a content type whose table
  # never got its own migration has no such column and the leg raises
  # `undefined_column` — for every query, on every surface. `global/2` sweeps
  # every registered type, so ONE half-migrated type used to take the entire
  # site search down with it: the other types' hits, the media and taxonomy
  # sections, the facets, all of it (#295).
  #
  # Contained, that type still answers from its semantic and fuzzy legs and
  # every other section is untouched. The failure stays loud where loudness
  # buys something — an error in the log per query, and `mix kiln.search.check`
  # failing the build *before* the deploy — instead of only where it costs
  # visitors. Every other error still raises: an empty result set must never be
  # how a caller learns their query was broken.
  #
  # Every leg that reads the column — keyword, any-term, Han — runs inside
  # one call (`keyword_legs/4`), so its absence empties them all and is
  # logged once, not once per leg. `empty` is what the caller gets instead.
  defp without_search_vector(resource, empty, fun) do
    fun.()
  rescue
    error ->
      if missing_search_vector?(error) do
        Logger.error("""
        Search: #{inspect(resource)} has no `search_vector` column, so its keyword \
        leg cannot run and this query answered without it. Add the migration:

            defmodule KilnCMS.Repo.Migrations.AddSearchVector do
              use Ecto.Migration
              import KilnCMS.Migrations

              def up, do: add_search_vector("#{table_name(resource)}")
              def down, do: drop_search_vector("#{table_name(resource)}")
            end

        `mix kiln.search.check` reports every table in this state.\
        """)

        empty
      else
        reraise error, __STACKTRACE__
      end
  end

  # The keyword leg, and its any-term relaxation when the full match is
  # sparse, and the Han leg for a query holding Han: `{all_terms, any_term,
  # han}`. AND is the primary semantics and stays untouched — a precise query with enough hits never runs the OR, and a
  # one-word query has nothing to relax (its OR *is* its AND, so the leg
  # would re-count the same hits). `:search_any` takes the same arguments
  # as `:search`, filters included, so the relaxation narrows exactly as the
  # full match does.
  #
  # With `rank_keys?`, each loads the `ts_rank` it is ordered by, which
  # `global/2` ranks every section's hits by together (`@global_rank_legs`).
  defp keyword_legs(resource, query, args, read_opts, rank_keys?) do
    rank_args = %{locale: args.locale, query: query}
    rank_load = fn calc -> if rank_keys?, do: [{calc, rank_args}], else: [] end
    keyword = run_leg(resource, :search, args, read_opts, %{}, rank_load.(:search_rank))

    relaxed =
      if multi_word?(query) and length(keyword) < @relaxed_fallback_threshold do
        run_leg(resource, :search_any, args, read_opts, %{}, rank_load.(:search_rank_any))
      else
        []
      end

    han =
      if KilnCMS.Search.HanGrams.han?(query),
        do:
          run_leg(
            resource,
            :search_han,
            args,
            read_opts,
            %{},
            if(rank_keys?, do: [han_rank: %{query: query}], else: [])
          ),
        else: []

    {keyword, relaxed, han}
  end

  defp multi_word?(query), do: query |> String.split() |> length() > 1

  # The `:synonym` leg: every alternate wording of the query through the
  # legs that read wording, each at `@synonym_factor` of its own weight. No
  # alternates (a site without rules, or `synonyms: []`), no reads.
  defp synonym_legs(resource, args, read_opts, opts) do
    opts
    |> Keyword.get_lazy(:synonyms, fn -> Synonyms.alternates(args.query, read_opts[:tenant]) end)
    |> Enum.flat_map(fn alternate ->
      args = %{args | query: Limits.cut_search(alternate)}

      keyword =
        without_search_vector(resource, [], fn -> run_leg(resource, :search, args, read_opts) end)

      [
        {:synonym, keyword, @synonym_factor},
        {:synonym, run_leg(resource, :search_title, args, read_opts),
         @title_weight * @synonym_factor},
        {:synonym, run_leg(resource, :search_alias, args, read_opts),
         @title_weight * @synonym_factor}
      ]
    end)
  end

  # The compound leg (`:search_compound`): the query's rewrites — a name's
  # words joined or split the way the site writes them, against its name
  # terms (`KilnCMS.Search.NameTerms`) — matched against the title and the
  # flagged name fields, at the title leg's weight: a record the query names
  # as `huangqi` is named as surely as by `huang qi`. A query with nothing to
  # join or split has no rewrites, and the leg does not run. A sweep hands
  # its rewrites down in `:name_variants`, made once for every section.
  defp compound_leg(resource, query, args, read_opts, opts) do
    case Keyword.get_lazy(opts, :name_variants, fn -> name_variants(query, read_opts) end) do
      [] ->
        []

      variants ->
        {rewrites, spans} = Enum.unzip(variants)

        compound_args =
          args |> Map.delete(:query) |> Map.merge(%{variants: rewrites, spans: spans})

        run_leg(resource, :search_compound, compound_args, read_opts)
    end
  end

  defp name_variants(query, read_opts) do
    NameTerms.variants(query, NameTerms.dictionary(Keyword.get(read_opts, :tenant)))
  end

  defp table_name(resource) do
    AshPostgres.DataLayer.Info.table(resource) || "<table>"
  rescue
    _ -> "<table>"
  end

  # The alias and compound legs prefilter on `name_lexemes`, a generated
  # column the `Content` macro declares (`custom_statements`). An overlay
  # type whose migration has not been generated yet lacks it; its two legs
  # answer empty, with the reason in the log, rather than failing the search.
  defp without_name_lexemes(resource, fun) do
    fun.()
  rescue
    error ->
      if missing_column?(error, "name_lexemes") do
        Logger.error("""
        Search: #{inspect(resource)} has no `name_lexemes` column, so its alias and \
        compound legs cannot run and this query answered without them. Run \
        `mix ash.codegen` and migrate: the column is declared by `use KilnCMS.CMS.Content`.\
        """)

        []
      else
        reraise error, __STACKTRACE__
      end
  end

  # Ash wraps the Postgrex error, and how deeply depends on the action, so this
  # reads the rendered message rather than pattern-matching a nesting that
  # varies. Both markers are required: the column is only *this* problem when
  # the database says it does not exist.
  defp missing_search_vector?(error), do: missing_column?(error, "search_vector")

  defp missing_column?(error, column) do
    message = Exception.message(error)

    message =~ column and (message =~ "undefined_column" or message =~ "does not exist")
  rescue
    _ -> false
  end

  # Rerank fused results by a stronger (query, doc) relevance model, falling back
  # to the fused order if the reranker errors. A reranked hit carries the
  # score its new order came from — the reranker's under `:replace`, the
  # blend under `{:rrf, k}` (`KilnCMS.Search.RerankOrder`): the score's
  # contract (`hit_score/1`) is "the number this order came from", and a
  # caller sorting reranked sections against each other by their RRF scores
  # would quietly undo the reranking.
  #
  # An empty section never reaches the model: with the ask scope on, a sweep
  # runs one `hybrid/3` per registered content type and most of them match
  # nothing, and the Bumblebee adapter's batched run of zero documents is an
  # error it would rescue and pay for anyway.
  @spec rerank(String.t(), [hit()], RerankOrder.mode()) :: [hit()]
  defp rerank(_query, [], _mode), do: []

  defp rerank(query, hits, mode) do
    case rerank_scores(query, hits) do
      {:ok, scores} -> RerankOrder.order(hits, scores, mode)
      :error -> hits
    end
  end

  # One reranker call over `hits`. `:error` for anything the order cannot be
  # built from — the adapter's `{:error, _}`, or a score list that does not
  # pair one score with each hit — which every caller answers by keeping the
  # fused order.
  defp rerank_scores(query, hits) do
    docs = Enum.map(hits, fn {record, _score, _legs} -> rerank_text(record) end)

    case reranker().scores(query, docs) do
      {:ok, scores} when length(scores) == length(hits) -> {:ok, scores}
      _error -> :error
    end
  end

  @doc """
  Reranks records that already came out of `hybrid/3` or `global/2` — a
  caller's own merge of several sections — in **one** reranker call, and
  returns them in the new order carrying the new score (`hit_score/1`); their
  legs are fusion's, unchanged.

  `records` must be in fused order: `{:rrf, k}` reads each one's fused rank
  from its position, and the pin holds pinned records at it. This is the
  union stage `KilnCMS.Ask` runs (#1937); a section of `hybrid/3` is
  reranked by its `rerank: true` instead. Options:

    * `:mode` — `:replace` or `{:rrf, k}` (default `rerank_mode/0`).
    * `:pin` — hold every record the query names (legs `:title` or `:alias`)
      at its fused position, `KilnCMS.Search.RerankOrder.pin/3` (default
      `false`).

  When the reranker fails, the records come back exactly as given — fused
  order, fused scores — so nothing downstream mixes the two scales. Each
  record needs the fields `rerank_text/1` reads; a whole record, as
  `KilnCMS.Ask` reads them, has them.
  """
  @spec rerank_records(String.t(), [struct()], keyword()) :: [struct()]
  def rerank_records(query, records, opts \\ []) when is_binary(query) and is_list(records) do
    query = Limits.cut_search(query)
    hits = Enum.map(records, &{&1, hit_score(&1) || 0.0, hit_legs(&1)})

    with [_ | _] <- hits,
         {:ok, scores} <- rerank_scores(query, hits) do
      reordered = RerankOrder.order(hits, scores, Keyword.get(opts, :mode, rerank_mode()))

      if Keyword.get(opts, :pin, false),
        do: hits |> RerankOrder.pin(reordered, &rerank_key/1) |> Enum.map(&attach_hit/1),
        else: Enum.map(reordered, &attach_hit/1)
    else
      _empty_or_failed -> records
    end
  end

  # Records from several content types meet in one list; an id is unique
  # within a type, and the type keeps two tables' ids apart.
  defp rerank_key(record), do: {record.__struct__, record.id}

  @doc """
  The text the reranker reads for `record` (#1938): its title, then the text
  it is found by — `search_text`, the denormalized plain text the keyword leg
  matches and the embedding is computed over; failing that the `passage`
  calc (a query-focused extract of that same text, when the caller loaded
  it); failing that the `excerpt`. Capped at `rerank_text_limit/0`
  characters; the model's tokenizer cuts it at the window either way.

  It was the title and the excerpt. A content type whose substance lives in
  searchable custom fields has no excerpt, so the cross-encoder judged the
  query against the title alone and scored "Huang Lian" at logit −8.1 for
  "intensely bitter and cold" — +4.7 with its text. On the golden set behind
  #1938, reranking on title + excerpt cut r@10 from the fused 0.851 to
  0.667; on title + `search_text` it held 0.808 and raised MRR above fused.
  """
  @spec rerank_text(map()) :: String.t()
  def rerank_text(%{title: title} = record) do
    body =
      Enum.find_value([:search_text, :passage, :excerpt], fn field ->
        case Map.get(record, field) do
          text when is_binary(text) and text != "" -> text
          _absent -> nil
        end
      end)

    text = if body, do: "#{title} — #{body}", else: to_string(title)
    String.slice(text, 0, rerank_text_limit())
  end

  @doc """
  Global **hybrid** search across content types, media, and taxonomy,
  returning sectioned results:
  `%{pages: [...], posts: [...], entries: [...], media: [...], categories: [...],
  tags: [...], tag_groups: [...]}`.

  Every content section fuses the keyword and semantic legs (RRF via
  `hybrid/3`), so meaning-based matches surface everywhere search is offered —
  the public `/search` page, the editor palette, the search API — and degrade
  to keyword-only when semantic search is disabled. With reranking on, each
  section's fused results are reordered by the reranker and carry its score.

  ## `:rerank`

  Whether the content sections are reranked. Omitted, the global switch
  decides (`rerank?/0`) — every surface reranks or none does. `rerank: true`
  reranks this sweep whatever the switch says, and `rerank: false` never
  does. The override exists for one caller: `KilnCMS.Ask` passes its own
  verdict (`KilnCMS.Ask.rerank?/0`), so a deployment can rerank the bounded
  candidate set behind a `/api/ask` question without paying cross-encoder
  inference on every keystroke of the editor palette and every public search.
  Nothing here checks that a reranker is loaded: the switches that enable a
  scope are the switches that start the model (`KilnCMS.Application`), and a
  reranker that fails degrades the sweep to fused order.

  `:rerank_mode` says how each reranked section combines the reranker's order
  with its fused one (default `rerank_mode/0`; `KilnCMS.Search.RerankOrder`).
  Reranking here is **per section**; `KilnCMS.Ask` can instead pass `rerank:
  false` and rerank its merged union once (`rerank_records/3`).

  Content sections are locale-scoped (via `:locale`, default configured);
  media and taxonomy are keyword/trigram-only and locale-agnostic (no
  embeddings). **One section per compiled content type**, keyed by the type's
  plural (`:pages`, `:posts`, …) — discovered from `ContentTypes.all/0`, so a
  type a plugin/project registers on `:content_domains` joins global search
  with no core edit (its table must carry the shared `search_vector`
  column + trigger, or its keyword leg raises — see #295). `entries` spans
  every admin-defined dynamic type
  (D17), each record carrying the `type_name` calc for labeling/linking. Read
  options (`:actor`, `:authorize?`) pass through; `:limit` caps each section
  (default 10). Pass `highlight: true` to load the `highlight` snippet calc on
  the content sections (rendered escape-safely via
  `KilnCMS.Search.Highlight.to_safe_html/1`), and/or `passage: true` to load
  the `passage` calc — the longer, mark-free excerpt a reader answers *from*
  rather than clicks on, which is what `KilnCMS.Ask` cites. `:filters` (see
  `hybrid/3`) narrows the content sections — media and taxonomy don't carry
  facets — and `:select` (see `hybrid/3`) the attributes their records are
  read with. `explain: true` (see `hybrid/3`) attaches `hit_explain/1` to
  every content hit, its leg ranks the ones taken over every section.

  Every content hit carries its fused score and legs (`hit_score/1`,
  `hit_legs/1`), and the scores are comparable across sections — one `k`,
  one set of leg weights, and the distance and `ts_rank` legs ranked over
  every requested content section at once (#2175) — so a caller that wants
  the strongest hits *overall* can sort the sections' records together. A
  sweep therefore runs in two rounds: every section's legs, then every
  section's fusion.

  The taxonomy sections come from `KilnCMS.CMS.Taxonomy.searchable/0` — one per
  taxonomy resource, so adding one joins global search with no edit here. They
  were a literal two-element list, which is how `tag_groups` came to be absent
  from every search surface without anything failing (#530); `searchable/0` is
  the contract, and callers that enumerate sections should read it rather than
  restate the keys.

  ## `:synonyms`

  The site's synonym rules (`KilnCMS.CMS.SearchSynonym`) are read once per
  sweep and every content section searches the same alternate wordings (see
  `hybrid/3`). A caller that reports them — `/api/search`'s `also_searched` —
  reads them first with `KilnCMS.Search.Synonyms.alternates/2` and passes them
  in, so the report and the search cannot disagree; `synonyms: []` turns
  expansion off.

  ## `:sections`

  By default every section runs. Pass `sections: [...]` to run only the ones
  the caller will actually read — each section is a full `Ash.read!` holding a
  DB connection, and three callers were paying for `media`, `categories`,
  `tags` and `tag_groups` on every call and discarding them (#960).

      Search.global(query, sections: Search.content_sections())

  `content_sections/0` is derived, so prefer it to a literal list: it keeps
  meaning "the content sections" when a type is registered. **Sections not
  asked for are absent from the result**, not empty — "you did not ask" and
  "there were no matches" are different answers, and a `KeyError` is the right
  way to learn you asked for the wrong thing. An unrecognised key raises.

  ## `:budget`

  Milliseconds the sweep may take, default `query_budget/0`; `:infinity`
  waits for every leg. Legs the budget cut off are dropped from the fusion,
  and `global/2` does not say which — `global_report/2` does.
  """
  @spec global(String.t(), keyword()) :: %{optional(atom()) => [struct()]}
  def global(query, opts \\ []) when is_binary(query), do: global_report(query, opts).sections

  @typedoc """
  What `global_report/2` answers: the sections `global/2` returns, the legs
  the budget cut off (`%{section => [leg]}`, empty when nothing was), and
  how long each part took in microseconds, in the order the sweep ran them.
  """
  @type report() :: %{
          sections: %{optional(atom()) => [struct()]},
          partial: %{optional(atom()) => [atom()]},
          timings: [{atom(), non_neg_integer()}]
        }

  @doc """
  `global/2`, and what it would not say: whether the budget (`:budget`,
  `query_budget/0`) cut the sweep short, and where the time went.

  `:partial` names, per section, what did not contribute: a content leg
  (`:keyword` — both keyword legs — `:title`, `:alias`, `:fuzzy`, `:semantic`,
  `:block`, `:tag`), `:rerank` for a section left in fused order, or
  `:section` for a media or taxonomy section that had not answered. A query
  embedding that missed its share of the budget shows as `:semantic`,
  `:block` and `:tag` in every content section. A leg that ran and found
  nothing, or that does not apply (semantic search off, a facet filter), is
  not partial. `:partial` is empty when the sweep finished.

  `:timings` is `[{name, microseconds}]`: `:embed` (the query embedding),
  each leg summed over the content sections — `:fuzzy` without `:gate`, the
  term-evidence gate (`term_gate/0`), timed apart after it and present only
  when some section ran it (the gate on and the keyword leg empty) — `:fuse`
  (fusion, the relevance floor and the read of the kept hits) and `:rerank`
  summed the same way,
  then `:total`, the sweep's wall time. The sections run concurrently, so a
  summed leg can exceed `:total`. `GET /api/search` sends these as its
  `Server-Timing` header.
  """
  @spec global_report(String.t(), keyword()) :: report()
  def global_report(query, opts \\ []) when is_binary(query) do
    query = Limits.cut_search(query)
    started = System.monotonic_time(:microsecond)
    budget = Keyword.get(opts, :budget, query_budget())
    deadline = Budget.deadline(budget)

    {embed_micros, {query_vector, embedded}} =
      :timer.tc(fn -> budgeted_query_vector(query, Budget.deadline(Budget.half(budget))) end)

    # `:tenant` scopes the multitenant content legs to the request's org (#336).
    read_opts = Keyword.take(opts, [:actor, :authorize?, :tenant])
    locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()
    limit = Keyword.get(opts, :limit, 10)

    snippet_args = %{query: query, locale: locale}

    {tags_micros, nearest_tags} =
      :timer.tc(fn ->
        sweep_nearest_tags(query_vector, read_opts[:tenant], Keyword.get(opts, :filters, %{}))
      end)

    content_load =
      Enum.flat_map([:highlight, :passage], fn calc ->
        if Keyword.get(opts, calc, false), do: [{calc, snippet_args}], else: []
      end)

    hybrid_opts =
      read_opts ++
        [
          locale: locale,
          limit: limit,
          # The scope verdict — see `:rerank` in the doc. This was a literal
          # `true`, and the config switch lived inside `hybrid/3` instead.
          rerank: Keyword.get(opts, :rerank, rerank?()),
          # And how a reranked section combines the two orders — `KilnCMS.Ask`
          # passes its own (`KilnCMS.Ask.rerank_mode/0`), as it does the scope.
          rerank_mode: Keyword.get(opts, :rerank_mode, rerank_mode()),
          filters: Keyword.get(opts, :filters, %{}),
          select: Keyword.get(opts, :select),
          explain: Keyword.get(opts, :explain, false),
          # Every section's legs load what they rank by (`global_ranks/1`).
          rank_keys: true,
          # Embed the query ONCE for the whole sweep. Every section below runs
          # a semantic leg, and each would otherwise embed this same string
          # itself — one identical embedding per registered content type, the
          # dominant cost of a global search by a wide margin. Within half
          # the budget (`budgeted_query_vector/2`).
          query_vector: query_vector,
          # And the tag leg's nearest tags: the same vector, the same site,
          # so the same answer for every section (`tag_leg/5`).
          nearest_tags: nearest_tags,
          # Likewise the compound leg's rewrites: one dictionary read for
          # the sweep, not one per section.
          name_variants: name_variants(query, read_opts),
          # And read the site's synonyms ONCE (A7): every content section
          # searches the same alternates.
          synonyms:
            Keyword.get_lazy(opts, :synonyms, fn ->
              Synonyms.alternates(query, read_opts[:tenant])
            end)
        ]

    # Section key per compiled type — `ct.section` is the plural atom minted
    # at compile time by the `Content` macro. A plural colliding with a
    # reserved section below would be overwritten by the merge — same family
    # of collisions `ContentTypes.path_segment/2` guards public URLs against.
    compiled =
      Enum.map(KilnCMS.CMS.ContentTypes.all(), fn ct ->
        {ct.section, {:content, ct.resource, [load: content_load] ++ hybrid_opts}}
      end)

    fixed =
      [
        # One section across every dynamic type. `type_name` (an expression
        # calc, so it doesn't run TypeDefinition's editor-only read policy for
        # anonymous callers) labels each hit with its dynamic type.
        {:entries,
         {:content, KilnCMS.CMS.Entry, [load: [:type_name | content_load]] ++ hybrid_opts}},
        # Media and taxonomy are org-scoped like content (epic #336), so the
        # `:tenant` in `read_opts` narrows these sections too.
        {:media,
         fn -> section(KilnCMS.CMS.MediaItem, :search, %{query: query}, read_opts, limit, []) end},
        # Taxonomy (name/description, typo-tolerant) — matched categories, tags and
        # tag groups, so editors and headless frontends can jump to filtered
        # listings. Driven off `Taxonomy.searchable/0` rather than a literal list:
        # this was two entries hard-coded here, which is how `TagGroup` came to be
        # unfindable in search without anything failing (#530).
        Enum.map(KilnCMS.CMS.Taxonomy.searchable(), fn {key, resource} ->
          {key, fn -> section(resource, :search, %{query: query}, read_opts, limit, []) end}
        end)
      ]
      |> List.flatten()

    (compiled ++ fixed)
    |> select_sections(Keyword.get(opts, :sections))
    |> run_global(query, deadline, embedded)
    |> then(fn report ->
      total = System.monotonic_time(:microsecond) - started
      report = %{report | timings: add_tag_lookup(report.timings, tags_micros, nearest_tags)}
      %{report | timings: [{:embed, embed_micros}] ++ report.timings ++ [{:total, total}]}
    end)
  end

  # The tag leg's nearest tags for a whole sweep — `[]` when the leg sits
  # out (off, no vector, a facet filter), which every section then reads as
  # "no tags".
  defp sweep_nearest_tags(vector, tenant, filters) do
    if tag_leg?() and is_list(vector) and Map.take(filters, @facet_filters) == %{},
      do: nearest_tags(vector, tenant),
      else: []
  end

  # The one lookup is the tag leg's time, as it was when every section made
  # its own: added to the leg's sum when the leg ran.
  defp add_tag_lookup(timings, micros, [_ | _]) do
    if Keyword.has_key?(timings, :tag),
      do: Keyword.update!(timings, :tag, &(&1 + micros)),
      else: timings
  end

  defp add_tag_lookup(timings, _micros, []), do: timings

  # The query embedding, inside `deadline` — half the sweep's budget, so a
  # serving that is slow to answer still leaves the other legs time to run.
  # `:cut` is a missed deadline; an embedder that fails is not partial, the
  # sweep just has no semantic legs (`global_query_vector/1`).
  defp budgeted_query_vector(query, :infinity), do: {global_query_vector(query), :ok}

  #
  # A cut embedding still runs in the serving, so the embeddings searches have
  # in flight are capped (`embed_slots/0`) — past that, a search
  # skips its semantic legs at once rather than queueing behind the ones the
  # budget already gave up on (`KilnCMS.Search.Budget.within_slots/4`).
  defp budgeted_query_vector(query, deadline) do
    embed = fn -> global_query_vector(query) end

    with true <- semantic?(),
         {:ok, vector} <- Budget.within_slots(:embed, embed_slots(), deadline, embed) do
      {vector, :ok}
    else
      false -> {:unavailable, :ok}
      _timeout_or_busy -> {:unavailable, :cut}
    end
  end

  # The legs that read the query vector — what a cut embedding costs each
  # content section.
  @vector_legs [:semantic, :block, :tag]

  # Two rounds. The first collects every content section's legs
  # (`collect_legs/4`) alongside the media and taxonomy sections, which are
  # done after it; the second fuses each content section at ranks taken over
  # all of them (`global_ranks/1`), so `1 / (k + rank)` means the same in
  # every section and `hit_score/1` can be sorted across them (#2175).
  #
  # The budget's deadline bounds the first round (`KilnCMS.Search.Budget.run/3`): a
  # content section it cuts off is fused from the legs it had finished, and
  # a media or taxonomy section is empty. The second round reads the kept
  # hits whatever the clock says — a search with no records to show is not a
  # partial result — but its reranker runs only inside what is left.
  defp run_global(sections, query, deadline, embedded) do
    outcomes = run_first_round(sections, query, deadline)

    {content, plain} =
      Enum.split_with(sections, &match?({_key, {:content, _resource, _opts}}, &1))

    collected =
      Map.new(content, fn {key, {:content, resource, opts}} ->
        case outcomes[key] do
          {:done, collected} -> {key, collected}
          {:cut, ran} -> {key, assemble_legs(leg_context(resource, query, opts), ran)}
        end
      end)

    ranks = global_ranks(collected)

    fused =
      collected
      |> sweep_evidence()
      |> Enum.map(fn {key, c} -> {key, fn -> fuse_legs(c, ranks[key], deadline) end} end)
      |> run_sections()

    plain_results =
      Map.new(plain, fn {key, _run} ->
        case outcomes[key] do
          {:done, records} -> {key, records}
          {:cut, _ran} -> {key, []}
        end
      end)

    %{
      sections: Map.merge(plain_results, Map.new(fused, fn {key, {hits, _}} -> {key, hits} end)),
      partial: partial(collected, fused, embedded, Enum.filter(plain, &cut?(outcomes, &1))),
      timings: sweep_timings(collected, fused)
    }
  end

  # `shared` is where the sections share the gate's terms (`gate_terms/1`).
  # Public: each section may run in a task of its own.
  defp run_first_round(sections, query, deadline) do
    shared = :ets.new(:gate_terms, [:public])

    try do
      sections
      |> Enum.map(fn
        {key, {:content, resource, opts}} ->
          opts = Keyword.put(opts, :gate_terms, shared)
          {key, fn sweep -> collect_legs(resource, query, opts, sweep) end}

        {key, run} ->
          {key, fn _sweep -> run.() end}
      end)
      |> Budget.run(deadline,
        concurrency: section_concurrency(),
        stall_timeout: @section_timeout,
        grace: cut_grace()
      )
    after
      :ets.delete(shared)
    end
  end

  defp cut?(outcomes, {key, _run}), do: match?({:cut, _}, outcomes[key])

  defp partial(collected, fused, embedded, cut_plain) do
    vector_legs = if embedded == :cut, do: @vector_legs, else: []

    content =
      for {key, c} <- collected,
          missing = Enum.uniq(c.missing ++ vector_legs ++ elem(fused[key], 1).missing),
          missing != [],
          into: %{},
          do: {key, Enum.filter(@leg_order ++ [:rerank], &(&1 in missing))}

    Enum.into(cut_plain, content, fn {key, _run} -> {key, [:section]} end)
  end

  # Each leg's time summed over the sections, in `@leg_order` with the
  # term-evidence gate after `:fuzzy`, then fusion's. A name no section
  # timed is left out, so `:gate` appears only when some section ran it.
  @timing_order Enum.flat_map(@leg_order, fn
                  :fuzzy -> [:fuzzy, :gate]
                  leg -> [leg]
                end)

  defp sweep_timings(collected, fused) do
    sum = fn timings, name ->
      timings |> Enum.map(&Map.get(&1, name)) |> Enum.reject(&is_nil/1) |> Enum.sum()
    end

    legs = Enum.map(Map.values(collected), & &1.timings)
    fuses = Enum.map(Map.values(fused), &elem(&1, 1).timings)

    for(leg <- @timing_order, Enum.any?(legs, &Map.has_key?(&1, leg)), do: {leg, sum.(legs, leg)}) ++
      for name <- [:fuse, :rerank],
          Enum.any?(fuses, &Map.has_key?(&1, name)),
          do: {name, sum.(fuses, name)}
  end

  @doc """
  The section keys that hold **content** — one per compiled type, plus
  `:entries` for every dynamic type.

  Derived rather than written out, so a caller asking for "the content
  sections" keeps meaning that when a type is added or a plugin registers one
  (D18). The three callers that want this all used to hardcode the equivalent
  list and then discard the rest of the sweep.
  """
  @spec content_sections() :: [atom()]
  def content_sections, do: Enum.map(KilnCMS.CMS.ContentTypes.all(), & &1.section) ++ [:entries]

  # Every section is a full `Ash.read!` holding a DB connection for its
  # duration, so a caller that reads three of them should not pay for all of
  # them (#960). The fan-out already keys by section, so this is a filter on the
  # thunk list rather than a restructure.
  #
  # #530 is why this stopped being a rounding error: the taxonomy leg became
  # registry-driven, so the discarded cost now grows with each taxonomy resource
  # added rather than being a fixed two queries.
  #
  # An unknown key RAISES rather than being ignored. Ignoring it would answer a
  # sweep missing a section the caller asked for, with nothing failing — which
  # is exactly how `TagGroup` came to be unfindable in search (#530). The
  # message lists what is actually registered, because on an install with
  # plugin-registered types that set is not something the caller can read off
  # the source.
  defp select_sections(sections, nil), do: sections

  defp select_sections(sections, keys) do
    wanted = MapSet.new(keys)
    known = MapSet.new(sections, &elem(&1, 0))

    case wanted |> MapSet.difference(known) |> Enum.sort() do
      [] ->
        Enum.filter(sections, &MapSet.member?(wanted, elem(&1, 0)))

      unknown ->
        raise ArgumentError,
              "unknown search section(s) #{inspect(unknown)}; registered sections are " <>
                "#{inspect(known |> Enum.sort())}"
    end
  end

  # Sections are independent — no section's results affect another's — so
  # they run concurrently rather than one round trip after another, bounded
  # by `section_concurrency/0` (2 since #1712, which measured 4 draining the
  # pool). At 1 they run in the caller's process instead.
  #
  # Each query checks its connection out and back in; nothing here holds one
  # for a whole section or sweep. #1712 tried one `Repo.checkout` around the
  # sweep, to make a search one connection and one wait, and the benchmark
  # answered nearly every request of a ten-client cold run with a 503: a
  # checkout held across the work between queries sits idle while the pool
  # starves — and some of that work needs the pool too (a `Cachex.fetch`
  # fallback runs in Cachex's own process and checks out its own).
  #
  # The sequential sweep has no per-section timeout: each query carries the
  # repo's own, and nothing runs in a task that could wedge on its own.
  #
  # A failing section still takes the whole call down, matching the previous
  # `Ash.read!` behaviour — a search that silently omits a section would be
  # worse than one that errors. (The one exception is a section whose table has
  # no `search_vector` column, contained in `without_search_vector/2`, because
  # that failure is permanent and belongs to one type.)
  #
  # What the concurrent sweep must not do is take the call down
  # *anonymously*. A raise inside a linked task exits the caller with a bare
  # `{exception, stacktrace}`, and the `{:ok, pair}` clause this used to have
  # then met a `{:exit, _}` with a `FunctionClauseError` — burying the real
  # error under a clause failure in the search module. Each section is caught
  # inside its own task instead, so the caller re-raises the actual exception
  # with its original stacktrace; a section that times out is reported by
  # name rather than as a bare exit.
  defp run_sections(sections) do
    case section_concurrency() do
      1 -> Map.new(sections, fn {key, run} -> {key, run.()} end)
      concurrency -> run_sections_concurrently(sections, concurrency)
    end
  end

  defp run_sections_concurrently(sections, concurrency) do
    sections
    |> Task.async_stream(&run_section/1,
      max_concurrency: concurrency,
      timeout: @section_timeout,
      ordered: false,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.into(%{}, &unwrap_section/1)
  end

  defp run_section({key, run}) do
    {key, run.()}
  rescue
    error -> {key, {:section_failed, error, __STACKTRACE__}}
  end

  defp unwrap_section({:ok, {_key, {:section_failed, error, stacktrace}}}),
    do: reraise(error, stacktrace)

  defp unwrap_section({:ok, pair}), do: pair

  defp unwrap_section({:exit, {{key, _run}, reason}}) do
    raise "search section #{inspect(key)} exited: #{inspect(reason)}"
  end

  @doc """
  Facet counts for a query — how many matching documents carry each category
  and each tag, for "Category (12)"-style filter UIs:

      %{categories: [%{id: ..., name: ..., slug: ..., count: 12}, ...],
        tags:       [%{id: ..., name: ..., slug: ..., count: 7}, ...]}

  Sorted by count (name breaks ties). Computed over the policy-respecting
  keyword match set (top #{@facet_scan_cap} matches per content type), so
  anonymous callers only ever count published documents. Locale-scoped like
  the search itself. Counts are for the *unfiltered* query — apply a facet
  and the counts still show the full distribution to switch between.
  """
  @spec facets(String.t(), keyword()) :: %{categories: [map()], tags: [map()]}
  def facets(query, opts \\ []) when is_binary(query) do
    query = Limits.cut_search(query)
    # `:tenant` scopes the multitenant content legs to the request's org (#336).
    read_opts = Keyword.take(opts, [:actor, :authorize?, :tenant])
    locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()

    matches =
      content_resources()
      |> Enum.flat_map(fn resource ->
        # Same containment as the keyword leg: one type missing its
        # `search_vector` migration must not empty every facet on the page.
        without_search_vector(resource, [], fn ->
          resource
          |> Ash.Query.new()
          |> Ash.Query.limit(@facet_scan_cap)
          |> Ash.Query.for_read(:search, %{query: query, locale: locale})
          |> Ash.Query.select([:id, :category_id])
          |> Ash.Query.load(tags: [:id, :name, :slug])
          |> Ash.read!(read_opts)
        end)
      end)

    %{categories: category_facets(matches, read_opts), tags: tag_facets(matches)}
  end

  # Count matches per category id, then resolve names/slugs in one read
  # (taxonomy is world-readable, but go through the policy anyway).
  defp category_facets(matches, read_opts) do
    counts =
      matches |> Enum.map(& &1.category_id) |> Enum.reject(&is_nil/1) |> Enum.frequencies()

    case Map.keys(counts) do
      [] ->
        []

      ids ->
        KilnCMS.CMS.Category
        |> Ash.Query.filter_input(id: [in: ids])
        |> Ash.read!(read_opts)
        |> Enum.map(&%{id: &1.id, name: &1.name, slug: &1.slug, count: counts[&1.id]})
        |> sort_facets()
    end
  end

  # Tags come pre-loaded on the matches, so counting needs no extra read.
  defp tag_facets(matches) do
    matches
    |> Enum.flat_map(& &1.tags)
    |> Enum.group_by(& &1.id)
    |> Enum.map(fn {id, [tag | _] = hits} ->
      %{id: id, name: tag.name, slug: tag.slug, count: length(hits)}
    end)
    |> sort_facets()
  end

  defp sort_facets(facets), do: Enum.sort_by(facets, &{-&1.count, &1.name})

  @doc """
  A "did you mean" suggestion for a query that looks like a typo: the most
  word-similar published title across content types (backed by the same
  trigram machinery as autocomplete), or `nil` when nothing comes close — or
  when a title word matches the query *exactly*, because then the query isn't
  a typo and there's nothing to correct. Callers show it when a search comes
  back sparse (the fuzzy hybrid leg may still have rescued some hits — the
  suggestion then names the corrected term, "showing results for…"-style).
  Read options pass through, so anonymous callers only ever see published
  titles.

  `:category_id` limits the titles to that category's, for a search scoped
  by `?category=` (#2457): a scoped search has no fuzzy leg, so the
  suggestion is its only typo rescue, and one taken from a title outside the
  scope would lead to a search that finds nothing.
  """
  @spec suggest(String.t(), keyword()) :: String.t() | nil
  def suggest(query, opts \\ []) when is_binary(query) do
    query = Limits.cut_search(query)
    # `:tenant` scopes the multitenant content legs to the request's org (#336).
    read_opts = Keyword.take(opts, [:actor, :authorize?, :tenant])
    locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()
    category_id = Keyword.get(opts, :category_id)
    down = String.downcase(query)

    content_resources()
    |> Enum.flat_map(fn resource ->
      resource
      # The title is all a suggestion is made of; the rest of the row is a
      # block tree and an embedding (#1712).
      |> Ash.Query.select([:title])
      |> Ash.Query.for_read(:autocomplete, %{prefix: query, locale: locale})
      |> then(&if(category_id, do: Ash.Query.filter(&1, category_id == ^category_id), else: &1))
      |> Ash.read!(read_opts)
    end)
    |> Enum.map(&{&1.title, best_word_similarity(down, &1.title)})
    |> Enum.filter(fn {title, score} ->
      score >= 0.83 and score < 1.0 and String.downcase(title) != down
    end)
    |> Enum.max_by(&elem(&1, 1), fn -> nil end)
    |> case do
      {title, _score} -> title
      nil -> nil
    end
  end

  # The query's closeness to its best-matching word in a title ("databse" vs
  # "The Database Guide" → jaro("databse", "database")).
  defp best_word_similarity(down_query, title) do
    title
    |> String.downcase()
    |> String.split(~r/[^[:alnum:]]+/u, trim: true)
    |> Enum.map(&String.jaro_distance(down_query, &1))
    |> Enum.max(fn -> 0.0 end)
  end

  @doc """
  Record a user-initiated search for analytics (normalized, privacy-first):
  trimmed + downcased query, its locale, and how many results it returned.
  Fire-and-forget — failures are swallowed so analytics never breaks search, and
  blank queries are ignored.
  """
  @spec record_query(String.t(), non_neg_integer(), keyword()) :: :ok
  def record_query(query, result_count, opts \\ []) when is_binary(query) do
    # Cut as the search itself was: Organize's gaps embed what is recorded.
    normalized = query |> Limits.cut_search() |> String.trim() |> String.downcase()

    if normalized != "" do
      locale = Keyword.get(opts, :locale) || KilnCMS.I18n.default_locale()

      # The recorded query lands in the request's site (epic #336). Strict-
      # tenancy prep (#419): a caller that omits `:tenant` records against the
      # default org explicitly rather than relying on a nil-tenant global write.
      # Written as the system actor `SearchQuery` admits for `record` only
      # (#1659): the searcher is often anonymous, and no person may write one.
      KilnCMS.Analytics.record_search(
        %{query: normalized, locale: locale, result_count: result_count},
        actor: KilnCMS.SystemActor.new(:search),
        tenant: Keyword.get(opts, :tenant) || KilnCMS.Accounts.default_org_id()
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  @doc """
  `record_query/3` off the caller's process: on the shared, bounded
  `KilnCMS.TaskSupervisor`, so a search request neither waits for the upsert
  nor holds a pooled connection while it queues on the `(org, query, locale)`
  row's lock — which every concurrent search for a popular term wants at once
  (#1712). At the supervisor's `max_children` the write is dropped, not
  queued: search analytics under-count a spike rather than slow it down.

  `config :kiln_cms, :async_analytics, false` (the test env) records inline
  instead, so the write stays on the test's SQL sandbox connection.
  """
  @spec record_query_async(String.t(), non_neg_integer(), keyword()) :: :ok
  def record_query_async(query, result_count, opts \\ []) when is_binary(query) do
    if Application.get_env(:kiln_cms, :async_analytics, true) do
      Task.Supervisor.start_child(KilnCMS.TaskSupervisor, fn ->
        record_query(query, result_count, opts)
      end)
    else
      record_query(query, result_count, opts)
    end

    :ok
  end

  @doc """
  Run `fun`, answering `{:error, :unavailable}` instead of raising when a
  query inside it could not reach the database — above all when the pool
  dropped its checkout because the pool was saturated (`connection not
  available and request was dropped from queue`), which is how a node under
  more search traffic than its `POOL_SIZE` serves says so. A database that is
  down reads the same way. Any other error raises.

  So a caller can answer "try again" — `GET /api/search` answers `503` with
  `Retry-After` — rather than the `500` the error used to escape as (#1712).
  Ash wraps a data-layer error in its own, so this reads the chain the way
  `KilnCMS.Firing.Delivery.db_unavailable?/1` does, not the struct alone.
  """
  @spec unless_unavailable((-> result)) :: result | {:error, :unavailable} when result: term()
  def unless_unavailable(fun) when is_function(fun, 0) do
    fun.()
  rescue
    error ->
      if KilnCMS.Firing.Delivery.db_unavailable?(error),
        do: {:error, :unavailable},
        else: reraise(error, __STACKTRACE__)
  end

  defp section(resource, action, params, read_opts, limit, load) do
    resource
    |> Ash.Query.for_read(action, params)
    |> Ash.Query.load(load)
    |> Ash.Query.limit(limit)
    |> Ash.read!(read_opts)
  end

  # Run one search leg via `for_read` so all the action's arguments can be
  # passed (the code interfaces only take `query` positionally).
  # The limit is set before `for_read` so the action's prepare sees it (and the
  # semantic action's disabled branch can still zero it out) — the DB then does
  # the truncation the old post-read `Enum.take/2` did after loading every row.
  # `context` is set before `for_read` so the action's prepares can see it —
  # that is how a precomputed query vector reaches `Content.semantic_sort/1`.
  # The tenant goes to `for_read` too, not only to the read: the alias and
  # compound legs' prepares read the site's flagged names
  # (`KilnCMS.CMS.NameFields`) when the query is built, and a query built
  # without its tenant would be given the default site's.
  defp run_leg(resource, action, args, read_opts, context \\ %{}, load \\ []) do
    resource
    |> Ash.Query.new()
    |> Ash.Query.select(@leg_select)
    |> Ash.Query.load(load)
    |> Ash.Query.limit(@hybrid_candidates)
    |> Ash.Query.set_context(context)
    |> Ash.Query.for_read(action, args, Keyword.take(read_opts, [:tenant]))
    |> Ash.read!(read_opts)
  end

  # Weighted RRF: each `{leg, list, weight}` contributes `weight / (k + rank)`
  # to a record's score; records are deduplicated by id and returned as
  # `{record, score, legs}` sorted by summed score, highest first. Ties (two
  # records each found by one leg at the same rank — every keyword-only
  # rank-1, for instance) keep the order the legs were given in and then the
  # order within the leg, so the fused list is deterministic rather than
  # whatever `Map.values/1` felt like.
  #
  # `ranks` overrides a leg's ranks (`%{leg => %{id => rank}}`, from
  # `global_ranks/1`); a leg it does not name ranks by position in its list.
  @spec reciprocal_rank_fusion([{leg(), [struct()], float()}], pos_integer(), map()) :: [hit()]
  defp reciprocal_rank_fusion(weighted_lists, k, ranks) do
    weighted_lists
    |> Enum.flat_map(fn {leg, list, weight} ->
      list
      |> ranked(Map.get(ranks, leg, %{}))
      |> Enum.map(fn {record, rank} -> {leg, record, weight / (k + rank)} end)
    end)
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {{leg, record, score}, seen}, acc ->
      Map.update(acc, record.id, {record, score, [leg], seen}, fn {existing, total, legs, first} ->
        # A leg that ran several lists (`:synonym`, one per alternate wording
        # and leg) is named once.
        {existing, total + score, Enum.uniq(legs ++ [leg]), first}
      end)
    end)
    |> Map.values()
    |> Enum.sort_by(fn {_record, score, _legs, first} -> {-score, first} end)
    |> Enum.map(fn {record, score, legs, _first} -> {record, score, legs} end)
  end

  # A leg's records at the ranks fusion uses: `leg_ranks`' rank where it
  # names the record, its position in the list where it does not.
  defp ranked(list, leg_ranks) do
    list
    |> Enum.with_index(1)
    |> Enum.map(fn {record, position} -> {record, Map.get(leg_ranks, record.id, position)} end)
  end

  defp cfg(key, default) do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(key, default)
  end
end
