defmodule KilnCMS.Backups.RetentionTest do
  @moduledoc """
  `Retention.plan/4` (#2219), pure: which units of a hand-built inventory are
  kept, which go, and why. The effectful side (scan, import, fail closed, the
  last look before a delete) is in `RetentionRunTest`.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.{Artifact, Retention}
  alias KilnCMS.Backups.Retention.Policy
  alias KilnCMS.Types.UnknownAtom

  @now 2_000_000_000
  @day 86_400
  @k 14
  @policy Policy.legacy(@k)

  ## Builders

  defp ago(days), do: @now - round(days * @day)

  defp file(name, role, part, days, opts) do
    %{
      name: name,
      role: role,
      part: part,
      type: Keyword.get(opts, :type, :regular),
      size: Keyword.get(opts, :size, 10),
      mtime: ago(days)
    }
  end

  # A db unit: the dump and its sidecar, `days` old.
  defp db(stamp, days, opts \\ []) do
    dump = file("kiln-db-#{stamp}.dump", :data, nil, days, Keyword.get(opts, :dump, []))

    sidecar =
      file(Artifact.sidecar_name(:db, stamp), :sidecar, nil, days, opts[:sidecar] || [])

    files = if Keyword.get(opts, :sidecar?, true), do: [dump, sidecar], else: [dump]
    unit(stamp, :db, files, opts)
  end

  # A media unit: the single archive (`parts: 1`, the default) or `parts`
  # numbered parts plus the sidecar. `part_opts` overrides one part's file opts.
  defp media(stamp, days, opts \\ []) do
    total = Keyword.get(opts, :parts, 1)
    skip = Keyword.get(opts, :missing, [])
    part_opts = Keyword.get(opts, :part_opts, %{})

    data =
      if total == 1 do
        [file("kiln-media-#{stamp}.tar.gz", :data, nil, days, Map.get(part_opts, 1, []))]
      else
        for i <- 1..total, i not in skip do
          file(Artifact.part_name(stamp, i), :data, i, days, Map.get(part_opts, i, []))
        end
      end

    sidecar? = Keyword.get(opts, :sidecar?, true)

    sidecar =
      file(Artifact.sidecar_name(:media, stamp), :sidecar, nil, days, opts[:sidecar] || [])

    extra = Keyword.get(opts, :extra, [])

    unit(stamp, :media, data ++ extra ++ if(sidecar?, do: [sidecar], else: []), opts)
  end

  defp unit(stamp, kind, files, opts) do
    %{
      stamp: stamp,
      kind: kind,
      files: files,
      partials: Enum.map(Keyword.get(opts, :partials, []), &ago/1)
    }
  end

  defp inventory(units, opts) do
    %{
      units: Map.new(units, &{{&1.stamp, &1.kind}, &1}),
      markers: MapSet.new(Keyword.get(opts, :markers, [])),
      work: MapSet.new(Keyword.get(opts, :work, [])),
      strays: Keyword.get(opts, :strays, [])
    }
  end

  defp ok_run(kinds, origin \\ :app, verified \\ true),
    do: %{
      status: :succeeded,
      origin: origin,
      artifacts: Enum.map(kinds, &%{kind: &1, verified: verified})
    }

  defp run_with(status, kinds \\ [:db, :media]),
    do: %{status: status, origin: :app, artifacts: Enum.map(kinds, &%{kind: &1, verified: true})}

  defp plan(units, runs \\ %{}, opts \\ []),
    do: Retention.plan(inventory(units, opts), runs, Keyword.get(opts, :policy, @policy), @now)

  defp with_reasons(plan), do: Map.merge(plan, reasons(plan))

  # `%{{stamp, kind} => reason}` for the kept and the deleted.
  defp reasons(%{delete: delete, keep: keep}) do
    %{
      delete: Map.new(delete, &{{&1.stamp, &1.kind}, &1.reason}),
      keep: Map.new(keep, &{{&1.stamp, &1.kind}, &1.reason})
    }
  end

  @a "20260101-000000"
  @b "20260201-000000"
  @c "20260301-000000"
  @d "20260401-000000"

  describe "age (the legacy policy)" do
    test "expired?/3 is find -mtime +K: at least K + 1 whole days" do
      refute Retention.expired?(ago(@k + 1) + 1, @k, @now)
      assert Retention.expired?(ago(@k + 1) - 1, @k, @now)
      refute Retention.expired?(ago(@k + 0.9), @k, @now)
    end

    test "a recorded unit just inside K + 1 days stays; just past it goes" do
      runs = %{@a => ok_run([:db]), @b => ok_run([:db]), @c => ok_run([:db])}

      units = [
        db(@a, @k + 1.01),
        db(@b, @k + 0.99),
        # The newest, so neither of the others is protected by being newest.
        db(@c, 0)
      ]

      assert %{delete: %{{@a, :db} => {:expired, :keep_days, @k}}, keep: keep} =
               reasons(plan(units, runs))

      assert keep[{@b, :db}] == :keep_days
      assert keep[{@c, :db}] == :newest_verified
    end
  end

  describe "the newest backups of each component" do
    test "the newest verified unit of each kind is kept even when everything is old" do
      runs = Map.new([@a, @b, @c], &{&1, ok_run([:db, :media])})
      units = for s <- [@a, @b, @c], u <- [db(s, 400), media(s, 400)], do: u

      assert %{delete: delete, keep: keep} = reasons(plan(units, runs))
      assert keep == %{{@c, :db} => :newest_verified, {@c, :media} => :newest_verified}
      assert Map.keys(delete) |> Enum.sort() == [{@a, :db}, {@a, :media}, {@b, :db}, {@b, :media}]
    end

    test "a newer complete set from a failed run and the older verified one are both kept" do
      runs = %{
        @a => ok_run([:db]),
        @b => ok_run([:db]),
        @c => %{run_with(:failed) | artifacts: [%{kind: :db, verified: false}]}
      }

      units = [db(@a, 400), db(@b, 400), db(@c, 400)]

      assert %{
               delete: %{{@a, :db} => {:expired, :keep_days, @k}},
               keep: %{{@b, :db} => :newest_verified, {@c, :db} => :newest_complete}
             } = reasons(plan(units, runs))
    end

    test "an app run's unverified artifact is not good; an imported one need not be verified" do
      runs = %{
        @a => ok_run([:db], :app),
        @b => ok_run([:db], :app, false),
        @c => ok_run([:media], :imported, false),
        @d => ok_run([:media], :app, false)
      }

      units = [db(@a, 400), db(@b, 400), media(@c, 400), media(@d, 400)]

      assert %{keep: keep, delete: delete} = reasons(plan(units, runs))
      assert keep[{@a, :db}] == :newest_verified
      assert keep[{@b, :db}] == :newest_complete
      assert keep[{@c, :media}] == :newest_verified
      assert keep[{@d, :media}] == :newest_complete
      assert delete == %{}
    end

    test "an incomplete newer unit protects nothing; the newest complete one is kept" do
      # @c's media has a gap; @b is the newest complete (and nothing is verified).
      units = [media(@a, 400), media(@b, 400), media(@c, 400, parts: 3, missing: [2])]
      runs = Map.new([@a, @b, @c], &{&1, run_with(:failed, [:media])})

      assert %{
               keep: %{{@b, :media} => :newest_complete},
               delete: %{{@a, :media} => _, {@c, :media} => _}
             } = reasons(plan(units, runs))
    end

    test "a verified unit that is not complete on disk is not the newest verified" do
      runs = %{@a => ok_run([:media]), @b => ok_run([:media])}
      units = [media(@a, 400), media(@b, 400, parts: 2, sidecar?: false)]

      assert %{keep: %{{@a, :media} => :newest_verified}, delete: %{{@b, :media} => _}} =
               reasons(plan(units, runs))
    end
  end

  describe "last_good (#2219)" do
    test "is the newest verified stamp of each kind, never a newer complete one" do
      runs = %{
        @a => ok_run([:db, :media]),
        @b => ok_run([:db]),
        @c => %{run_with(:failed) | artifacts: [%{kind: :db, verified: false}]}
      }

      units = [db(@a, 400), media(@a, 400), db(@b, 400), db(@c, 400), media(@c, 1)]

      assert %{last_good: %{db: @b, media: @a}} = plan(units, runs)
    end

    test "is nil for a kind with no verified unit, or none at all" do
      runs = %{@a => run_with(:failed)}

      assert %{last_good: %{db: nil, media: nil}} = plan([db(@a, 400)], runs)
      assert %{last_good: %{db: nil, media: nil}} = plan([])
    end

    test "never names a unit in flight" do
      runs = Map.new([@a, @b], &{&1, ok_run([:db])})

      assert %{last_good: %{db: @a}} = plan([db(@a, 400), db(@b, 0)], runs, work: [@b])
    end
  end

  describe "who may hold the newest slots" do
    test "a run in flight never takes newest complete from the last finished backup" do
      # Every earlier run failed, so nothing is verified; @c is the worker's
      # own run, still running.
      runs = %{
        @a => run_with(:failed),
        @b => run_with(:failed),
        @c => run_with(:running)
      }

      units = [db(@a, 400), db(@b, 400), db(@c, 0)]

      assert %{
               keep: %{{@b, :db} => :newest_complete, {@c, :db} => :in_flight},
               delete: %{{@a, :db} => _}
             } = reasons(plan(units, runs))
    end

    test "a unit in .work never takes newest verified, even with a succeeded run" do
      runs = Map.new([@a, @b, @c], &{&1, ok_run([:db])})

      assert %{
               keep: %{{@b, :db} => :newest_verified, {@c, :db} => :in_flight},
               delete: %{{@a, :db} => _}
             } = reasons(plan([db(@a, 400), db(@b, 400), db(@c, 400)], runs, work: [@c]))
    end

    test "a future-dated or impossible stamp can't hold a slot; it ages as usual" do
      future = "29991231-000000"
      impossible = "20251399-000000"
      runs = Map.new([@a, @b, future, impossible], &{&1, ok_run([:db, :media])})

      units = [
        db(@a, 400),
        db(@b, 400),
        db(future, 400),
        media(@b, 400),
        media(impossible, 400),
        media(future, 3)
      ]

      assert %{keep: keep, delete: delete} = reasons(plan(units, runs))
      assert keep[{@b, :db}] == :newest_verified
      assert keep[{@b, :media}] == :newest_verified
      assert keep[{future, :media}] == :keep_days
      assert Map.keys(delete) |> Enum.sort() == [{impossible, :media}, {@a, :db}, {future, :db}]
    end

    test "plausible_stamp?/2: a real instant, no later than a day ahead" do
      now = DateTime.to_unix(~U[2026-11-08 12:00:00Z])

      assert Retention.plausible_stamp?("20241229-235959", now)
      assert Retention.plausible_stamp?("20240229-000000", now)
      assert Retention.plausible_stamp?("20261109-120000", now)
      refute Retention.plausible_stamp?("20261109-120001", now)
      refute Retention.plausible_stamp?("20250229-000000", now)
      refute Retention.plausible_stamp?("21000229-000000", now)
      refute Retention.plausible_stamp?("20251399-000000", now)
      refute Retention.plausible_stamp?("20250431-000000", now)
      refute Retention.plausible_stamp?("20250101-240000", now)
      refute Retention.plausible_stamp?("20250101-006000", now)
      refute Retention.plausible_stamp?("20250101-000060", now)
      refute Retention.plausible_stamp?("19691231-235959", now)
    end
  end

  describe "recovery points" do
    test "a marker pins every component of its stamp, before any other rule" do
      runs = Map.new([@a, @b], &{&1, ok_run([:db, :media])})
      units = [db(@a, 400), media(@a, 400), db(@b, 0), media(@b, 0)]

      assert %{keep: keep, delete: delete} = reasons(plan(units, runs, markers: [@a]))
      assert keep[{@a, :db}] == :recovery_point
      assert keep[{@a, :media}] == :recovery_point
      assert delete == %{}
    end

    test "a marker on the newest stamp leaves the older units to age as usual" do
      runs = Map.new([@a, @b], &{&1, ok_run([:db])})

      assert %{keep: %{{@b, :db} => :recovery_point}, delete: %{{@a, :db} => _}} =
               reasons(plan([db(@a, 400), db(@b, 400)], runs, markers: [@b]))
    end

    test "an orphan marker (no backup of that stamp) changes nothing" do
      runs = Map.new([@a, @b], &{&1, ok_run([:db])})

      assert %{delete: %{{@a, :db} => _}, keep: %{{@b, :db} => :newest_verified}} =
               reasons(plan([db(@a, 400), db(@b, 400)], runs, markers: [@c]))
    end
  end

  # One a later release recorded with an origin this one doesn't know, as
  # `KnownAtom` loads it, and one a rescan found.
  for {name, origin} <- [{"unknown", %UnknownAtom{value: "elsewhere"}}, {":found", :found}] do
    describe "a foreign set (origin #{name}, #2225, #3838)" do
      @foreign origin

      test "its units are pinned: never deleted, however old" do
        runs = %{@a => ok_run([:db, :media], @foreign), @b => ok_run([:db, :media])}
        units = [db(@a, 400), media(@a, 400), db(@b, 0), media(@b, 0)]

        assert %{keep: keep, delete: delete} = reasons(plan(units, runs))
        assert keep[{@a, :db}] == :foreign
        assert keep[{@a, :media}] == :foreign
        assert delete == %{}
      end

      test "a newer foreign set takes neither newest slot from this installation's backups" do
        # @c is the newest, verified and complete, but foreign: @b stays the
        # newest verified and @a, older still, ages out as usual.
        runs = %{@a => ok_run([:db]), @b => ok_run([:db]), @c => ok_run([:db], @foreign)}

        assert %{
                 keep: %{{@b, :db} => :newest_verified, {@c, :db} => :foreign},
                 delete: %{{@a, :db} => {:expired, :keep_days, @k}},
                 last_good: %{db: @b}
               } = plan([db(@a, 400), db(@b, 400), db(@c, 400)], runs) |> with_reasons()
      end

      test "it counts toward no keep count, and is named in a .hold" do
        policy = %Policy{
          keep_days: @k,
          schedules: [%{id: "s", kinds: [:db], keep_count: 1, keep_days: @k}]
        }

        own = %{trigger: "schedule", scheduled_components: [:db], schedule_ids: ["s"]}

        runs = %{
          @a => Map.merge(ok_run([:db]), own),
          @b => Map.merge(ok_run([:db]), own),
          # The newest by stamp, so neither of the schedule's own is "newest".
          @d => Map.merge(ok_run([:db], @foreign), own),
          @c => Map.put(ok_run([:db]), :trigger, "manual")
        }

        plan = plan([db(@a, 30), db(@b, 30), db(@c, 0), db(@d, 30)], runs, policy: policy)

        # The schedule's one kept backup is its own newest, @b: the newer
        # foreign @d doesn't take the place.
        assert %{
                 keep: %{{@b, :db} => {:keep_count, ["s"]}, {@d, :db} => :foreign},
                 delete: %{{@a, :db} => _}
               } = reasons(plan)

        assert plan.holds.db == [@b, @d]
      end

      test "a unit with no data file left gets no .hold" do
        runs = %{@a => ok_run([:db], @foreign), @b => ok_run([:db])}

        sidecar_only =
          db(@a, 400) |> Map.update!(:files, &Enum.filter(&1, fn f -> f.role == :sidecar end))

        plan = plan([sidecar_only, db(@b, 0)], runs)
        assert plan.holds.db == []
      end

      test "a newer foreign set leaves the newest complete slot to this installation's unit" do
        # @a: old and verified. @b: complete but from a failed run, so not
        # verified. @c: the newest, complete, foreign.
        runs = %{
          @a => ok_run([:db]),
          @b => %{run_with(:failed) | artifacts: [%{kind: :db, verified: false}]},
          @c => ok_run([:db], @foreign)
        }

        assert %{
                 keep: %{
                   {@a, :db} => :newest_verified,
                   {@b, :db} => :newest_complete,
                   {@c, :db} => :foreign
                 },
                 delete: delete
               } = reasons(plan([db(@a, 400), db(@b, 400), db(@c, 400)], runs))

        assert delete == %{}
      end

      test "on a destination: the plan deletes none of it, whatever its record says" do
        key = "dest:nas"
        sent = %{key => %{"status" => "ok"}}

        runs = %{
          @a =>
            ok_run([:db], @foreign)
            |> Map.merge(%{
              dir_id: "dir",
              artifacts: [%{kind: :db, verified: true, destinations: sent, parts: []}]
            }),
          @b => ok_run([:db])
        }

        inventory = Map.put(inventory([db(@a, 400), db(@b, 0)], []), :key, key)
        plan = Retention.destination_plan(inventory, runs, @policy, @now, owners: ["dir"])

        assert plan.delete == []
        assert [%{stamp: @a, reason: :foreign}] = Enum.filter(plan.keep, &(&1.stamp == @a))
      end
    end
  end

  describe "in flight" do
    setup do
      runs = %{@a => ok_run([:db, :media]), @c => ok_run([:db, :media])}
      %{runs: runs, newest: [db(@c, 0), media(@c, 0)]}
    end

    test "a running Run", %{newest: newest} do
      runs = %{@a => run_with(:running), @c => ok_run([:db, :media])}

      assert %{keep: %{{@a, :db} => :in_flight, {@a, :media} => :in_flight}} =
               reasons(plan([db(@a, 400), media(@a, 400) | newest], runs))
    end

    test "a .work/<stamp> directory", %{runs: runs, newest: newest} do
      assert %{keep: %{{@a, :db} => :in_flight, {@a, :media} => :in_flight}} =
               reasons(plan([db(@a, 400), media(@a, 400) | newest], runs, work: [@a]))
    end

    test "a fresh .partial protects its own unit only", %{runs: runs, newest: newest} do
      fresh = (Retention.partial_grace_s() - 60) / @day

      assert %{keep: %{{@a, :media} => :in_flight}, delete: %{{@a, :db} => _}} =
               reasons(plan([db(@a, 400), media(@a, 400, partials: [fresh]) | newest], runs))
    end

    test "an old .partial neither protects nor makes the unit incomplete" do
      old = (Retention.partial_grace_s() + 60) / @day
      units = [media(@a, 400), media(@b, 400, partials: [old])]

      # No history at all: @b is still the newest complete unit (the stale
      # partial beside it is ignored), and it is not in flight.
      assert %{keep: %{{@b, :media} => :newest_complete}, delete: %{{@a, :media} => _}} =
               reasons(plan(units, %{}))
    end
  end

  describe "units with no usable history" do
    setup do
      %{newest: [db(@d, 0), media(@d, 0)], runs: %{@d => ok_run([:db, :media])}}
    end

    test "no Run row: kept until keep_days, then deleted as unrecorded", ctx do
      assert %{
               delete: %{{@a, :db} => {:expired, :unrecorded, @k}},
               keep: %{{@b, :db} => :unrecorded}
             } = reasons(plan([db(@a, 400), db(@b, 3) | ctx.newest], ctx.runs))
    end

    test "a skipped Run, or one with no artifact of this kind, is unrecorded too", ctx do
      runs =
        Map.merge(ctx.runs, %{@a => run_with(:skipped, []), @b => ok_run([:media])})

      assert %{
               keep: %{{@a, :db} => :unrecorded, {@b, :db} => :unrecorded},
               delete: %{}
             } = reasons(plan([db(@a, 3), db(@b, 3) | ctx.newest], runs))
    end
  end

  describe "components are independent" do
    test "an old dump goes while the same stamp's fresh media stays" do
      runs = Map.new([@a, @b], &{&1, ok_run([:db, :media])})
      units = [db(@a, 400), media(@a, 1), db(@b, 0), media(@b, 0)]

      assert %{delete: delete, keep: keep} = reasons(plan(units, runs))
      assert Map.keys(delete) == [{@a, :db}]
      assert keep[{@a, :media}] == :keep_days
    end

    test "a fresh sidecar keeps its unit: the newest regular file decides" do
      runs = Map.new([@a, @b], &{&1, ok_run([:media])})

      stale = media(@a, 400, parts: 2)
      fresh_sidecar = %{stale | files: Enum.map(stale.files, &bump_sidecar/1)}

      assert %{keep: %{{@a, :media} => :keep_days}} =
               reasons(plan([fresh_sidecar, media(@b, 0)], runs))
    end
  end

  defp bump_sidecar(%{role: :sidecar} = file), do: %{file | mtime: ago(1)}
  defp bump_sidecar(file), do: file

  describe "complete?/1" do
    test "a db unit needs a regular, non-empty dump" do
      assert Retention.complete?(db(@a, 0))
      assert Retention.complete?(db(@a, 0, sidecar?: false))
      refute Retention.complete?(db(@a, 0, dump: [size: 0]))
      refute Retention.complete?(db(@a, 0, dump: [type: :symlink]))
      refute Retention.complete?(%{db(@a, 0) | files: tl(db(@a, 0).files)})
    end

    test "a legacy single archive is complete with or without a sidecar" do
      assert Retention.complete?(media(@a, 0))
      assert Retention.complete?(media(@a, 0, sidecar?: false))
      refute Retention.complete?(media(@a, 0, part_opts: %{1 => [size: 0]}))
      refute Retention.complete?(media(@a, 0, part_opts: %{1 => [type: :directory]}))
    end

    test "a part set needs parts 01..N, each solid, and a solid sidecar" do
      assert Retention.complete?(media(@a, 0, parts: 3))
      refute Retention.complete?(media(@a, 0, parts: 3, missing: [2]))
      refute Retention.complete?(media(@a, 0, parts: 3, missing: [1]))
      refute Retention.complete?(media(@a, 0, parts: 3, sidecar?: false))
      refute Retention.complete?(media(@a, 0, parts: 3, sidecar: [size: 0]))
      refute Retention.complete?(media(@a, 0, parts: 3, sidecar: [type: :symlink]))
      refute Retention.complete?(media(@a, 0, parts: 3, part_opts: %{2 => [size: 0]}))
      refute Retention.complete?(media(@a, 0, parts: 3, part_opts: %{3 => [type: :symlink]}))
    end

    test "a single archive beside parts is not complete" do
      single = file("kiln-media-#{@a}.tar.gz", :data, nil, 0, [])
      refute Retention.complete?(media(@a, 0, parts: 2, extra: [single]))
    end

    test "three-digit parts (part100) count like any other" do
      assert Retention.complete?(media(@a, 0, parts: 100))
      refute Retention.complete?(media(@a, 0, parts: 101, missing: [100]))
    end
  end

  describe "an empty checksum sidecar (#4099)" do
    @empty [sidecar: [size: 0]]
    @error KilnCMS.Backups.Run.empty_sidecar_error()

    # What the importer makes of a cron-made backup beside one.
    defp refused_run(kinds, error \\ @error),
      do: :imported |> then(&ok_run(kinds, &1)) |> Map.merge(%{status: :failed, error: error})

    test "makes a dump and a single archive incomplete, as it does a part set" do
      refute Retention.complete?(db(@a, 0, @empty))
      refute Retention.complete?(media(@a, 0, @empty))
      refute Retention.complete?(media(@a, 0, [parts: 2] ++ @empty))

      twin = file("kiln-db-#{@a}.dump.age", :data, nil, 0, [])
      refute Retention.complete?(%{db(@a, 0, @empty) | files: [twin | db(@a, 0, @empty).files]})
    end

    test "the older good one is the last good, and the newer one still stays" do
      units = [db(@a, 60), db(@b, 50), db(@c, 40, @empty)]

      # As imported now, as imported before, and one the application made.
      for run <- [refused_run([:db]), ok_run([:db], :imported), ok_run([:db])] do
        plan = plan(units, %{@a => ok_run([:db]), @b => ok_run([:db]), @c => run})

        assert %{
                 delete: %{{@a, :db} => _},
                 keep: %{{@b, :db} => :newest_verified, {@c, :db} => :refused_sidecar},
                 last_good: %{db: @b},
                 holds: %{db: [@b, @c]}
               } = with_reasons(plan)
      end
    end

    # Every sidecar an operator can leave beside a run that failed over an
    # empty one, single archives and part sets, and rows that were Interrupted
    # (failed over it once re-evaluated) or not judged yet.
    test "nothing kept while the sidecar was whole is deleted, whatever is refused" do
      stamps = [@a, @b, @c, @d]
      both = [:db, :media]

      policies = [
        @policy,
        %{@policy | schedules: [%{id: "s", kinds: both, keep_count: 2, keep_days: @k}]}
      ]

      kept = fn plan -> MapSet.new(plan.keep, &{&1.stamp, &1.kind}) end

      for policy <- policies,
          parts <- [1, 2],
          bad <- [[@d], [@c], [@c, @d], [@b, @d], stamps],
          bad_kind <- both,
          sidecar <- [[size: 0], [size: 1], [size: 90], :gone],
          run <- [
            refused_run(both),
            refused_run(both, KilnCMS.Backups.Run.malformed_sidecar_error()),
            ok_run(both, :imported)
          ],
          # A row still good means nothing but an empty one was ever seen.
          run.status == :failed or sidecar == [size: 0] do
        opts = fn stamp, kind ->
          cond do
            stamp not in bad or kind != bad_kind -> []
            sidecar == :gone -> [sidecar?: false]
            true -> [sidecar: sidecar]
          end
        end

        units = fn opts ->
          Enum.flat_map(stamps, fn stamp ->
            [
              db(stamp, 60, opts.(stamp, :db)),
              media(stamp, 60, [parts: parts] ++ opts.(stamp, :media))
            ]
          end)
        end

        before = Map.new(stamps, &{&1, ok_run(both, :imported)})
        runs = Map.merge(before, Map.new(bad, &{&1, run}))

        whole = fn _, _ -> [] end |> units.() |> plan(before, policy: policy)
        plan = opts |> units.() |> plan(runs, policy: policy)
        assert MapSet.subset?(kept.(whole), kept.(plan))

        # And the newest good one survives, in the slot and for cron.
        good = stamps |> Enum.reject(&(&1 in bad)) |> Enum.max(fn -> nil end)
        assert plan.last_good[bad_kind] == good
        if good, do: assert({good, bad_kind} in kept.(plan))
        if good && Enum.max(bad) > good, do: assert(good in plan.holds[bad_kind])
      end
    end

    test "a run that failed over a malformed one, or was repaired, takes no good one's slot" do
      malformed = KilnCMS.Backups.Run.malformed_sidecar_error()
      line = %{message: KilnCMS.Backups.Run.repaired_sidecar_message(malformed)}
      repaired = [:db] |> ok_run(:imported) |> Map.put(:log, [line])

      for run <- [refused_run([:db], malformed), repaired] do
        plan = plan([db(@a, 60), db(@b, 50)], %{@a => ok_run([:db], :imported), @b => run})

        assert %{
                 keep: %{{@a, :db} => :newest_verified, {@b, :db} => :refused_sidecar},
                 last_good: %{db: @a},
                 holds: %{db: [@a, @b]}
               } = with_reasons(plan)
      end
    end

    test "a bad repair, or one not judged yet, takes no slot from the older good one" do
      # The older one with no run row too: only rule 4 keeps it.
      for size <- [1, 90], runs <- [%{@a => ok_run([:db], :imported)}, %{}] do
        units = [db(@a, 60), db(@b, 50, sidecar: [size: size])]
        plan = plan(units, Map.put(runs, @b, refused_run([:db])))
        assert plan.delete == []
        assert plan.last_good.db != @b
        assert plan.holds.db == [@a, @b]
        assert reasons(plan).keep[{@b, :db}] == :refused_sidecar
      end
    end

    test "a part set beside an empty sidecar stays, whoever made it" do
      units = [media(@a, 60, parts: 2), media(@b, 50, [parts: 2] ++ @empty)]

      for run <- [refused_run([:media]), ok_run([:media])] do
        plan = plan(units, %{@a => ok_run([:media]), @b => run})

        assert %{{@a, :media} => :newest_verified, {@b, :media} => :refused_sidecar} =
                 reasons(plan).keep

        # Cron calls neither the newer one complete nor needs to.
        assert @b in plan.holds.media
      end
    end

    test "a keep count is filled by good backups, beside the refused one" do
      policy = %{
        @policy
        | schedules: [%{id: "s", kinds: [:db], keep_count: 2, keep_days: @k}]
      }

      runs = Map.new([@a, @b, @c], &{&1, ok_run([:db], :imported)})
      runs = Map.put(runs, @d, refused_run([:db]))
      units = [db(@a, 60), db(@b, 60), db(@c, 60), db(@d, 60, @empty)]
      plan = with_reasons(plan(units, runs, policy: policy))

      assert %{{@a, :db} => _} = plan.delete
      assert %{{@b, :db} => {:keep_count, ["s"]}, {@c, :db} => :newest_verified} = plan.keep
      assert %{{@d, :db} => {:keep_count, ["s"]}} = plan.keep
    end

    test "the other kind of the run keeps its place, beside an older good one" do
      units = [media(@a, 60), media(@b, 60), db(@b, 60, @empty)]
      runs = %{@a => ok_run([:media], :imported), @b => refused_run([:db, :media])}

      # The row doesn't say which kind's sidecar it failed over.
      assert %{keep: %{{@a, :media} => :newest_verified, {@b, :media} => :refused_sidecar}} =
               with_reasons(plan(units, runs))

      policy = %{
        @policy
        | schedules: [%{id: "s", kinds: [:media], keep_count: 1, keep_days: @k}]
      }

      assert %{keep: %{{@b, :media} => {:keep_count, ["s"]}}} =
               with_reasons(plan(units, runs, policy: policy))
    end

    test "with nothing good beside it, it stays, and is not the last good" do
      plan = plan([db(@a, 60, @empty)], %{@a => refused_run([:db])})
      assert %{keep: %{{@a, :db} => :refused_sidecar}, last_good: %{db: nil}} = with_reasons(plan)
      assert plan.delete == []
    end
  end

  describe "encrypted (.age) units (#3824)" do
    defp age_file(name, role, part, days, opts \\ []),
      do: file(name, role, part, days, opts)

    defp age_db(stamp, days) do
      unit(
        stamp,
        :db,
        [
          age_file("kiln-db-#{stamp}.dump.age", :data, nil, days),
          age_file(Artifact.sidecar_name(:db, stamp), :sidecar, nil, days)
        ],
        []
      )
    end

    defp age_media(stamp, days, parts) do
      data =
        for {name, i} <- Enum.with_index(Artifact.set_names(stamp, parts, true), 1),
            do: age_file(name, :data, if(parts == 1, do: nil, else: i), days)

      sidecar = age_file(Artifact.sidecar_name(:media, stamp), :sidecar, nil, days)
      unit(stamp, :media, data ++ [sidecar], [])
    end

    test "an all-.age unit is complete as its plaintext twin is" do
      assert Retention.complete?(age_db(@a, 0))
      assert Retention.complete?(age_media(@a, 0, 1))
      assert Retention.complete?(age_media(@a, 0, 3))
    end

    test "a unit mixing plaintext and .age data files is complete when either copy is" do
      twin = age_file("kiln-db-#{@a}.dump.age", :data, nil, 0)
      assert Retention.complete?(%{db(@a, 0) | files: [twin | db(@a, 0).files]})

      # An empty plaintext dump beside a whole .age one: the .age copy is whole.
      # (Not the shared sidecar: an empty one costs both, #4099.)
      empty = db(@a, 0, dump: [size: 0])
      assert Retention.complete?(%{empty | files: [twin | empty.files]})

      single_twin = age_file("kiln-media-#{@a}.tar.gz.age", :data, nil, 0)
      assert Retention.complete?(media(@a, 0, extra: [single_twin]))

      part_twin = age_file(Artifact.part_name(@a, 1, true), :data, 1, 0)
      assert Retention.complete?(media(@a, 0, parts: 2, extra: [part_twin]))
    end

    test "each copy is judged on its own: two halves of a part set are no whole one" do
      # Part 01 plain and part 02 encrypted: neither copy is parts 01..2, and
      # with no sidecar neither is a one-part set.
      split = %{
        media(@a, 0, parts: 2, missing: [2])
        | files: [
            age_file(Artifact.part_name(@a, 2, true), :data, 2, 0)
            | media(@a, 0, parts: 2, missing: [2]).files
          ]
      }

      no_sidecar = %{split | files: Enum.reject(split.files, &(&1.role == :sidecar))}
      refute Retention.complete?(no_sidecar)

      # Two empty dumps, one of each kind.
      empty_twin = age_file("kiln-db-#{@a}.dump.age", :data, nil, 0)
      empty_twin = %{empty_twin | size: 0}
      empty = Enum.map(db(@a, 0).files, &%{&1 | size: 0})
      refute Retention.complete?(%{db(@a, 0) | files: [empty_twin | empty]})
    end

    test "an .age copy beside the newest dump keeps it the newest complete unit" do
      twin = age_file("kiln-db-#{@b}.dump.age", :data, nil, 30)
      newest = %{db(@b, 30) | files: [twin | db(@b, 30).files]}
      # No run row: only the newest-complete slot can keep either.
      plan = plan([db(@a, 40), newest])

      assert [%{stamp: @a}] = plan.delete
      assert %{reason: :newest_complete, files: files} = Enum.find(plan.keep, &(&1.stamp == @b))
      assert "kiln-db-#{@b}.dump" in files
      assert "kiln-db-#{@b}.dump.age" in files
    end

    test "a mixed chain deletes exactly what the same chain in plaintext deletes" do
      plain = [db(@a, 40), media(@a, 40, parts: 2), db(@b, 30), media(@b, 30), db(@c, 1)]
      mixed = [age_db(@a, 40), age_media(@a, 40, 2), db(@b, 30), age_media(@b, 30, 1), db(@c, 1)]

      runs = Map.new([@a, @b, @c], &{&1, ok_run([:db, :media])})

      deleted = fn units ->
        units |> plan(runs) |> Map.fetch!(:delete) |> Enum.map(&{&1.stamp, &1.kind, &1.reason})
      end

      assert deleted.(mixed) == deleted.(plain)
      assert [_ | _] = deleted.(plain)

      # And file by file: each deleted unit takes its .age files and sidecar.
      files = mixed |> plan(runs) |> Map.fetch!(:delete) |> Enum.flat_map(& &1.files)
      assert "kiln-db-#{@a}.dump.age" in files
      assert Artifact.part_name(@a, 2, true) in files
      assert Artifact.sidecar_name(:media, @a) in files
    end
  end

  describe "what a plan entry holds" do
    test "regular files only, data first, parts in order, the sidecar last" do
      runs = Map.new([@a, @b], &{&1, ok_run([:media])})
      link = file("kiln-media-#{@a}.part12.tar.gz", :data, 12, 400, type: :symlink)
      units = [media(@a, 400, parts: 11, extra: [link]), media(@b, 0)]

      assert %{delete: [entry]} = plan(units, runs)
      assert entry.sub == "media"
      assert hd(entry.files) == Artifact.part_name(@a, 1)
      assert List.last(entry.files) == Artifact.sidecar_name(:media, @a)
      refute Artifact.part_name(@a, 12) in entry.files

      parts = Enum.slice(entry.files, 0, 11)
      assert parts == Enum.map(1..11, &Artifact.part_name(@a, &1))
    end

    test "a unit of nothing but symlinks is not in the plan at all" do
      only_links = media(@a, 400, part_opts: %{1 => [type: :symlink]}, sidecar?: false)

      assert plan([only_links]) == %{
               delete: [],
               keep: [],
               last_good: %{db: nil, media: nil},
               holds: %{db: [], media: []}
             }
    end

    test "a stray ages alone under keep_days" do
      strays = [
        %{name: "kiln-media-notes.txt", sub: "media", mtime: ago(400)},
        %{name: "kiln-db-other.txt", sub: "db", mtime: ago(1)}
      ]

      assert %{delete: [old], keep: [young]} = plan([], %{}, strays: strays)

      assert %{kind: :stray, files: ["kiln-media-notes.txt"], reason: {:expired, :stray, @k}} =
               old

      assert %{kind: :stray, files: ["kiln-db-other.txt"], reason: :keep_days} = young
    end
  end

  describe "Policy" do
    test "validate/1 takes a positive keep_days only" do
      assert {:ok, %Policy{keep_days: 7}} = Policy.validate(Policy.legacy(7))
      assert {:error, :invalid_policy} = Policy.validate(Policy.legacy(0))
      assert {:error, :invalid_policy} = Policy.validate(Policy.legacy(-1))
      assert {:error, :invalid_policy} = Policy.validate(Policy.legacy("14"))
      assert {:error, :invalid_policy} = Policy.validate(%{keep_days: 14})
      assert {:error, :invalid_policy} = Policy.validate(nil)
    end
  end

  describe "keep N (#2219)" do
    # Stamp `i` days after 2026-01-01: a larger `i` is a newer backup.
    defp st(i),
      do: ~D[2026-01-01] |> Date.add(i) |> Calendar.strftime("%Y%m%d") |> Kernel.<>("-000000")

    defp sched(kinds, ids, opts \\ []) do
      %{
        status: Keyword.get(opts, :status, :succeeded),
        origin: :app,
        trigger: Keyword.get(opts, :trigger, "schedule"),
        scheduled_components: Keyword.get(opts, :scheduled, kinds),
        schedule_ids: ids,
        artifacts: Enum.map(kinds, &%{kind: &1, verified: Keyword.get(opts, :verified, true)})
      }
    end

    defp manual(kinds), do: Map.put(ok_run(kinds), :trigger, "manual")
    defp imported(kinds), do: Map.put(ok_run(kinds, :imported, nil), :trigger, "cron")

    defp rule(id, kinds, count, days \\ @k),
      do: %{id: id, kinds: kinds, keep_count: count, keep_days: days}

    defp policy(rules), do: %Policy{keep_days: @k, schedules: rules}

    # The newest unit (`st(100)`, a manual one) holds rules 3 and 4, so the
    # units under test are decided by the rules after them.
    defp newest_db, do: {db(st(100), 0), %{st(100) => manual([:db])}}

    defp keep_plan(units_runs, rules, opts \\ []) do
      {newest, newest_runs} = newest_db()
      units = [newest | Enum.map(units_runs, &elem(&1, 0))]
      runs = Enum.reduce(units_runs, newest_runs, fn {u, r}, acc -> Map.put(acc, u.stamp, r) end)
      plan(units, runs, Keyword.put(opts, :policy, policy(rules)))
    end

    defp kept_by_count(plan),
      do: for(%{reason: {:keep_count, ids}} = e <- plan.keep, into: %{}, do: {e.stamp, ids})

    test "a schedule keeps its newest N, however old" do
      units = for i <- 1..5, do: {db(st(i), 400), sched([:db], ["s"])}
      plan = keep_plan(units, [rule("s", [:db], 3)])

      assert kept_by_count(plan) == %{st(3) => ["s"], st(4) => ["s"], st(5) => ["s"]}
      assert reasons(plan).delete |> Map.keys() |> Enum.sort() == [{st(1), :db}, {st(2), :db}]
    end

    test "without keep fields the plan is the legacy plan" do
      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 3), sched([:db], ["s"])},
        {db(st(3), 400), imported([:db])},
        {db(st(4), 400), nil}
      ]

      with_schedule = keep_plan(units, [rule("s", [:db], nil)])
      legacy = keep_plan(units, [])

      assert with_schedule == legacy
      assert legacy.holds == %{db: [], media: []}
    end

    test "keep more: the schedule's own and the cron-made backups together" do
      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), sched([:db], ["s"])},
        {db(st(3), 400), imported([:db])},
        {db(st(4), 400), imported([:db])}
      ]

      # Own newest 2: st(1), st(2). Own and cron newest 2: st(3), st(4).
      plan = keep_plan(units, [rule("s", [:db], 2)])
      assert Map.keys(kept_by_count(plan)) |> Enum.sort() == [st(1), st(2), st(3), st(4)]
    end

    test "a failed or unverified backup doesn't take a slot" do
      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), sched([:db], ["s"], status: :failed)},
        {db(st(3), 400), sched([:db], ["s"], verified: false)}
      ]

      plan = keep_plan(units, [rule("s", [:db], 1)])
      assert kept_by_count(plan) == %{st(1) => ["s"]}
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(2), :db}]
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(3), :db}]
    end

    test "a recovery point doesn't take a slot, and stays one" do
      units = [{db(st(1), 400), sched([:db], ["s"])}, {db(st(2), 400), sched([:db], ["s"])}]
      plan = keep_plan(units, [rule("s", [:db], 1)], markers: [st(2)])

      assert kept_by_count(plan) == %{st(1) => ["s"]}
      assert reasons(plan).keep[{st(2), :db}] == :recovery_point
    end

    test "a unit in flight or of an implausible stamp doesn't take a slot" do
      future = "29991231-000000"

      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), sched([:db], ["s"])},
        {db(future, 400), sched([:db], ["s"])}
      ]

      plan = keep_plan(units, [rule("s", [:db], 1)], work: [st(2)])
      assert kept_by_count(plan) == %{st(1) => ["s"]}
      assert reasons(plan).keep[{st(2), :db}] == :in_flight
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{future, :db}]
    end

    test "manual and console backups are never counted" do
      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), manual([:db])},
        {db(st(3), 400), Map.put(ok_run([:db]), :trigger, "console")}
      ]

      plan = keep_plan(units, [rule("s", [:db], 2)])
      assert kept_by_count(plan) == %{st(1) => ["s"]}
    end

    test "a fold with a manual request, in either order, is not the schedule's own" do
      # B1: the manual request wins the trigger, so the run is never counted
      # and never ages out sooner than BACKUP_KEEP_DAYS, whatever the schedule.
      folded = sched([:db], ["s"], trigger: "manual")

      plan =
        keep_plan(
          [{db(st(1), 400), folded}, {db(st(2), 10), folded}, {db(st(3), 40), folded}],
          [rule("s", [:db], 5, 3)]
        )

      assert kept_by_count(plan) == %{}
      assert reasons(plan).keep[{st(2), :db}] == :keep_days
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(1), :db}]

      # A schedule keeping longer still lifts it: max(BACKUP_KEEP_DAYS, D).
      plan = keep_plan([{db(st(3), 40), folded}], [rule("s", [:db], nil, 60)])
      assert reasons(plan).keep[{st(3), :db}] == :schedule_floor
      assert plan.holds.db == [st(3)]
    end

    test "only the scheduled components of a run count" do
      # The schedule asked for the database; a manual request folded media in.
      run = sched([:db, :media], ["s"], scheduled: [:db])

      units = [
        {db(st(1), 400), run},
        {media(st(1), 400), run},
        {media(st(2), 0), manual([:media])}
      ]

      plan = keep_plan(units, [rule("s", [:db, :media], 1)])
      assert reasons(plan).keep[{st(1), :db}] == {:keep_count, ["s"]}
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(1), :media}]
    end

    test "two schedules: the union of what each keeps" do
      units = [
        {db(st(1), 400), sched([:db], ["a"])},
        {db(st(2), 400), sched([:db], ["b"])},
        {db(st(3), 400), sched([:db], ["a", "b"])}
      ]

      plan = keep_plan(units, [rule("a", [:db], 2), rule("b", [:db], 1)])

      assert kept_by_count(plan) == %{st(1) => ["a"], st(3) => ["a", "b"]}
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(2), :db}]
    end

    test "each kind is counted on its own" do
      units = [
        {db(st(1), 400), sched([:db, :media], ["s"])},
        {media(st(1), 400), sched([:db, :media], ["s"])},
        {media(st(2), 400), sched([:media], ["s"])},
        {media(st(3), 0), sched([:media], ["s"])}
      ]

      plan = keep_plan(units, [rule("s", [:db, :media], 1)])
      # db: st(1) is its only own one. media: st(3), the newest, takes the slot.
      assert reasons(plan).keep[{st(1), :db}] == {:keep_count, ["s"]}
      assert reasons(plan).keep[{st(3), :media}] == :newest_verified
      assert Map.has_key?(reasons(plan).delete, {st(1), :media})
      assert Map.has_key?(reasons(plan).delete, {st(2), :media})
    end

    test "a deleted schedule's backups count like cron-made ones and age at the floor" do
      gone = sched([:db], ["deleted"])

      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), gone},
        {db(st(3), 50), gone}
      ]

      # Keep more over own and cron-like: st(3) and st(2).
      plan = keep_plan(units, [rule("s", [:db], 2, 60)])
      assert Map.keys(kept_by_count(plan)) |> Enum.sort() == [st(1), st(2), st(3)]

      # No live schedule covering the kind: plain BACKUP_KEEP_DAYS, never less.
      plan =
        keep_plan([{db(st(2), 10), gone}, {db(st(3), 400), gone}], [rule("x", [:media], 1, 2)])

      assert reasons(plan).keep[{st(2), :db}] == :keep_days
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(3), :db}]
    end

    test "a schedule's keep_days below BACKUP_KEEP_DAYS ages its own backups sooner" do
      units = [{db(st(1), 4), sched([:db], ["s"])}, {db(st(2), 2), sched([:db], ["s"])}]
      plan = keep_plan(units, [rule("s", [:db], nil, 2)])

      assert {:expired, :schedule, 2} = reasons(plan).delete[{st(1), :db}]
      assert reasons(plan).keep[{st(2), :db}] == :schedule
      assert plan.holds.db == [st(2)]
    end

    test "a schedule's keep_days above BACKUP_KEEP_DAYS keeps its own backups longer" do
      units = [{db(st(1), 50), sched([:db], ["s"])}, {db(st(2), 70), sched([:db], ["s"])}]
      plan = keep_plan(units, [rule("s", [:db], nil, 60)])

      assert reasons(plan).keep[{st(1), :db}] == :schedule
      assert {:expired, :schedule, 60} = reasons(plan).delete[{st(2), :db}]
    end

    test "unrecorded and imported backups never age out sooner than a covering schedule's" do
      units = [
        {db(st(1), 50), nil},
        {db(st(2), 50), imported([:db])},
        {media(st(3), 50), imported([:media])},
        {media(st(4), 0), imported([:media])}
      ]

      plan = keep_plan(units, [rule("s", [:db], nil, 60), rule("t", [:media], nil, 2)])

      assert reasons(plan).keep[{st(1), :db}] == :unrecorded
      assert reasons(plan).keep[{st(2), :db}] == :schedule_floor
      # A schedule keeping less never lowers the floor.
      assert {:expired, :keep_days, @k} = reasons(plan).delete[{st(3), :media}]
      assert plan.holds.db == [st(1), st(2)]
    end

    test "rules 1 to 4 still decide first" do
      units = for i <- 1..3, do: {db(st(i), 400), sched([:db], ["s"])}
      plan = keep_plan(units, [rule("s", [:db], 5)], markers: [st(1)], work: [st(2)])

      assert reasons(plan).keep[{st(1), :db}] == :recovery_point
      assert reasons(plan).keep[{st(2), :db}] == :in_flight
      assert reasons(plan).keep[{st(3), :db}] == {:keep_count, ["s"]}
      assert reasons(plan).keep[{st(100), :db}] == :newest_verified
    end

    test "holds: every unit a keep count or a schedule's age rule keeps, recovery points included" do
      units = [
        {db(st(1), 400), sched([:db], ["s"])},
        {db(st(2), 400), sched([:db], ["s"])},
        {db(st(3), 30), sched([:db], ["s"])},
        {db(st(4), 400), manual([:db])}
      ]

      # st(1) is a recovery point, never counted, and too old for the age
      # rule; st(2) and st(3) are the newest two (st(3) young enough to be
      # held by its age too); st(4) is a manual backup.
      plan = keep_plan(units, [rule("s", [:db], 2, 60)], markers: [st(1)])

      assert plan.holds.db == [st(2), st(3)]
      assert plan.holds.media == []

      units = [{db(st(1), 30), sched([:db], ["s"])}]
      plan = keep_plan(units, [rule("s", [:db], nil, 60)], markers: [st(1)])
      assert reasons(plan).keep[{st(1), :db}] == :recovery_point
      assert plan.holds.db == [st(1)]
    end
  end

  describe "Policy from schedules (#2219)" do
    test "from_schedules/2 resolves keep_days and drops a component it doesn't know" do
      schedules = [
        %{
          id: "a",
          components: [:db, %KilnCMS.Types.UnknownAtom{value: "x"}],
          keep_count: 3,
          keep_days: nil
        },
        %{id: "b", components: [:media], keep_count: nil, keep_days: 30}
      ]

      assert %Policy{keep_days: 14, schedules: [a, b]} = Policy.from_schedules(14, schedules)
      assert a == %{id: "a", kinds: [:db], keep_count: 3, keep_days: 14}
      assert b == %{id: "b", kinds: [:media], keep_count: nil, keep_days: 30}
    end

    test "validate/1 refuses a rule that isn't positive or well formed" do
      ok = rule("a", [:db], 3)
      assert {:ok, _} = Policy.validate(policy([ok, rule("b", [:media], nil, 1)]))

      for bad <- [
            %{ok | keep_count: 0},
            %{ok | keep_days: 0},
            %{ok | keep_days: nil},
            %{ok | kinds: [:other]},
            %{ok | id: nil},
            Map.delete(ok, :keep_count)
          ] do
        assert {:error, :invalid_policy} = Policy.validate(policy([bad])), inspect(bad)
      end

      assert {:error, :invalid_policy} = Policy.validate(%Policy{keep_days: 14, schedules: nil})
    end
  end

  describe "Artifact names" do
    test "keep_name/1 and parse_keep_name/1 round-trip" do
      assert Artifact.keep_name(@a) == "kiln-#{@a}.keep"
      assert {:ok, @a} = Artifact.parse_keep_name(Artifact.keep_name(@a))
      assert :error = Artifact.parse_keep_name("kiln-foo.keep")
      assert :error = Artifact.parse_keep_name("kiln-db-#{@a}.keep")
      assert :error = Artifact.parse_keep_name("kiln-#{@a}.keep.partial")
      assert :error = Artifact.parse_file(Artifact.keep_name(@a))
    end

    test "parse_sidecar_name/1" do
      assert {:ok, %{kind: :media, stamp: @a, partial?: false}} =
               Artifact.parse_sidecar_name(Artifact.sidecar_name(:media, @a))

      assert {:ok, %{kind: :db, stamp: @a, partial?: true}} =
               Artifact.parse_sidecar_name(Artifact.sidecar_name(:db, @a) <> ".partial")

      assert :error = Artifact.parse_sidecar_name("kiln-db-#{@a}.dump")
      assert :error = Artifact.parse_sidecar_name(Artifact.keep_name(@a))
    end
  end
end
