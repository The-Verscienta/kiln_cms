defmodule KilnCMS.Backups.MergeResendTest do
  @moduledoc """
  What `:record_resend` makes of the artifacts a re-send sends (#3448): they
  are merged into the row's as locked (`Run.Changes.MergeResend`), so a
  re-send that read the run before retention marked a file can't drop the
  mark. Concurrency proper is in `KilnCMS.Backups.ResendRaceTest`.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Recorder}

  @moduletag :capture_log

  @stamp "20260801-031748"
  @db "kiln-db-#{@stamp}.dump"
  @a "dest:7f1c3a52-6d1e-4c1b-9a51-2f0e7b6c9d10"
  @b "dest:0b8a7c1e-52a4-4f7e-8f0c-6f8f7a3d2e11"

  # A run is re-sent only with a digest for every file.
  @sha String.duplicate("a", 64)

  @t0 "2026-08-02T03:00:00Z"
  @t1 "2026-08-02T03:00:01Z"
  @t2 "2026-08-02T03:00:02Z"

  defp ok(at), do: %{"status" => "ok", "at" => at}
  defp failed(at), do: %{"status" => "failed", "at" => at, "error" => "no route"}
  defp pruned(at), do: %{"status" => "pruned", "at" => at}

  defp db(destinations, attrs \\ %{}) do
    Map.merge(
      %{
        kind: :db,
        name: @db,
        bytes: 10,
        sha256: @sha,
        verified: true,
        destinations: destinations
      },
      attrs
    )
  end

  # A media set whose parts carry `per_part` (one destinations map each).
  defp media(per_part, destinations) do
    total = length(per_part)

    parts =
      for {entries, n} <- Enum.with_index(per_part, 1),
          do: %{"name" => part(n), "bytes" => 5, "sha256" => @sha, "destinations" => entries}

    %{
      kind: :media,
      name: "kiln-media-#{@stamp}",
      bytes: 5 * total,
      sha256: @sha,
      verified: true,
      parts: parts,
      destinations: destinations
    }
  end

  defp part(n), do: Artifact.part_name(@stamp, n)

  # A succeeded run holding `artifacts`, on a re-send's chain.
  defp begun!(artifacts) do
    %{stamp: @stamp, trigger: "test", dir_id: Ash.UUID.generate()}
    |> Backups.start_run!(actor: Backups.system())
    |> Backups.finish_run!(
      %{
        artifacts: artifacts,
        destinations: [
          %{key: @a, label: "A", status: :ok},
          %{key: @b, label: "B", status: :failed}
        ],
        offsite_status: :partial
      },
      actor: Backups.system()
    )
    |> Backups.begin_run_resend!(%{chain_id: Ash.UUID.generate()}, actor: Backups.system())
  end

  defp record!(run, artifacts),
    do: Backups.record_run_resend!(run, %{artifacts: artifacts}, actor: Backups.system())

  defp mark!(run, names, key, at),
    do: Backups.mark_run_pruned!(run, %{names: names, key: key, at: at}, actor: Backups.system())

  defp current, do: Backups.get_run_by_stamp!(@stamp, actor: Backups.system())

  # The entry under @b after a row holding `row` is sent `sent`.
  defp merged(row, sent) do
    run = begun!([db(%{@b => row})])
    # The caller's struct is older than the row: what it sends is judged
    # against the row, never against the struct.
    stale = %{run | artifacts: []}
    [artifact] = record!(stale, [db(%{@b => sent})]).artifacts
    assert [^artifact] = current().artifacts
    artifact.destinations[@b]
  end

  describe "a file's outcome at a destination" do
    test "the newer one wins, whichever side has it" do
      assert merged(failed(@t0), ok(@t1)) == ok(@t1)
    end

    test "an outcome older than the row's is not written back" do
      assert merged(ok(@t1), failed(@t0)) == ok(@t1)
    end

    test "a copy older than the mark doesn't replace it" do
      assert merged(pruned(@t1), ok(@t0)) == pruned(@t1)
    end

    test "a copy uploaded after the mark replaces it (ADR 0071)" do
      assert merged(pruned(@t1), ok(@t2)) == ok(@t2)
    end

    test "a later attempt that failed doesn't replace the mark" do
      assert merged(pruned(@t1), failed(@t2)) == pruned(@t1)
    end

    test "a mark newer than the row's copy, as the re-send read it, is kept" do
      assert merged(ok(@t0), pruned(@t1)) == pruned(@t1)
    end

    test "in the same second the mark is kept" do
      assert merged(pruned(@t1), ok(@t1)) == pruned(@t1)
    end

    test "in the same second the mark is kept, with a finer time on the copy" do
      assert merged(pruned(@t1), ok("2026-08-02T03:00:01.900000Z")) == pruned(@t1)
    end

    test "a copy with no time doesn't replace the mark" do
      assert merged(pruned(@t1), %{"status" => "ok"}) == pruned(@t1)
    end

    test "a mark with no readable time is kept" do
      assert merged(%{"status" => "pruned", "at" => "?"}, ok(@t2)) ==
               %{"status" => "pruned", "at" => "?"}
    end

    test "with no mark, an entry with no time gives way to one with a time" do
      assert merged(ok(@t1), %{"status" => "pending"}) == ok(@t1)
    end

    test "with no mark, in the same second, the re-send's own is written" do
      assert merged(failed(@t1), ok(@t1)) == ok(@t1)
    end
  end

  describe "the rest of the artifact" do
    test "keys and files only the row has stay; a file only the re-send has is ignored" do
      other = %{
        kind: :media,
        name: "kiln-media-#{@stamp}.tar.gz",
        bytes: 5,
        sha256: @sha,
        verified: true
      }

      run = begun!([db(%{@a => ok(@t0)}), other])

      stranger = %{kind: :db, name: "kiln-db-20260802-000000.dump", bytes: 1, verified: true}
      run = record!(run, [stranger, db(%{@b => ok(@t1)}, %{bytes: 99})])

      assert [%{name: @db} = db, media] = run.artifacts
      assert media.name == other.name
      assert db.destinations == %{@a => ok(@t0), @b => ok(@t1)}
      assert db.bytes == 10
    end

    test "verified goes from true to false, never back" do
      run = begun!([db(%{@a => ok(@t0)})])
      assert [%{verified: false}] = record!(run, [db(%{}, %{verified: false})]).artifacts
      assert [%{verified: false}] = record!(run, [db(%{@b => ok(@t1)})]).artifacts
    end

    test "a write without artifacts, or with none, leaves them alone" do
      run = begun!([db(%{@a => ok(@t0)})])
      mark!(run, [@db], @a, @t1)

      line = %{at: DateTime.utc_now(), level: :info, step: "resend", message: "hello"}
      written = Backups.record_run_resend!(run, %{log: [line]}, actor: Backups.system())
      assert [%{destinations: %{@a => %{"status" => "pruned"}}}] = written.artifacts

      assert [%{destinations: %{@a => %{"status" => "pruned"}}}] = record!(run, []).artifacts
      assert [%{message: "hello"}] = current().log
    end
  end

  describe "a media set" do
    test "its parts are merged and the set's entry follows from them" do
      # B missed part 2. Retention deletes A's copy of both parts while the
      # re-send sends part 2 to B.
      run =
        begun!([
          media(
            [%{@a => ok(@t0), @b => ok(@t0)}, %{@a => ok(@t0), @b => failed(@t0)}],
            %{@a => ok(@t0), @b => failed(@t0)}
          )
        ])

      mark!(run, [part(1), part(2)], @a, @t1)

      sent =
        media(
          [%{@a => ok(@t0), @b => ok(@t0)}, %{@a => ok(@t0), @b => ok(@t2)}],
          %{@a => ok(@t0), @b => ok(@t2)}
        )

      assert [set] = record!(run, [sent]).artifacts
      assert set.destinations == %{@a => pruned(@t1), @b => ok(@t2)}

      assert Enum.map(set.parts, & &1["destinations"]) == [
               %{@a => pruned(@t1), @b => ok(@t0)},
               %{@a => pruned(@t1), @b => ok(@t2)}
             ]
    end

    test "marked whole, then one part uploaded again: the set is no longer marked, the other part is" do
      run = begun!([media([%{@b => ok(@t0)}, %{@b => ok(@t0)}], %{@b => ok(@t0)})])
      mark!(run, [part(1), part(2)], @b, @t1)

      sent = media([%{@b => ok(@t2)}, %{@b => ok(@t0)}], %{@b => ok(@t0)})

      assert [set] = record!(run, [sent]).artifacts
      assert set.destinations[@b] == ok(@t2)
      assert Enum.map(set.parts, & &1["destinations"][@b]) == [ok(@t2), pruned(@t1)]
    end

    test "one part marked: the set's own entry is as MarkFiles leaves it" do
      run = begun!([media([%{@b => ok(@t0)}, %{@b => ok(@t0)}], %{@b => ok(@t0)})])
      mark!(run, [part(1)], @b, @t1)

      sent = media([%{@b => ok(@t0)}, %{@b => ok(@t0)}], %{@b => ok(@t0)})

      assert [set] = record!(run, [sent]).artifacts
      assert set.destinations[@b] == ok(@t0)
      assert Enum.map(set.parts, & &1["destinations"][@b]) == [pruned(@t1), ok(@t0)]
    end

    test "a part not sent yet leaves the set pending; a failed one makes it failed" do
      run = begun!([media([%{}, %{}], %{})])

      assert [set] = record!(run, [media([%{@b => ok(@t1)}, %{}], %{})]).artifacts
      assert set.destinations[@b] == %{"status" => "pending"}

      assert [set] =
               record!(run, [media([%{@b => ok(@t1)}, %{@b => failed(@t1)}], %{})]).artifacts

      assert set.destinations[@b] == failed(@t1)
    end

    test "a set marked on this host, its parts with no entry of their own" do
      local = %{"local" => %{"status" => "ok"}}
      run = begun!([media([%{}, %{}], local)])
      mark!(run, [part(1), part(2)], "local", @t1)

      assert [set] = record!(run, [media([%{}, %{@b => ok(@t2)}], local)]).artifacts
      assert set.destinations["local"] == pruned(@t1)
      assert Enum.all?(set.parts, &(&1["destinations"]["local"] == pruned(@t1)))
    end
  end

  describe "the recorder" do
    test "carries on with the artifacts as written, and a stale state.json can't undo them" do
      rec = [db(%{@a => ok(@t0), @b => failed(@t0)})] |> begun!() |> Recorder.from_begun()
      state = rec |> Recorder.to_state() |> Jason.encode!() |> Jason.decode!()

      :ok = Recorder.mark_pruned([@db], @a)

      assert {:ok, rec} =
               rec |> Recorder.put_destination(@db, @b, :ok) |> Recorder.resend_written()

      assert [%{destinations: %{@a => %{"status" => "pruned"} = mark}}] = rec.artifacts

      # The next write, and one from the state saved before the mark.
      assert {:ok, _rec} =
               rec |> Recorder.log(:info, "resend", "again") |> Recorder.resend_written()

      assert [%{destinations: %{@a => ^mark, @b => %{"status" => "ok"}}}] = current().artifacts

      loaded = Recorder.load(@stamp, rec.chain_id, state)
      assert [%{destinations: %{@a => %{"status" => "ok"}}}] = loaded.artifacts

      assert {:ok, loaded} =
               loaded |> Recorder.log(:info, "resend", "reloaded") |> Recorder.resend_written()

      assert [%{destinations: %{@a => ^mark, @b => %{"status" => "ok"}}}] = current().artifacts
      assert [%{destinations: %{@a => ^mark}}] = loaded.artifacts
    end
  end

  describe "the guards" do
    test "another chain's write is refused and changes nothing" do
      run = begun!([db(%{@b => failed(@t0)})])
      before = current()

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Backups.record_run_resend(
                 %{run | chain_id: Ash.UUID.generate()},
                 %{artifacts: [db(%{@b => ok(@t1)})]},
                 actor: Backups.system()
               )

      assert current() == before
    end

    test "a run that is not succeeded is refused and changes nothing" do
      running =
        Backups.start_run!(
          %{stamp: @stamp, trigger: "test", chain_id: Ash.UUID.generate()},
          actor: Backups.system()
        )

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Backups.record_run_resend(
                 # As a writer that read it while it was succeeded.
                 %{running | status: :succeeded},
                 %{artifacts: [db(%{@b => ok(@t1)})], log: []},
                 actor: Backups.system()
               )

      assert %{status: :running, artifacts: []} = current()
    end
  end
end
