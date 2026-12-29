defmodule KilnCMS.Search.QueryBudgetTest do
  @moduledoc """
  `global/2` inside `query_budget/0` (#2166): a slow embedding or reranker
  costs its own legs, not the request, and `global_report/2` says what was
  cut. The scheduler's own cases are in `KilnCMS.Search.BudgetTest`.
  """
  # async: false — toggles the global `KilnCMS.Search` app env.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Search
  alias KilnCMS.Search.Budget
  alias KilnCMS.Test.SearchHold

  defmodule SlowEmbedder do
    @behaviour KilnCMS.Search.Embedder

    @impl true
    def embed(text) do
      SearchHold.hold(:budget_test_delay)
      seed = :erlang.phash2(text)
      {:ok, for(i <- 1..384, do: :math.sin(seed * 1.0e-4 + i))}
    end
  end

  defmodule SlowReranker do
    @behaviour KilnCMS.Search.Reranker

    @impl true
    def scores(_query, docs) do
      SearchHold.hold(:budget_test_rerank_delay)
      {:ok, docs |> Enum.with_index() |> Enum.map(fn {_doc, i} -> i * 1.0 end)}
    end
  end

  defp put_search_env(overrides) do
    base = Application.get_env(:kiln_cms, KilnCMS.Search, [])
    Application.put_env(:kiln_cms, KilnCMS.Search, Keyword.merge(base, overrides))
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "qb-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  setup do
    original = Application.get_env(:kiln_cms, KilnCMS.Search, [])

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Search, original)
      Application.delete_env(:kiln_cms, :budget_test_delay)
      Application.delete_env(:kiln_cms, :budget_test_rerank_delay)
    end)

    # A separate callback, so a slow call that never lets go cannot stop
    # the config above from being put back.
    SearchHold.release_on_exit()

    # Sections run one at a time unless a test sets 2 itself (#3149, #1348).
    # This module is `async: false`, so the sandbox is shared and every
    # section task reaches the test's one connection through its ownership
    # proxy. At 2, two section tasks wait on that connection at once, and on
    # a loaded host the proxy drops a waiter queued past `queue_target * 2`:
    # a `DBConnection.ConnectionError` ("dropped from queue"), not a budget
    # failure. At 1 the sections run in the test's process, so there is no
    # second waiter, and `Budget.within_slots` still holds the reranker to
    # its budget. The `for concurrency <- [1, 2]` loops below set 2 where
    # fan-out is part of what they test.
    put_search_env(semantic: true, embedder: SlowEmbedder, section_concurrency: 1)
    admin = admin()

    page = CMS.create_page!(%{title: "budgeted alpha", slug: "qb-page"}, actor: admin)
    CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    %{admin: admin, page: page}
  end

  test "an embedding that misses its half of the budget costs only the vector legs",
       %{admin: admin, page: page} do
    Application.put_env(:kiln_cms, :budget_test_delay, 30_000)

    # Core's own sections, not `Search.content_sections/0`: every section
    # must finish its keyword legs inside the half of the budget the
    # embedding leaves, one at a time at concurrency 1. An overlay that
    # registers a dozen more content types makes that a test of its section
    # count on a slow runner, not of how an embedding miss is charged.
    #
    # A budget of seconds, not milliseconds (#2553): a keyword leg still
    # querying after the deadline and `cut_grace` (1 s in test, #2614) is
    # killed mid-query, and in the SQL sandbox that takes down the test's
    # shared connection, so every later read fails with an `OwnershipError`.
    # Under a loaded suite 400 ms cut the keyword legs as well as the
    # embedding. The 6 s bound below leaves room for budget and grace.
    sections = [:pages, :posts, :entries]

    # The pass at 2 keeps the queue-drop exposure the setup avoids (#3149):
    # its section tasks share the test's connection, so a loaded host can
    # still fail it with a `DBConnection.ConnectionError`. It stays because
    # nothing else shows a fanned-out sweep fitting the half of the budget a
    # missed embedding leaves: `BudgetDbTest` and `SearchApiPoolTest` run
    # sections at 2, but not through `global_report/2` with an embedding miss.
    for concurrency <- [1, 2] do
      put_search_env(section_concurrency: concurrency, query_budget: 3_000)

      {micros, report} =
        :timer.tc(fn -> Search.global_report("alpha", actor: admin, sections: sections) end)

      # The keyword legs answered...
      assert Enum.map(report.sections.pages, & &1.id) == [page.id]
      # ...the request did not wait for the embedder's thirty seconds...
      assert micros < 6_000_000, "took #{div(micros, 1000)} ms at concurrency #{concurrency}"
      # ...the embedding was given up at half the budget, not all of it...
      embed = report.timings[:embed]
      assert embed >= 1_400_000 and embed < 3_000_000, "embed took #{div(embed, 1000)} ms"
      # ...and every swept content section says which legs it went without.
      for section <- sections do
        assert report.partial[section] == [:semantic, :block, :tag]
      end

      refute Map.has_key?(report.partial, :media)
    end
  end

  test "a budget already spent answers every section empty, and says so", %{admin: admin} do
    # With or without a grace: past the deadline nothing starts, so there is
    # nothing for a grace to wait for (#2614).
    for concurrency <- [1, 2], grace <- [0, 1_000] do
      put_search_env(section_concurrency: concurrency, cut_grace: grace)

      report = Search.global_report("alpha", actor: admin, budget: 0)

      assert Enum.all?(report.sections, fn {_section, hits} -> hits == [] end)

      for section <- Search.content_sections() do
        assert report.partial[section] == [
                 :keyword,
                 :title,
                 :alias,
                 :compound,
                 :synonym,
                 :fuzzy,
                 :semantic,
                 :block,
                 :tag
               ]
      end

      for {section, _resource} <- KilnCMS.CMS.Taxonomy.searchable() do
        assert report.partial[section] == [:section]
      end

      assert report.partial[:media] == [:section]
    end
  end

  test "a reranker slower than the budget leaves the fused order", %{admin: admin, page: page} do
    # Seconds, for the reason the embedding-miss test above gives (#2553).
    put_search_env(reranker: SlowReranker, query_budget: 3_000)
    Application.put_env(:kiln_cms, :budget_test_rerank_delay, 30_000)

    # Core's sections only, for the reason the embedding-miss test above
    # gives: an overlay's extra content types make this a test of the
    # section count on a slow runner.
    {micros, report} =
      :timer.tc(fn ->
        Search.global_report("alpha",
          actor: admin,
          rerank: true,
          sections: [:pages, :posts, :entries]
        )
      end)

    assert Enum.map(report.sections.pages, & &1.id) == [page.id]
    assert micros < 6_000_000

    # Pages, and only on its rerank: the slow reranker cost that leg alone.
    # The other sections' legs are not pinned (#3465): they share the one
    # deadline, and on a loaded host the first round can spend all of it and
    # cut some of their legs (seen: `entries: [:semantic, :block, :tag]`).
    # They have no hits, though, so none of them ever misses a rerank (#3630).
    assert report.partial.pages == [:rerank]

    for section <- [:posts, :entries] do
      refute :rerank in Map.get(report.partial, section, [])
    end
  end

  test "a section with no hits misses no rerank, even fused past the deadline",
       %{admin: admin, page: page} do
    # Seconds, for the reason the embedding-miss test above gives (#2553).
    # No semantic leg: it can return a record whatever the query, and the
    # section that matches nothing must stay empty.
    put_search_env(reranker: SlowReranker, query_budget: 3_000, semantic: false)
    Application.put_env(:kiln_cms, :budget_test_rerank_delay, 30_000)

    post = CMS.create_post!(%{title: "budgeted omega", slug: "qb-post"}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()

    # At concurrency 1 (the setup's pin) the second round fuses the sections
    # one after another, in the order a map of their keys iterates in. That
    # order follows the atoms and can differ between runs, so the query
    # matches whichever section fuses first: its reranker holds until the
    # deadline, and the other, which matches nothing, fuses after it (#3630).
    {{full, query, hit_id}, empty} =
      case Map.keys(Map.new(pages: nil, posts: nil)) do
        [:pages, :posts] -> {{:pages, "alpha", page.id}, :posts}
        [:posts, :pages] -> {{:posts, "omega", post.id}, :pages}
      end

    {micros, report} =
      :timer.tc(fn ->
        Search.global_report(query, actor: admin, rerank: true, sections: [:pages, :posts])
      end)

    # The deadline was spent before the empty section fused...
    assert micros >= 3_000_000, "took #{div(micros, 1000)} ms"
    assert Enum.map(report.sections[full], & &1.id) == [hit_id]
    assert report.sections[empty] == []
    # ...the section with a hit missed its rerank and says so...
    assert report.partial[full] == [:rerank]
    # ...and the one with nothing to rerank is not partial for it.
    refute :rerank in Map.get(report.partial, empty, [])
  end

  test "a budget already spent reports no rerank for the sections it emptied",
       %{admin: admin} do
    put_search_env(reranker: SlowReranker)

    report = Search.global_report("alpha", actor: admin, budget: 0, rerank: true)

    for section <- Search.content_sections() do
      assert report.sections[section] == []
      refute :rerank in report.partial[section]
    end
  end

  describe "query embeddings in flight (embed_slots/0)" do
    # Other searches' embeddings, still in the serving until the test ends.
    defp hold_embed_slots(count), do: Enum.each(1..count, fn _ -> hold_embed_slot() end)

    defp hold_embed_slot do
      test_pid = self()

      embed = fn ->
        send(test_pid, {:embedding, self()})
        receive do: (:finish -> :ok)
      end

      {:ok, holder} =
        Task.start(fn -> Budget.within_slots(:embed, 100, Budget.deadline(30_000), embed) end)

      assert_receive {:embedding, worker}, 1_000

      on_exit(fn ->
        ref = Process.monitor(holder)
        send(worker, :finish)
        assert_receive {:DOWN, ^ref, :process, _pid, _reason}, 1_000
      end)
    end

    test "a serving compiled for one query still takes overlapping searches", %{admin: admin} do
      put_search_env(batch_size: 1)
      hold_embed_slots(3)

      report = Search.global_report("alpha", actor: admin, sections: [:pages])

      assert report.partial == %{}
      assert :semantic in Keyword.keys(report.timings)
    end

    test "a search that finds every slot taken skips only its vector legs", %{admin: admin} do
      put_search_env(batch_size: 1, embed_slots: 2)
      hold_embed_slots(2)

      report = Search.global_report("alpha", actor: admin, sections: [:pages])

      assert report.partial == %{pages: [:semantic, :block, :tag]}
      assert [_hit] = report.sections.pages
    end

    test "defaults to the batch, and to at least 4" do
      put_search_env(batch_size: 1)
      assert Search.embed_slots() == 4

      put_search_env(batch_size: 16)
      assert Search.embed_slots() == 16
    end
  end

  test "a sweep that finishes is not partial, and accounts for its time", %{admin: admin} do
    report = Search.global_report("alpha", actor: admin)

    assert report.partial == %{}

    assert report.sections ==
             Search.global("alpha", actor: admin)
             |> then(&Map.take(&1, Map.keys(report.sections)))

    names = Keyword.keys(report.timings)
    assert List.first(names) == :embed
    assert List.last(names) == :total
    assert :keyword in names and :semantic in names and :fuse in names
    assert Enum.all?(report.timings, fn {_name, micros} -> is_integer(micros) and micros >= 0 end)
  end

  describe "the term-evidence gate's time (#3760)" do
    test "a query with no keyword hit times the gate apart from the fuzzy leg",
         %{admin: admin} do
      report = Search.global_report("zzqqxx vbnmwq", actor: admin, sections: [:pages])

      names = Keyword.keys(report.timings)
      # Its own entry, straight after the fuzzy step it ran in: `:fuzzy`
      # counts the trigram reads alone.
      assert [:fuzzy, :gate] == Enum.drop_while(names, &(&1 != :fuzzy)) |> Enum.take(2)
      assert is_integer(report.timings[:gate]) and report.timings[:gate] >= 0
      # The gate is not a leg: a finished sweep is not partial for it.
      assert report.partial == %{}
    end

    test "a keyword hit leaves the gate unrun, so it is not timed",
         %{admin: admin, page: page} do
      report = Search.global_report("alpha", actor: admin, sections: [:pages])

      assert Enum.map(report.sections.pages, & &1.id) == [page.id]
      assert Keyword.has_key?(report.timings, :fuzzy)
      refute Keyword.has_key?(report.timings, :gate)
    end

    test "with the gate off there is no gate time", %{admin: admin} do
      put_search_env(term_gate: false)

      report = Search.global_report("zzqqxx vbnmwq", actor: admin, sections: [:pages])

      assert Keyword.has_key?(report.timings, :fuzzy)
      refute Keyword.has_key?(report.timings, :gate)
    end

    test "a budget already spent reports the gate neither timed nor partial",
         %{admin: admin} do
      report = Search.global_report("zzqqxx vbnmwq", actor: admin, budget: 0)

      refute Keyword.has_key?(report.timings, :gate)
      refute Enum.any?(report.partial, fn {_section, cut} -> :gate in cut end)
    end
  end

  test "budget: :infinity waits for a slow embedding", %{admin: admin} do
    Application.put_env(:kiln_cms, :budget_test_delay, 300)
    put_search_env(query_budget: 50)

    report = Search.global_report("alpha", actor: admin, budget: :infinity)

    assert report.partial == %{}
  end
end
