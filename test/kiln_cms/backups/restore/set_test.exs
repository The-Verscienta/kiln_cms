defmodule KilnCMS.Backups.Restore.SetTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Set` (part of #2226): what the preflight may check,
  from a run or from a stamp's files alone, and what it refuses. No database:
  the run is a struct.
  """
  use ExUnit.Case, async: true

  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Backups.Artifact
  alias KilnCMS.Backups.Restore.Set

  setup do
    %{dir: backup_dir!()}
  end

  defp component(set, kind), do: Map.fetch!(set.components, kind)

  describe "from_files/2" do
    test "a dump with its sidecar is a set with the sidecar as its evidence", %{dir: dir} do
      dump!(dir)

      assert {:ok, %Set{source: :files, run: nil, stamp: "20261118-031700"} = set} =
               Set.from_files(dir, stamp())

      assert {:ok, %{evidence: :sidecar, recorded_verified: nil, encrypted: false}} =
               component(set, :db)

      assert Set.kinds(set) == [:db]
    end

    test "media parts in order are one component", %{dir: dir} do
      media!(dir, 3)
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:ok, %{files: files}} = component(set, :media)
      assert Enum.map(files, & &1.name) == Artifact.set_names(stamp(), 3)
    end

    test "each component is judged on its own: bad media leaves the dump checkable", %{dir: dir} do
      dump!(dir)
      media!(dir, 2)
      File.rm!(Path.join([dir, "media", Artifact.part_name(stamp(), 1)]))

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:ok, _} = component(set, :db)
      assert {:refused, :parts_incomplete} = component(set, :media)
    end

    test "a manifest is never read as proof: no sidecar, no evidence", %{dir: dir} do
      dump!(dir)
      File.rm!(Path.join([dir, "db", Artifact.sidecar_name(:db, stamp())]))
      hex = sha("PGDMP made-up dump")

      File.write!(
        Path.join(dir, "manifest.json"),
        Jason.encode!(%{
          artifacts: [
            %{kind: "db", path: "db/kiln-db-#{stamp()}.dump", sha256: hex, verified: true}
          ]
        })
      )

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :sidecar_missing} = component(set, :db)
    end

    test "a sidecar naming other files, or too few, is refused", %{dir: dir} do
      media!(dir, 2)
      [p1, _p2] = Artifact.set_names(stamp(), 2)
      sidecar!(dir, :media, [{p1, sha("media part 1"), 12}])

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :sidecar_mismatch} = component(set, :media)

      File.write!(Path.join([dir, "media", Artifact.sidecar_name(:media, stamp())]), "junk\n")
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :sidecar_malformed} = component(set, :media)
    end

    test "refuses partial, refused and unknown files of the stamp", %{dir: dir} do
      for {name, code} <- [
            {"kiln-db-#{stamp()}.dump.partial", :in_progress},
            {"kiln-db-#{stamp()}.sha256.12-1.partial", :in_progress},
            {"kiln-db-#{stamp()}.dump.refused-20261119-000000", :set_aside},
            {"kiln-db-#{stamp()}.sql", :unexpected_file}
          ] do
        dump!(dir)
        path = Path.join([dir, "db", name])
        File.write!(path, "x")
        assert {:ok, set} = Set.from_files(dir, stamp())
        assert {:refused, ^code} = component(set, :db)
        File.rm!(path)
      end
    end

    test "refuses a single archive beside parts, and a gap in the parts", %{dir: dir} do
      media!(dir, 2)
      write!(dir, "media", "kiln-media-#{stamp()}.tar.gz", "single")
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :ambiguous} = component(set, :media)

      File.rm!(Path.join([dir, "media", "kiln-media-#{stamp()}.tar.gz"]))

      File.rename!(
        Path.join([dir, "media", Artifact.part_name(stamp(), 2)]),
        Path.join([dir, "media", Artifact.part_name(stamp(), 3)])
      )

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :parts_incomplete} = component(set, :media)
    end

    test "refuses a symlink, as a data file and as a sidecar", %{dir: dir} do
      dump!(dir)
      dump = Path.join([dir, "db", "kiln-db-#{stamp()}.dump"])
      File.rename!(dump, Path.join(dir, "elsewhere"))
      File.ln_s!(Path.join(dir, "elsewhere"), dump)
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :not_regular} = component(set, :db)

      File.rm!(dump)
      File.rename!(Path.join(dir, "elsewhere"), dump)
      sidecar = Path.join([dir, "db", Artifact.sidecar_name(:db, stamp())])
      File.rename!(sidecar, Path.join(dir, "sidecar"))
      File.ln_s!(Path.join(dir, "sidecar"), sidecar)
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :not_regular} = component(set, :db)
    end

    test "refuses a set whose work directory is still here", %{dir: dir} do
      dump!(dir)
      File.mkdir_p!(Path.join([dir, ".work", stamp()]))
      assert {:error, :in_progress} = Set.from_files(dir, stamp())
    end

    test "nothing of the stamp here, and a stamp that isn't one", %{dir: dir} do
      assert {:error, :not_found} = Set.from_files(dir, stamp())
      assert {:error, :not_found} = Set.from_files(Path.join(dir, "absent"), stamp())

      for bad <- ["../../etc", "20261340-996199", "", "20261118-031700\n"] do
        assert {:error, :unsafe_stamp} = Set.from_files(dir, bad)
      end
    end

    test "a file of another stamp is not part of the set", %{dir: dir} do
      dump!(dir)
      dump!(dir, "other", "20261119-031700")
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:ok, %{files: [%{name: "kiln-db-20261118-031700.dump"}]}} = component(set, :db)
    end

    test "a subdirectory that can't be listed is said, not taken for empty", %{dir: dir} do
      dump!(dir)
      File.rm_rf!(Path.join(dir, "media"))
      File.write!(Path.join(dir, "media"), "not a directory")
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:ok, _} = component(set, :db)
      assert {:refused, :directory_unreadable} = component(set, :media)
    end
  end

  describe "from_run/2" do
    test "the run's digests are the evidence; `verified` is kept as history only", %{dir: dir} do
      for recorded <- [true, false] do
        run = run([Map.put(dump!(dir), :verified, recorded)])
        assert {:ok, %Set{source: :run, run: ^run} = set} = Set.from_run(run, dir)
        assert {:ok, %{evidence: :run, recorded_verified: ^recorded}} = component(set, :db)
      end
    end

    test "a run with no digest falls back to the sidecar, and says so", %{dir: dir} do
      run = run([Map.put(dump!(dir), :sha256, nil)])
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:ok, %{evidence: :sidecar}} = component(set, :db)
    end

    test "files the run doesn't record are a disagreement the files never win", %{dir: dir} do
      dump!(dir)
      run = run([media!(dir)])
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:refused, :run_and_files_disagree} = component(set, :db)
      assert {:ok, _} = component(set, :media)

      write!(dir, "media", Artifact.part_name(stamp(), 1), "extra")
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:refused, :run_and_files_disagree} = component(set, :media)
    end

    test "a failed run keeps its components; a running one is refused", %{dir: dir} do
      artifact = dump!(dir)
      assert {:ok, set} = Set.from_run(run([artifact], %{status: :failed}), dir)
      assert {:ok, _} = component(set, :db)
      assert {:error, :in_progress} = Set.from_run(run([artifact], %{status: :running}), dir)
    end

    test "unsafe names, repeated kinds and no artifacts are refused", %{dir: dir} do
      artifact = dump!(dir)

      assert {:ok, set} =
               Set.from_run(run([%{artifact | name: "../../etc/passwd"}]), dir)

      assert {:refused, :unsafe_name} = component(set, :db)

      assert {:ok, set} = Set.from_run(run([artifact, artifact]), dir)
      assert {:refused, :ambiguous} = component(set, :db)

      File.rm_rf!(Path.join(dir, "db"))
      assert {:error, :no_artifacts} = Set.from_run(run([]), dir)
      assert {:error, :unsafe_stamp} = Set.from_run(run([artifact], %{stamp: "../x"}), dir)
    end

    test "an encrypted artifact is marked", %{dir: dir} do
      run = run([Map.put(dump!(dir), :encrypted?, true)])
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:ok, %{encrypted: true}} = component(set, :db)
    end
  end

  describe "encrypted (.age) files (#3824)" do
    test "from the files alone, a .dump.age is an encrypted component", %{dir: dir} do
      file = write!(dir, "db", "kiln-db-#{stamp()}.dump.age", "age ciphertext")
      sidecar!(dir, :db, [file])

      assert {:ok, set} = Set.from_files(dir, stamp())

      assert {:ok, %{encrypted: true, evidence: :sidecar, files: [%{name: name}]}} =
               component(set, :db)

      assert name == "kiln-db-#{stamp()}.dump.age"
    end

    test "from the files alone, an encrypted part set is one encrypted component", %{dir: dir} do
      files =
        for name <- Artifact.set_names(stamp(), 2, true), do: write!(dir, "media", name, name)

      sidecar!(dir, :media, files)

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:ok, %{encrypted: true, files: found}} = component(set, :media)
      assert Enum.map(found, & &1.name) == Artifact.set_names(stamp(), 2, true)
    end

    test "plaintext and .age data files of one stamp are two sets: refused", %{dir: dir} do
      dump!(dir)
      write!(dir, "db", "kiln-db-#{stamp()}.dump.age", "age ciphertext")

      files = [
        write!(dir, "media", Artifact.part_name(stamp(), 1), "one"),
        write!(dir, "media", Artifact.part_name(stamp(), 2, true), "two")
      ]

      sidecar!(dir, :media, files)

      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :ambiguous} = component(set, :db)
      assert {:refused, :ambiguous} = component(set, :media)
    end

    test "an encrypted .partial means the set is in progress", %{dir: dir} do
      dump!(dir)
      write!(dir, "db", "kiln-db-#{stamp()}.dump.age.48211-2.partial", "x")
      assert {:ok, set} = Set.from_files(dir, stamp())
      assert {:refused, :in_progress} = component(set, :db)
    end

    test "a run's .age artifact is encrypted whatever its flag says", %{dir: dir} do
      {name, hex, bytes} = write!(dir, "db", "kiln-db-#{stamp()}.dump.age", "age ciphertext")
      run = run([%{kind: :db, name: name, bytes: bytes, sha256: hex, verified: true}])
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:ok, %{encrypted: true}} = component(set, :db)
    end

    test "a .dump.age the run doesn't record makes the run and files disagree", %{dir: dir} do
      run = run([dump!(dir)])
      write!(dir, "db", "kiln-db-#{stamp()}.dump.age", "age ciphertext")
      assert {:ok, set} = Set.from_run(run, dir)
      assert {:refused, :run_and_files_disagree} = component(set, :db)
    end
  end

  describe "to_run/2" do
    test "holds only the chosen, usable components", %{dir: dir} do
      dump!(dir)
      media!(dir, 2)
      {:ok, set} = Set.from_files(dir, stamp())

      assert %{stamp: "20261118-031700", artifacts: [%Artifact{kind: :db}]} =
               Set.to_run(set, [:db])

      assert [%Artifact{kind: :media, parts: [_, _]}] = Set.to_run(set, [:media]).artifacts
      # No digest is claimed for files nothing recorded: the sidecar is the check.
      assert Enum.all?(Set.to_run(set, [:db, :media]).artifacts, &is_nil(&1.sha256))
    end
  end
end
