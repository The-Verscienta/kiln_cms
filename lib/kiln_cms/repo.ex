defmodule KilnCMS.Repo do
  use AshPostgres.Repo,
    otp_app: :kiln_cms

  @impl true
  def installed_extensions do
    # Add extensions here, and the migration generator will install them.
    # `vector` (pgvector) backs semantic-search embeddings — see
    # docs/semantic-search-plan.md. Requires the pgvector/pgvector Postgres image.
    # `pg_trgm` backs typo-tolerant autocomplete (trigram similarity on titles).
    # `unaccent` + `KilnCMS.Search.AccentFolding` fold diacritics out of every
    # full-text leg, so "Zusanli" finds "Zúsānlǐ" (#1628).
    # `KilnCMS.Search.HanGrams` indexes Han text as character bigrams, so
    # "吴茱萸" is found inside an unsegmented Chinese sentence (A8).
    # `fuzzystrmatch` gives `KilnCMS.Search.TermEvidence` its bounded edit
    # distance (`levenshtein_less_equal`) against record names.
    [
      "ash-functions",
      "citext",
      "vector",
      "pg_trgm",
      "unaccent",
      KilnCMS.Search.AccentFolding,
      KilnCMS.Search.HanGrams,
      "fuzzystrmatch"
    ]
  end

  @timeout_key {__MODULE__, :timeout}

  @doc """
  Run `fun` with `timeout` milliseconds, rather than the pool's default (15
  seconds), for what it asks of the database from this process. What that
  limits depends on the transaction:

    * **Outside a transaction**, each Ecto or Ash statement gets the limit,
      unless it passes a `timeout:` of its own. `query/3` does not ask for the
      repository's defaults, so a raw statement gets the limit only where it is
      given `statement_options/0`.
    * **A transaction opened inside `fun`** gets the limit for its whole length,
      all its statements together, unless it is given a `timeout:` of its own.
      Ash always gives one to the transaction it opens for an action: the
      action's timeout, or `:infinity` where it has none.
    * **Inside a transaction that is already open**, it changes nothing: that
      transaction's limit applies, and a statement's own `timeout:` is ignored
      too. To limit the statements there, have the database do it, with
      `SET LOCAL statement_timeout` (`KilnCMS.Accounts.Sessions` does).

  It also reaches a write Ash cannot hand a timeout to: an atomic bulk update
  (`strategy: :atomic`) drops the `timeout:` it is given before the statement is
  sent.

  A statement that runs out of time is not sent again. The pool ends one by
  closing its connection, and where the caller sees only that, `DBConnection`
  takes the connection for a lost one and by default sends the statement up to
  three more times, each with the whole `timeout`. So a connection the server
  had closed isn't replaced here either: that is an error for the caller.
  """
  @spec with_timeout(pos_integer(), (-> result)) :: result when result: term()
  def with_timeout(timeout, fun) when is_integer(timeout) and timeout > 0 do
    previous = Process.put(@timeout_key, timeout)

    try do
      fun.()
    after
      if previous, do: Process.put(@timeout_key, previous), else: Process.delete(@timeout_key)
    end
  end

  @impl true
  def default_options(_operation), do: statement_options()

  @doc """
  The options that give a raw `query/3` the limit of the `with_timeout/2` it
  runs in, and none outside one.
  """
  @spec statement_options() :: [timeout: pos_integer(), checkout_retries: 0]
  def statement_options do
    case Process.get(@timeout_key) do
      nil -> []
      timeout -> [timeout: timeout, checkout_retries: 0]
    end
  end

  # Don't open unnecessary transactions
  # will default to `false` in 4.0
  @impl true
  def prefer_transaction? do
    false
  end

  @impl true
  def min_pg_version do
    %Version{major: 16, minor: 0, patch: 0}
  end

  # Two statements, because Postgrex sends one per `query/3` (extended protocol
  # — a semicolon-joined pair is a syntax error, not two settings).
  #
  # `hnsw.max_scan_tuples` is deliberately LEFT AT pgvector's default (20 000).
  # Lowering it caps the one path this change makes expensive — a filtered scan
  # that legitimately matches nothing walks the whole ceiling before concluding
  # it, which on 50 000 rows took an empty-tenant query from ~1 ms to ~80 ms,
  # and `/api/related` is public, anonymous and correctly empty for most
  # documents. But a ceiling is exactly the knob that trades recall back away,
  # and picking a number needs a real corpus to measure recall against; a
  # synthetic one of random high-dimensional vectors has no meaningful
  # "nearest" to lose. Guessing low would reintroduce the silent short list this
  # is fixing. Left at the default, measured, and documented as the knob to
  # reach for — see docs/semantic-search-plan.md.
  #
  # The statements themselves now come from `KilnCMS.Search.VectorScan`, which
  # adds the one knob this comment does not cover: `vector_scan: [ef_search: N]`
  # or `[exact: true]` for measurement runs. Unset, it is the single
  # `SET hnsw.iterative_scan = strict_order` this always sent.

  # Every semantic-search query is a FILTERED approximate search, and pgvector
  # post-filters (#998).
  #
  # The HNSW index is on `embedding` alone and deliberately `all_tenants?: true`
  # — HNSW cannot be multicolumn, so `org_id` cannot be in it and the tenant
  # predicate is always applied to rows the index has already chosen. With
  # `hnsw.iterative_scan = off` (the default) the scan returns `ef_search` (40)
  # candidates once, and every row failing a `WHERE` is simply lost. Measured on
  # 20 000 rows in one org and 3 in another: a search by the small org returned
  # **zero** rows, silently. `not is_nil(embedding)`, `block_type` faceting and
  # `exclude_document_id` narrow it further, and MVCC-invisible tuples act as
  # the same kind of filter — which is why this also read as a test flake.
  #
  # `strict_order`, not `relaxed_order`: callers treat the ordering as meaning
  # something — relevance floors, near-duplicate thresholds, "nearest first" in
  # the docs — so returning approximately-ordered rows would trade a silent
  # recall bug for a silent ranking one. `hnsw.max_scan_tuples` (default 20 000)
  # is what bounds the extra work.
  #
  # Set per connection rather than per query because every HNSW read in this
  # application wants it, and a `SET LOCAL` at each call site is a list to
  # forget to add to. Safe before the extension exists (`ecto.create`, the first
  # migration): Postgres accepts a prefixed GUC it doesn't recognize as a
  # placeholder rather than erroring, so this cannot stop the repo connecting.
  #
  # `super/2` FIRST, and not optional: `AshPostgres.Repo` defines its own
  # `init/2` which injects `:installed_extensions`, `:default_prefix` and the
  # two migration paths, and it is `defoverridable` — so a bare `def init` here
  # replaces it wholesale and silently drops all four. `installed_extensions` is
  # what `AshPostgres.DataLayer.functions/1` gates the vector and trigram
  # function lists on, so losing it makes `vector_cosine_distance/2` and
  # `trigram_similarity/2` unresolvable in any expression that ever tries to use
  # them — on a repo whose own `installed_extensions/0` plainly lists both.
  #
  # The statement list is resolved HERE, once, and carried in the MFA rather
  # than re-read from config on every connect: `init/2` is where the repo's
  # config is final (runtime.exs merged, a mix task's `--exact` written), and
  # `normalize!/1` raising here stops the pool from starting at all — a
  # measurement replica with an unusable `vector_scan:` must not boot onto the
  # default and report approximate numbers as if they were exact.
  #
  # The crypto profile has the last word on the Postgres link here too (#3822):
  # Ecto merges a `DATABASE_URL` query (`?ssl=true`, `?ssl=false`) over `ssl:`
  # after this callback, which would replace the options
  # `config/runtime/prod/database.exs` got from `KilnCMS.Crypto.TLS`. So
  # `KilnCMS.Crypto.TLS.repo_config/1` folds that parameter into `:ssl`, applies
  # the profile, and takes the parameter out of the URL.
  @impl true
  def init(type, config) do
    {:ok, config} = super(type, config)
    config = KilnCMS.Crypto.TLS.repo_config(config)

    statements =
      config
      |> Keyword.get(:vector_scan)
      |> KilnCMS.Search.VectorScan.normalize!()
      |> KilnCMS.Search.VectorScan.statements()

    {:ok,
     Keyword.put_new(
       config,
       :after_connect,
       {__MODULE__, :configure_vector_scan, [statements]}
     )}
  end

  @doc false
  # `after_connect` target. Runs on every checked-out connection, including the
  # sandbox's, so tests exercise the same scan behaviour production does.
  def configure_vector_scan(conn, statements) do
    Enum.each(statements, &Postgrex.query!(conn, &1, []))
  end

  @doc """
  The `{host, database}` this repo is connected to.

  Used by the operator tasks that guard on the target before doing something
  they can't take back (`KilnCMS.Staging.scrub!/1`, `KilnCMS.Beta.provision!/1`).
  Handles both `url:`-style config (prod/staging via `DATABASE_URL`) and
  discrete `database:`/`hostname:` config (dev/test) — reading only the latter
  is how a `DATABASE_URL` deployment ends up guarded against the name `"?"`.
  """
  @spec target() :: {String.t(), String.t()}
  def target do
    config = config()

    case config[:url] do
      url when is_binary(url) ->
        uri = URI.parse(url)
        {uri.host || "?", String.trim_leading(uri.path || "", "/")}

      _ ->
        {to_string(config[:hostname] || "?"), to_string(config[:database] || "?")}
    end
  end
end
