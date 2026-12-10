defmodule KilnCMS.Search.DocumentChunksTest do
  @moduledoc """
  Chunked document embeddings (#1940): with `chunk_long_documents` on, the
  embedding pipeline also embeds the part of a long record's `search_text`
  past the model's window, and the block leg of `hybrid/3` reaches a record
  through its nearest chunk — so a record whose only match is past the window
  is found, and the relevance floor judges it by that chunk.

  The stub embedder here models the one property of a real model the
  feature exists for: it **truncates** — it sees only the first
  `@window_words` words of what it is given, as a real model sees only its
  first window of tokens. A text whose first window mentions the marker
  embeds to a fixed unit vector, every other text to a hash-derived one far
  from it, so "found by its chunk" is a distance of exactly 0.
  """
  # async: false — swaps the global `KilnCMS.Search` app env.
  use KilnCMS.DataCase, async: false

  import KilnCMS.TypedFixtures

  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.Search
  alias KilnCMS.Search.{Chunker, DocumentChunkIndexer}
  alias KilnCMS.SearchIndex

  # `sequence_length: 100` → a 60-word window (`Chunker.words_for/1`).
  @sequence_length 100
  @window_words 60

  # The word that sits past the window, and the query that "means" it — no
  # lexeme in common, so no lexical leg can find the record: only a vector
  # can.
  @marker "quokkamarker"
  @query "small marsupial"

  defmodule TruncatingEmbedder do
    @moduledoc false
    @behaviour KilnCMS.Search.Embedder

    @window_words 60

    @impl true
    def embed(text) do
      seen = text |> String.split() |> Enum.take(@window_words) |> Enum.join(" ")

      if seen =~ "quokkamarker" or seen =~ "small marsupial" do
        # Unit vector: a hash-derived vector below is ≥ ~0.9 from it.
        {:ok, [1.0 | List.duplicate(0.0, 383)]}
      else
        seed = :erlang.phash2(seen)
        {:ok, for(i <- 1..384, do: :math.sin(seed * 1.0e-4 + i))}
      end
    end
  end

  # `TruncatingEmbedder` with the marker on its own axis instead of on axis
  # 0, the unit vector every other test that embeds the marker shares. Rows a test
  # piles up around this axis, even rolled back, stay in the HNSW index as
  # dead entries until a vacuum; on this axis they sit at cosine distance 1
  # from every other test's query, so they crowd no other test's search.
  defmodule OwnAxisEmbedder do
    @moduledoc false
    @behaviour KilnCMS.Search.Embedder

    @window_words 60
    @axis 300

    def axis, do: @axis

    @impl true
    def embed(text) do
      seen = text |> String.split() |> Enum.take(@window_words) |> Enum.join(" ")

      if seen =~ "quokkamarker" do
        {:ok, List.replace_at(List.duplicate(0.0, 384), @axis, 1.0)}
      else
        TruncatingEmbedder.embed(text)
      end
    end
  end

  defmodule FailingEmbedder do
    @moduledoc false
    @behaviour KilnCMS.Search.Embedder
    @impl true
    def embed(_text), do: {:error, :serving_down}
  end

  defp put_search_env(overrides) do
    base = Application.get_env(:kiln_cms, KilnCMS.Search, [])
    Application.put_env(:kiln_cms, KilnCMS.Search, Keyword.merge(base, overrides))
  end

  setup do
    original = Application.get_env(:kiln_cms, KilnCMS.Search, [])
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Search, original) end)

    put_search_env(
      semantic: true,
      embedder: TruncatingEmbedder,
      sequence_length: @sequence_length,
      chunk_overlap: 10,
      chunk_long_documents: true,
      # Chunks are charged to the embedding budget, and the default org's
      # bucket is shared with every other suite in this window: generous
      # here, tightened per test (on a private org) under "the embedding
      # budget" below.
      embedding_per_org_limit: {1_000_000, :timer.hours(1)}
    )

    :ok
  end

  defp uniq, do: System.unique_integer([:positive])
  defp slug, do: "chunk-#{uniq()}"
  defp system, do: KilnCMS.SystemActor.new(:search)

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "chunk-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp org(name) do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: name,
      slug: "#{name}-#{uniq()}",
      status: :active
    })
  end

  # `n` filler words with the marker as the last one — well past a 60-word
  # window for any n much over 60.
  defp long_body(n, marker \\ @marker) do
    filler = Enum.map_join(1..n, " ", &"filler#{rem(&1, 37)}")
    "<p>#{filler} #{marker}</p>"
  end

  defp long_page(admin, opts \\ []) do
    CMS.create_page!(
      %{
        title: "Wildlife notes",
        slug: slug(),
        blocks:
          typed_blocks([
            %{type: :rich_text, content: Keyword.get(opts, :body, long_body(200)), order: 0}
          ])
      },
      Keyword.merge([actor: admin], Keyword.take(opts, [:tenant]))
    )
  end

  defp chunks_of(page, tenant \\ nil) do
    SearchIndex.document_chunk_embeddings_for!(:page, page.id,
      actor: system(),
      tenant: tenant || page.org_id
    )
    |> Enum.sort_by(& &1.chunk_index)
  end

  # A long page that only the `:keyword_any` leg returns, and the query that
  # finds it. Its marker chunk sits 0.1 from the query, inside the 0.2 floor
  # these tests set, and its head vector is far beyond it.
  #
  # Enough documents sit exactly on the query, head and chunk, to fill the
  # semantic and block legs, so the page arrives through `:keyword_any`
  # alone. "zebra" is in no document, so the full keyword leg misses; the
  # marker's lexeme is the any-term match. The query embeds onto `axis`
  # (axis 0, the unit vector, under `TruncatingEmbedder`).
  #
  # With `head_near?: true` the semantic leg returns the page too (#3646):
  # the fillers' heads are moved off the query, and the page's own head sits
  # 0.5 from it — the nearest head, but beyond the floor. Their chunks stay
  # on the query, so the block leg still keeps 50 fillers and not the page.
  defp keyword_any_only_page(admin, axis \\ 0, opts \\ []) do
    on_axis = basis(axis)
    head_near? = Keyword.get(opts, :head_near?, false)
    filler_head = if head_near?, do: basis(axis + 3), else: on_axis
    # Cosine distance 0.1 from `on_axis`.
    near =
      on_axis |> List.replace_at(axis, 0.9) |> List.replace_at(axis + 1, :math.sqrt(1 - 0.81))

    page = long_page(admin)

    fillers =
      for n <- 1..55,
          do: CMS.create_page!(%{title: "filler #{n}", slug: slug()}, actor: admin)

    KilnCMS.DataCase.drain_oban()

    for filler <- fillers do
      Ash.Seed.update!(filler, %{embedding: filler_head, embedded_at: DateTime.utc_now()})

      SearchIndex.create_document_chunk_embedding!(
        [
          %{
            document_type: :page,
            document_id: filler.id,
            chunk_index: 0,
            content_hash: "filler-#{filler.id}",
            embedding: on_axis,
            embedded_at: DateTime.utc_now()
          }
        ],
        actor: system(),
        tenant: filler.org_id
      )
    end

    [chunk | _] = page |> chunks_of() |> Enum.reverse()
    Ash.Seed.update!(chunk, %{embedding: near})

    if head_near? do
      # Cosine distance 0.5 from `on_axis`.
      head = on_axis |> List.replace_at(axis, 0.5) |> List.replace_at(axis + 2, :math.sqrt(0.75))
      Ash.Seed.update!(reload(page), %{embedding: head})
    end

    put_search_env(
      semantic_floor_legs: [:semantic, :block, :tag, :keyword_any],
      semantic_max_distance: 0.2
    )

    {page, "#{@marker} zebra"}
  end

  defp basis(axis), do: List.replace_at(List.duplicate(0.0, 384), axis, 1.0)

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp hit_ids(results), do: Enum.map(results, & &1.id)

  describe "the pipeline" do
    test "a long record gets one row per chunk, each the embedding of its chunk text" do
      page = long_page(user(:admin))
      KilnCMS.DataCase.drain_oban()

      page = reload(page)
      inputs = DocumentChunkIndexer.inputs(page, page.search_text)
      assert length(inputs) >= 2, "premise: the body runs several windows past the first"

      rows = chunks_of(page)
      assert Enum.map(rows, & &1.chunk_index) == Enum.to_list(0..(length(inputs) - 1))

      for {row, input} <- Enum.zip(rows, inputs) do
        # pgvector stores float4, so compare to that precision.
        {:ok, expected} = Search.embed_document(input)

        assert Enum.zip(row.embedding, expected)
               |> Enum.all?(fn {a, b} -> abs(a - b) < 1.0e-6 end)
      end

      # The marker is past the window: the document's own vector never saw it…
      refute page.embedding == [1.0 | List.duplicate(0.0, 383)]
      # …and the last chunk did.
      assert List.last(rows).embedding == [1.0 | List.duplicate(0.0, 383)]
    end

    test "a record the window covers gets no rows" do
      page = long_page(user(:admin), body: "<p>short and sweet</p>")
      KilnCMS.DataCase.drain_oban()
      assert chunks_of(page) == []
    end

    test "turning the knob off writes no chunk row and changes no stored vector" do
      admin = user(:admin)

      put_search_env(chunk_long_documents: false)
      off = long_page(admin, body: long_body(200, "same"))
      KilnCMS.DataCase.drain_oban()
      assert chunks_of(off) == []

      put_search_env(chunk_long_documents: true)
      on = long_page(admin, body: long_body(200, "same"))
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(on) == []

      # The document's own vector is the same either way: chunks are added
      # beside it, never folded into it.
      assert reload(off).embedding == reload(on).embedding

      # And switching it off afterwards leaves the rows a re-embed would
      # otherwise rewrite exactly as they were — nothing is read or written.
      before = chunks_of(on)
      put_search_env(chunk_long_documents: false)

      CMS.update_page!(
        on,
        %{blocks: typed_blocks([%{type: :rich_text, content: "<p>x</p>", order: 0}])},
        actor: admin
      )

      KilnCMS.DataCase.drain_oban()
      assert chunks_of(on) == before
    end

    test "chunks are replaced on re-embed, kept when unchanged, and removed when the text shrinks" do
      admin = user(:admin)
      page = long_page(admin)
      KilnCMS.DataCase.drain_oban()
      first = chunks_of(page)

      # A save that does not touch the text past the window rewrites nothing.
      CMS.update_page!(reload(page), %{slug: slug()}, actor: admin)
      KilnCMS.DataCase.drain_oban()
      page = reload(page)
      assert Enum.map(chunks_of(page), & &1.id) == Enum.map(first, & &1.id)

      # New text past the window: a new set, matching the new inputs.
      CMS.update_page!(
        page,
        %{
          blocks: typed_blocks([%{type: :rich_text, content: long_body(300, "otter"), order: 0}])
        },
        actor: admin
      )

      KilnCMS.DataCase.drain_oban()
      page = reload(page)
      replaced = chunks_of(page)
      inputs = DocumentChunkIndexer.inputs(page, page.search_text)
      assert length(replaced) == length(inputs)
      refute Enum.map(replaced, & &1.content_hash) == Enum.map(first, & &1.content_hash)

      # Shrunk back inside the window: none.
      CMS.update_page!(
        page,
        %{blocks: typed_blocks([%{type: :rich_text, content: "<p>brief</p>", order: 0}])},
        actor: admin
      )

      KilnCMS.DataCase.drain_oban()
      assert chunks_of(page) == []
    end

    test "a failed embed leaves the stored chunks as they were" do
      admin = user(:admin)
      page = long_page(admin)
      KilnCMS.DataCase.drain_oban()
      page = reload(page)
      before = chunks_of(page)

      put_search_env(embedder: FailingEmbedder)

      assert {:error, :serving_down} =
               DocumentChunkIndexer.reindex(page, page.org_id, page.search_text <> " more words")

      assert chunks_of(page) == before
    end

    test "locking a record clears its chunks (#496), whatever the knob says now" do
      admin = user(:admin)
      page = long_page(admin) |> then(&CMS.publish_page!(&1, actor: admin))
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(page) == []

      put_search_env(chunk_long_documents: false)
      CMS.update_page!(reload(page), %{access_password: "shared secret"}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert chunks_of(page) == []
    end

    test "a hard purge removes the chunks; a soft delete keeps them" do
      admin = user(:admin)
      page = long_page(admin)
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(page) == []

      CMS.destroy_page!(reload(page), actor: admin)
      refute chunks_of(page) == []

      trashed =
        KilnCMS.CMS.Page
        |> Ash.Query.for_read(:trashed)
        |> Ash.Query.filter(id == ^page.id)
        |> Ash.read_one!(authorize?: false, tenant: page.org_id)

      CMS.purge_page!(trashed, actor: admin)
      assert chunks_of(page) == []
    end
  end

  describe "the embedding budget" do
    # A private org per test: the org bucket is keyed by org id, so no other
    # test's spend reaches these counts.
    defp spent(org), do: KilnCMS.LLM.Budget.get("search_embedding:org:#{org.id}", :timer.hours(1))

    defp embedding_job(page) do
      %{"org_id" => page.org_id, "resource" => to_string(KilnCMS.CMS.Page), "id" => page.id}
    end

    defp rewrite_past_window(page, admin) do
      CMS.update_page!(
        page,
        %{
          blocks: typed_blocks([%{type: :rich_text, content: long_body(300, "otter"), order: 0}])
        },
        actor: admin,
        tenant: page.org_id
      )
    end

    test "each chunk that reaches the model costs one unit; a reused chunk is free" do
      admin = user(:admin)
      org = org("chunkbudget")
      put_search_env(embedding_unattended_share: 1.0)

      page = long_page(admin, tenant: org)
      KilnCMS.DataCase.drain_oban()
      rows = chunks_of(page, org.id)
      assert length(rows) >= 2
      assert spent(org) == length(rows)

      # Nothing past the window changed: every chunk is reused, nothing charged.
      CMS.update_page!(reload(page), %{slug: slug()}, actor: admin, tenant: org.id)
      KilnCMS.DataCase.drain_oban()
      assert spent(org) == length(rows)
    end

    test "a spent window snoozes the job, charges nothing and leaves the chunks" do
      admin = user(:admin)
      org = org("chunkspent")
      put_search_env(embedding_unattended_share: 1.0)

      page = long_page(admin, tenant: org)
      KilnCMS.DataCase.drain_oban()
      before = chunks_of(page, org.id)
      charged = spent(org)

      # One unit of room left; the rewrite needs several.
      put_search_env(embedding_per_org_limit: {charged + 1, :timer.hours(1)})
      page = rewrite_past_window(reload(page), admin)

      assert {:snooze, seconds} =
               Oban.Testing.perform_job(KilnCMS.Search.EmbeddingWorker, embedding_job(page),
                 repo: KilnCMS.Repo
               )

      assert seconds in 1..3600
      # Refused before charging: a Hammer window counts a refused charge too.
      assert spent(org) == charged
      assert chunks_of(page, org.id) == before
    end

    test "a budget that can never hold the document clears its chunks" do
      admin = user(:admin)
      org = org("chunkdisabled")
      put_search_env(embedding_unattended_share: 1.0)

      page = long_page(admin, tenant: org)
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(page, org.id) == []

      # Share 0: unattended work is off for good, so waiting would never end,
      # and keeping the old chunks would vouch for text the record lost.
      put_search_env(embedding_unattended_share: 0.0)
      page = rewrite_past_window(reload(page), admin)

      assert :ok =
               Oban.Testing.perform_job(KilnCMS.Search.EmbeddingWorker, embedding_job(page),
                 repo: KilnCMS.Repo
               )

      assert chunks_of(page, org.id) == []
    end
  end

  describe "search" do
    # "small marsupial" shares no word with the corpus — that is the point:
    # only a vector can find the record. It is also exactly the query the
    # term-evidence gate (`term_gate/0`) calls junk, so these tests of the
    # chunk vectors run without it.
    setup do
      put_search_env(term_gate: false)
    end

    test "a record whose only match is past the window is found through its chunk" do
      admin = user(:admin)
      page = long_page(admin)
      KilnCMS.DataCase.drain_oban()

      # A floor every hash-derived distance fails: only a distance-0 vector
      # — the chunk that holds the marker — can keep a semantic-only hit.
      put_search_env(semantic_max_distance: 0.05)

      [hit] = Enum.filter(Search.hybrid(:page, @query, actor: admin), &(&1.id == page.id))
      assert :block in Search.hit_legs(hit)
      refute Enum.any?(Search.hit_legs(hit), &(&1 in [:keyword, :keyword_any, :title, :fuzzy]))

      # The block leg runs on chunks alone, too — `block_leg: false` is about
      # block rows.
      put_search_env(block_leg: false)
      assert page.id in hit_ids(Search.hybrid(:page, @query, actor: admin))

      # Off: the document's head vector is all the floor has, and it fails.
      put_search_env(chunk_long_documents: false)
      refute page.id in hit_ids(Search.hybrid(:page, @query, actor: admin))
    end

    test "an any-term hit no semantic leg returned is judged by its chunk too (#1936)" do
      # With `:keyword_any` among the floor legs, a hit only the any-term
      # relaxation found is measured for the floor by a lookup of its own
      # distances. That lookup must read the chunks as the block leg does,
      # or a late-passage match is judged by the head vector that never saw
      # it — the blind spot the floor-legs docs send operators here to close.
      admin = user(:admin)
      {page, query} = keyword_any_only_page(admin)

      # The premise is that the 55 fillers fill both vector legs, so the page
      # arrives through `:keyword_any` alone. Whether a leg is a sequential
      # scan (exact) or an HNSW walk (approximate) is the planner's call, and
      # it changes with the table statistics the rest of the suite leaves.
      # An HNSW walk among the dead entries rolled-back tests leave on the
      # marker axis can miss a few fillers, and then the semantic leg reaches
      # the page's own far head vector: a hit that leg returned is judged by
      # its head, not its chunk, and is floored (#3624). HNSW serves only
      # ordered index scans, so this makes every vector read exact for the
      # rest of the sandbox transaction, as `KilnCMS.Search.VectorScan`'s
      # exact mode does.
      Repo.query!("SET LOCAL enable_indexscan = off")

      kept = Enum.find(Search.hybrid(:page, query, actor: admin, limit: 80), &(&1.id == page.id))
      assert kept, "judged by its chunk (0.1), within the floor"
      assert Search.hit_legs(kept) == [:keyword_any]

      # Its head alone is far beyond 0.2: without chunks the floor drops it.
      put_search_env(chunk_long_documents: false)
      refute page.id in hit_ids(Search.hybrid(:page, query, actor: admin, limit: 80))
    end

    test "an any-term hit the semantic leg also returned is judged by its chunk, not its head (#3646)" do
      # The semantic leg returns the page by its head, 0.5 from the query and
      # beyond the 0.2 floor. The block leg keeps 50 fillers whose chunks sit
      # on the query, so the page's own chunk, 0.1 away, is not among its
      # rows. The floor must still read that chunk for the page: a lexical
      # hit is judged by its nearest section whichever legs returned it.
      admin = user(:admin)
      {page, query} = keyword_any_only_page(admin, 0, head_near?: true)

      # Exact vector reads, so neither leg's premise rests on an HNSW walk
      # (see the #1936 test above).
      Repo.query!("SET LOCAL enable_indexscan = off")

      kept = Enum.find(Search.hybrid(:page, query, actor: admin, limit: 80), &(&1.id == page.id))
      assert kept, "judged by its chunk (0.1), within the floor"
      assert Enum.sort(Search.hit_legs(kept)) == [:keyword_any, :semantic]

      # Its head alone is beyond the floor: without chunks the floor drops it.
      put_search_env(chunk_long_documents: false)
      refute page.id in hit_ids(Search.hybrid(:page, query, actor: admin, limit: 80))
    end

    # Drops `document_chunk_embeddings`' btree indexes inside the sandbox, an
    # ACCESS EXCLUSIVE lock until rollback: run alone, in the `:table_lock`
    # pass (`test/test_helper.exs`).
    @tag :table_lock
    test "the floor finds the hit's own chunk however many rows sit nearer the query (#2814)" do
      # The lookup used to be a nearest-first read filtered to the hit's id,
      # which the HNSW index may serve. That walk stops after
      # `hnsw.max_scan_tuples` rows, so with that many chunks nearer the
      # query than the hit's own, its chunk never came back and the hit was
      # judged by its head. In CI the suite's other marker chunks, which embed
      # exactly onto the query, filled that budget now and then.
      #
      # Here 500 chunks of another type sit on the query, nearer than the
      # hit's own, and the cap is lowered below that. The btree indexes on the
      # document's id are dropped and sequential and bitmap scans turned off,
      # so a nearest-first read has only the HNSW index left, as on a large
      # site where the planner prefers it. The query has an axis of its own
      # (`OwnAxisEmbedder`), so the crowd's dead index entries crowd no other
      # test.
      put_search_env(embedder: OwnAxisEmbedder)
      axis = OwnAxisEmbedder.axis()
      admin = user(:admin)
      {page, query} = keyword_any_only_page(admin, axis)

      Repo.query!(
        "INSERT INTO document_chunk_embeddings " <>
          "(org_id, document_type, document_id, chunk_index, content_hash, embedding, embedded_at) " <>
          "SELECT $1::uuid, 'post', gen_random_uuid(), 0, 'crowd', $2, now() " <>
          "FROM generate_series(1, 500)",
        [Ecto.UUID.dump!(page.org_id), Pgvector.new(basis(axis))]
      )

      # Both undone with the test's sandbox transaction.
      for index <-
            ~w(document_chunk_embeddings_doc_lookup_index document_chunk_embeddings_doc_chunk_index),
          do: Repo.query!("DROP INDEX #{index}")

      for setting <- [
            "hnsw.max_scan_tuples = 100",
            "enable_seqscan = off",
            "enable_bitmapscan = off"
          ],
          do: Repo.query!("SET LOCAL #{setting}")

      kept = Enum.find(Search.hybrid(:page, query, actor: admin, limit: 80), &(&1.id == page.id))
      assert kept, "judged by its chunk (0.1), within the floor"
      assert Search.hit_legs(kept) == [:keyword_any]
    end

    test "the floor judges by min(head, chunk): a chunk beyond the floor does not rescue" do
      admin = user(:admin)
      # The marker is not in the text at all — every chunk is hash-derived.
      page = long_page(admin, body: long_body(200, "nothing"))
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(page) == []

      put_search_env(semantic_max_distance: 0.05)
      refute page.id in hit_ids(Search.hybrid(:page, @query, actor: admin))
    end

    test "another org's chunks are neither readable nor searchable" do
      admin = user(:admin)
      a = org("chunka")
      b = org("chunkb")

      page_b = long_page(admin, tenant: b)
      KilnCMS.DataCase.drain_oban()
      refute chunks_of(page_b, b.id) == []

      {:ok, vector} = Search.embed_query(@query)

      assert SearchIndex.nearest_document_chunk_embeddings!(
               %{vector: vector, document_type: :page},
               actor: system(),
               tenant: a.id
             ) == []

      assert SearchIndex.document_chunk_embeddings_for!(:page, page_b.id,
               actor: system(),
               tenant: a.id
             ) ==
               []

      put_search_env(semantic_max_distance: 0.05)

      refute page_b.id in hit_ids(Search.hybrid(:page, @query, tenant: a, authorize?: false))
      assert page_b.id in hit_ids(Search.hybrid(:page, @query, tenant: b, authorize?: false))
    end
  end

  describe "policies — the indexer writes, editors and the system read" do
    defp row_attrs do
      %{
        document_type: :page,
        document_id: Ash.UUID.generate(),
        chunk_index: 0,
        content_hash: String.duplicate("a", 64),
        embedding: [1.0 | List.duplicate(0.0, 383)],
        embedded_at: DateTime.utc_now()
      }
    end

    defp org_id, do: KilnCMS.Accounts.default_org_id()

    test "only the search system actor may write a row" do
      for actor <- [nil, user(:viewer), user(:editor), user(:admin)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 SearchIndex.create_document_chunk_embedding(row_attrs(),
                   actor: actor,
                   tenant: org_id()
                 )
      end

      assert {:ok, row} =
               SearchIndex.create_document_chunk_embedding(row_attrs(),
                 actor: system(),
                 tenant: org_id()
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               SearchIndex.destroy_document_chunk_embedding(row,
                 actor: user(:admin),
                 tenant: org_id()
               )

      assert :ok =
               SearchIndex.destroy_document_chunk_embedding(row,
                 actor: system(),
                 tenant: org_id()
               )
    end

    test "the system and editors read the index; a viewer or anonymous caller does not" do
      {:ok, row} =
        SearchIndex.create_document_chunk_embedding(row_attrs(),
          actor: system(),
          tenant: org_id()
        )

      read = fn actor ->
        SearchIndex.document_chunk_embeddings_for!(:page, row.document_id,
          actor: actor,
          tenant: org_id()
        )
      end

      assert [%{id: id}] = read.(system())
      assert id == row.id
      assert [_] = read.(user(:editor))
      assert read.(user(:viewer)) == []
      assert read.(nil) == []
    end
  end

  test "the test's window is the chunker's" do
    # Keeps the stub's truncation and the chunker's arithmetic in step.
    assert Chunker.words_for(@sequence_length) == @window_words
  end
end
