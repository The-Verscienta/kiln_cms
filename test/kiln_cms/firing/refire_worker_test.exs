defmodule KilnCMS.Firing.RefireWorkerTest do
  @moduledoc """
  What keeps a re-fire wave bounded: it stops at a document whose artifacts did
  not change, pending jobs deduplicate with no time window, a hop cap, and a
  priority below editors' saves.

  The production failure this guards: a batch update to ~20 documents in a
  densely cross-referenced catalogue grew the `:firing` queue to 346,794 jobs
  for 1,488 documents, because the unique window stopped deduplicating once
  the queue was a minute behind and the per-path `visited` list re-fired a
  document once per route to it.
  """
  use KilnCMS.DataCase, async: true

  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.{CMS, Firing}
  alias KilnCMS.Firing.{FireWorker, References, RefireWorker}

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "refire-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "refire-#{System.unique_integer([:positive])}"
  defp org, do: KilnCMS.Accounts.default_org_id()
  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp ref_block(target_id, order \\ 0),
    do: %{
      type: :custom,
      content: "see also",
      data: %{"ref" => %{"type" => "page", "id" => target_id}},
      order: order
    }

  # A published page referencing each of `targets`.
  defp page(actor, targets, attrs \\ %{}) do
    blocks =
      targets
      |> Enum.with_index()
      |> Enum.map(fn {id, i} -> ref_block(id, i) end)
      |> KilnCMS.TypedFixtures.typed_blocks()

    %{title: "P", slug: slug(), blocks: blocks}
    |> Map.merge(attrs)
    |> CMS.create_page!(actor: actor)
    |> CMS.publish_page!(actor: actor)
  end

  # When the page's artifacts were last written.
  defp fired_at(id) do
    {:ok, rows} = Firing.artifacts_for(:page, id, authorize?: false)
    rows |> Enum.map(& &1.fired_at) |> Enum.max(DateTime)
  end

  defp origin(id), do: [References.key(:page, id)]

  # Rewrite a stored body so the next fire of `id` produces something else: what
  # a change in a document it embeds does to its artifact.
  defp make_stale(id) do
    from(a in "published_artifacts",
      where: a.document_id == type(^id, Ecto.UUID) and a.surface == "json",
      update: [set: [body: type(^%{"stale" => true}, :map)]]
    )
    |> KilnCMS.Repo.update_all([])
  end

  describe "a wave stops where nothing changed" do
    test "a referrer whose artifact is unchanged does not pass the wave on" do
      actor = admin()
      a = page(actor, [])
      b = page(actor, [a.id])
      c = page(actor, [b.id])
      drain()

      b_before = fired_at(b.id)
      c_before = fired_at(c.id)

      References.invalidate(org(), :page, a.id, origin(a.id))
      assert %{failure: 0} = drain()

      # B is re-fired (it references A); its artifact comes out the same, so C,
      # which references only B, is left alone.
      assert DateTime.after?(fired_at(b.id), b_before)
      assert fired_at(c.id) == c_before
    end

    test "a referrer whose artifact changed passes the wave on" do
      actor = admin()
      a = page(actor, [])
      b = page(actor, [a.id])
      c = page(actor, [b.id])
      drain()

      c_before = fired_at(c.id)
      make_stale(b.id)

      References.invalidate(org(), :page, a.id, origin(a.id))
      assert %{failure: 0} = drain()

      assert DateTime.after?(fired_at(c.id), c_before)
    end

    test "an unchanged public document still reaches a gated referrer" do
      # A public page leaves a `:member` fragment out of its own artifact, so a
      # `:member` page embedding it can change when the public one did not.
      actor = admin()
      a = page(actor, [])
      b = page(actor, [a.id])
      member = page(actor, [b.id], %{audience: :member})
      public = page(actor, [b.id])
      drain()

      member_before = fired_at(member.id)
      public_before = fired_at(public.id)

      References.invalidate(org(), :page, a.id, origin(a.id))
      assert %{failure: 0} = drain()

      assert DateTime.after?(fired_at(member.id), member_before)
      assert fired_at(public.id) == public_before
    end

    test "a dense cyclic graph fires each document a bounded number of times" do
      actor = admin()
      n = 8

      # Every page references every other: the herb catalogue's shape, where
      # the number of distinct paths between two pages is in the thousands.
      pages = for _ <- 1..n, do: CMS.create_page!(%{title: "P", slug: slug()}, actor: actor)

      ids = Enum.map(pages, & &1.id)

      for p <- pages do
        p
        |> CMS.update_page!(
          %{blocks: KilnCMS.TypedFixtures.typed_blocks(Enum.map(ids -- [p.id], &ref_block/1))},
          actor: actor
        )
        |> CMS.publish_page!(actor: actor)
      end

      drain()

      [first | _] = ids
      References.invalidate(org(), :page, first, origin(first))
      %{failure: 0, success: success} = drain()

      # One re-fire per referrer, then at most one pass-through check per edge.
      assert success <= n - 1 + (n - 1) * (n - 2)
    end
  end

  describe "a change made while a refire runs (#3675)" do
    defp move_to(%Oban.Job{id: id}, state, started_ago \\ 0) do
      {1, _} =
        from(j in Oban.Job, where: j.id == ^id)
        |> KilnCMS.Repo.update_all(
          set: [
            state: state,
            attempted_at: DateTime.add(DateTime.utc_now(), -started_ago),
            attempt: 1
          ]
        )
    end

    defp reload(%Oban.Job{id: id}), do: KilnCMS.Repo.get!(Oban.Job, id)

    defp refire_args(id, through \\ nil),
      do: %{
        "org_id" => org(),
        "type" => "page",
        "id" => id,
        "visited" => ["page:x"],
        "through" => through
      }

    test "a refire enqueued while the same one executes is queued, then absorbs the next" do
      args = refire_args(Ecto.UUID.generate())
      running = args |> RefireWorker.new() |> Oban.insert!()
      move_to(running, "executing")

      queued = args |> RefireWorker.new() |> Oban.insert!()
      refute queued.conflict?

      third = args |> Map.put("visited", ["page:y"]) |> RefireWorker.new() |> Oban.insert!()
      assert third.conflict?
      assert third.id == queued.id
    end

    test "the queued refire waits for the running one, pass-through or not" do
      id = Ecto.UUID.generate()
      running = id |> refire_args() |> RefireWorker.new() |> Oban.insert!()
      move_to(running, "executing", 10)

      for through <- [nil, ["public"]] do
        queued = id |> refire_args(through) |> RefireWorker.new() |> Oban.insert!()
        refute queued.conflict?
        move_to(queued, "executing", 1)

        assert {:snooze, _seconds} = RefireWorker.perform(reload(queued))
        move_to(queued, "completed")
      end

      # Another document's refire is not held.
      other = Ecto.UUID.generate() |> refire_args() |> RefireWorker.new() |> Oban.insert!()
      move_to(other, "executing", 1)
      assert :ok = RefireWorker.perform(reload(other))
    end

    test "a target that changes while its referrer's refire runs reaches the referrer" do
      actor = admin()
      a = page(actor, [])
      b = page(actor, [a.id])
      drain()

      # B's refire is running: it read A before A changed again.
      running =
        b.id
        |> refire_args()
        |> Map.put("visited", origin(a.id))
        |> RefireWorker.new()
        |> Oban.insert!()

      move_to(running, "executing", 5)

      References.invalidate(org(), :page, a.id, origin(a.id))

      assert [%{state: "available"}] =
               KilnCMS.Repo.all(
                 from(j in Oban.Job,
                   where:
                     j.worker == "KilnCMS.Firing.RefireWorker" and j.id != ^running.id and
                       fragment("? @> ?", j.args, ^%{"id" => b.id})
                 )
               )
    end
  end

  describe "the production wave's shape (#3674)" do
    # Runs the queued refires one at a time, oldest first, the way a queue that
    # is far behind meets them: every pending job is aged an hour first. Each
    # job is marked executing while it runs, and `while_running` gets a chance
    # to change the world before it does. Returns the ids performed, in order.
    defp run_wave(while_running, performed \\ []) do
      if length(performed) > 2_000, do: flunk("the wave did not end")

      from(j in Oban.Job,
        where: j.worker == "KilnCMS.Firing.RefireWorker" and j.state == "available"
      )
      |> KilnCMS.Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(), -3600)])

      next =
        from(j in Oban.Job,
          where: j.worker == "KilnCMS.Firing.RefireWorker" and j.state == "available",
          order_by: [asc: j.id],
          limit: 1
        )
        |> KilnCMS.Repo.one()

      case next do
        nil ->
          Enum.reverse(performed)

        job ->
          move_to(job, "executing")
          while_running.(job)
          assert :ok = RefireWorker.perform(reload(job))
          move_to(job, "completed")
          run_wave(while_running, [job.args["id"] | performed])
      end
    end

    test "a dense cyclic wave stays bounded with the queue behind and fan-in while refires run" do
      actor = admin()
      n = 8

      pages = for _ <- 1..n, do: CMS.create_page!(%{title: "P", slug: slug()}, actor: actor)
      ids = Enum.map(pages, & &1.id)

      for p <- pages do
        p
        |> CMS.update_page!(
          %{blocks: KilnCMS.TypedFixtures.typed_blocks(Enum.map(ids -- [p.id], &ref_block/1))},
          actor: actor
        )
        |> CMS.publish_page!(actor: actor)
      end

      drain()

      # The worst case for change detection: every document's next fire
      # changes its artifact, so each one passes the wave on in full.
      Enum.each(ids, &make_stale/1)

      # A batch update to a few documents everything references.
      origins = Enum.take(ids, 3)
      for o <- origins, do: References.invalidate(org(), :page, o, origin(o))

      # The first time each document runs, one of its targets changes again
      # under it: the fan-in that arrives while a refire executes.
      seen = :ets.new(:refire_seen, [:set, :public])

      performed =
        run_wave(fn %{args: %{"id" => id}} ->
          if :ets.insert_new(seen, {id}) do
            target = hd(ids -- [id])
            References.invalidate(org(), :page, target, origin(target))
          end
        end)

      runs = Enum.frequencies(performed)

      # Every document is reached, and each runs again after the change that
      # arrived during its first run: that change is not dropped.
      assert Map.keys(runs) |> Enum.sort() == Enum.sort(ids)
      assert Enum.all?(runs, fn {_id, count} -> count >= 2 end)

      # Bounded by documents, not by routes: a document runs once per target
      # fire that reached it at most (n - 1 changed targets plus the fan-in),
      # where the paths of up to four hops between two pages number in the
      # hundreds.
      assert Enum.all?(runs, fn {_id, count} -> count <= 2 * n end), inspect(runs)
      assert length(performed) <= 2 * n * n
    end
  end

  describe "hop cap" do
    test "a job further out than max_hops/0 fires nothing" do
      actor = admin()
      a = page(actor, [])
      drain()
      before = fired_at(a.id)

      far = for i <- 1..RefireWorker.max_hops(), do: "page:#{i}"

      assert :ok =
               perform_job(RefireWorker, %{
                 "org_id" => org(),
                 "type" => "page",
                 "id" => a.id,
                 "visited" => ["page:origin" | far],
                 "through" => nil
               })

      assert fired_at(a.id) == before
    end
  end

  describe "deduplication" do
    # Oban measures a unique period from the pending job's `inserted_at`. With
    # `period: 60`, a job pending for longer no longer counted as a duplicate.
    defp age(job) do
      from(j in Oban.Job, where: j.id == ^job.id)
      |> KilnCMS.Repo.update_all(set: [inserted_at: DateTime.add(DateTime.utc_now(), -3600)])
    end

    test "a refire pending for an hour still absorbs the same refire" do
      args = %{
        "org_id" => org(),
        "type" => "page",
        "id" => Ecto.UUID.generate(),
        "visited" => ["page:x"],
        "through" => nil
      }

      first = args |> RefireWorker.new() |> Oban.insert!()
      age(first)

      second = args |> Map.put("visited", ["page:y"]) |> RefireWorker.new() |> Oban.insert!()
      assert second.conflict?
    end

    test "a fire pending for an hour still absorbs the same fire" do
      args = %{"org_id" => org(), "type" => "page", "id" => Ecto.UUID.generate()}

      first = args |> FireWorker.new() |> Oban.insert!()
      age(first)

      assert (args |> FireWorker.new() |> Oban.insert!()).conflict?
    end

    test "a pending pass-through job does not absorb a refire that must fire" do
      args = %{"org_id" => org(), "type" => "page", "id" => Ecto.UUID.generate()}

      assert %{conflict?: false} =
               args
               |> Map.merge(%{"visited" => [], "through" => []})
               |> RefireWorker.new()
               |> Oban.insert!()

      assert %{conflict?: false} =
               args
               |> Map.merge(%{"visited" => [], "through" => nil})
               |> RefireWorker.new()
               |> Oban.insert!()
    end
  end

  test "refires queue below editors' saves" do
    refire = RefireWorker.new(%{"id" => "x"})
    fire = FireWorker.new(%{"id" => "x"})

    assert refire.changes.priority > Map.get(fire.changes, :priority, 0)
  end
end
