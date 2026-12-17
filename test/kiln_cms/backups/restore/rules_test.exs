defmodule KilnCMS.Backups.Restore.RulesTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Rules` (part of #2226): every decision the restore
  preflight makes, from facts alone. No database, file, clock or command.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Restore.Rules

  defp check(result, section \\ :backup), do: Rules.check(section, :run_record, result, :recorded)

  defp pick(checks, section, id),
    do: Enum.filter(checks, &(&1.section == section and &1.id == id))

  describe "section/1" do
    test "every combination: a block wins, then an unknown; ok and warn never hide them" do
      results = [:ok, :warn, :block, :unknown]

      for a <- results, b <- results, c <- results do
        expected =
          cond do
            :block in [a, b, c] -> :blocked
            :unknown in [a, b, c] -> :incomplete
            true -> :no_blockers_found
          end

        assert Rules.section(Enum.map([a, b, c], &check/1)) == expected
      end
    end

    test "nothing checked is incomplete, not fine" do
      assert Rules.section([]) == :incomplete
    end
  end

  describe "check/5" do
    test "an unknown is never known, and everything else is" do
      for result <- [:ok, :warn, :block], do: assert(check(result).known)
      refute check(:unknown).known
    end

    test "the detail is the code's fixed text, whatever the values" do
      check = Rules.check(:in_app, :extensions, :block, :extension_missing, values: ["VALUEMARK"])
      refute check.detail =~ "VALUEMARK"
      assert check.values == ["VALUEMARK"]
      assert check.detail == Rules.describe(:extension_missing)
    end

    test "only a backup's own file name is shown" do
      shown = fn name ->
        Rules.check(:backup, :sha256, :ok, :checksum_matches, file: name).file
      end

      for name <- ~w(kiln-db-20261118-031700.dump kiln-media-20261118-031700.part01.tar.gz
                     kiln-db-20261118-031700.sha256),
          do: assert(shown.(name) == name)

      for name <- [
            "../../etc/passwd",
            "/var/backups/kiln/db/kiln-db-20261118-031700.dump",
            "kiln-db-20261118-031700.dump\n",
            "kiln-db-20261118-031700\e[31m.dump",
            "",
            nil,
            :name
          ],
          do: assert(shown.(name) == nil)
    end

    test "a long list is cut, and its full count kept" do
      check =
        Rules.check(:in_app, :migrations_unknown, :block, :migrations_unknown,
          values: Enum.to_list(1..50)
        )

      assert length(check.values) == 20
      assert check.count == 50
    end

    test "a code with no text is refused, so none can be shown without one" do
      assert_raise KeyError, fn -> Rules.check(:backup, :set, :block, :made_up_code) end
    end
  end

  describe "verify/1" do
    defp verified(check, result, code \\ nil) do
      Rules.verify([
        %{
          kind: :db,
          file: "kiln-db-20261118-031700.dump",
          check: check,
          result: result,
          code: code,
          detail: "DETAILMARK"
        }
      ])
    end

    test "maps every result to a fixed code, and never carries Verify's detail" do
      for {name, result, code, expected, expected_code} <- [
            {:sha256, :ok, nil, :ok, :checksum_matches},
            {:set_sha256, :ok, nil, :ok, :checksum_matches},
            {:sidecar, :ok, nil, :ok, :sidecar_matches},
            {:pg_restore, :ok, nil, :ok, :archive_lists},
            {:name, :failed, :unsafe_name, :block, :unsafe_name},
            {:present, :failed, :missing, :block, :file_missing},
            {:present, :failed, :not_regular, :block, :not_regular},
            {:present, :failed, :unreadable, :block, :file_unreadable},
            {:sha256, :failed, :changed, :block, :checksum_changed},
            {:set_sha256, :failed, :changed, :block, :checksum_changed},
            {:sha256, :failed, :no_digest, :block, :no_checksum},
            {:sha256, :failed, :unreadable, :block, :file_unreadable},
            {:sidecar, :failed, :sidecar_missing, :block, :sidecar_missing},
            {:sidecar, :failed, :sidecar_changed, :block, :sidecar_mismatch},
            {:sidecar, :failed, :sidecar_malformed, :block, :sidecar_malformed},
            {:pg_restore, :failed, :pg_restore_list, :block, :archive_unreadable},
            {:pg_restore, :failed, :pg_restore_missing, :unknown, :archive_not_listed},
            {:pg_restore, :failed, :pg_restore_stopped, :unknown, :archive_not_listed},
            {:pg_restore, :skipped, :encrypted, :unknown, :archive_encrypted}
          ] do
        assert [%{section: :backup, component: :db, result: ^expected, code: ^expected_code} = c] =
                 verified(name, result, code)

        refute inspect(c) =~ "DETAILMARK"
      end
    end

    test "decryption (#3824): authenticated is ok; every failure blocks with its own code" do
      for {name, result, code, expected, expected_code} <- [
            {:decrypt, :ok, nil, :ok, :decrypted},
            {:decrypt, :failed, :wrong_key, :block, :wrong_key},
            {:decrypt, :failed, :header_damaged, :block, :header_damaged},
            {:decrypt, :failed, :wrong_key_or_damaged, :block, :wrong_key_or_damaged},
            {:decrypt, :failed, :damaged, :block, :encrypted_damaged},
            {:decrypt, :failed, :unreadable, :block, :file_unreadable},
            {:decrypt, :failed, :no_ml_kem, :block, :no_ml_kem},
            {:decrypt, :failed, :key_unreadable, :block, :key_unreadable},
            {:pg_restore, :failed, :decrypt_changed, :block, :files_changed}
          ] do
        assert [%{id: id, result: ^expected, code: ^expected_code} = c] =
                 verified(name, result, code)

        assert id == name
        refute inspect(c) =~ "DETAILMARK"
        assert c.detail == Rules.describe(expected_code)
      end
    end

    test "only the wrong key carries key ids: the ones the backup needs" do
      needed = "sha256:" <> String.duplicate("ab", 32)

      check = fn code ->
        Rules.verify([
          %{
            kind: :db,
            file: "kiln-db-20261118-031700.dump.age",
            check: :decrypt,
            result: :failed,
            code: code,
            key_ids: [needed],
            detail: "DETAILMARK"
          }
        ])
      end

      assert [%{values: [^needed]}] = check.(:wrong_key)
      assert [%{values: []}] = check.(:damaged)
    end

    test "encrypted/2 blocks each encrypted component, with or without a key to read" do
      assert [%{component: :db, code: :encrypted, result: :block}] =
               Rules.encrypted(%{db: true, media: false})

      assert [
               %{component: :db, code: :key_unreadable},
               %{component: :media, code: :key_unreadable}
             ] = Rules.encrypted(%{media: true, db: true}, :key_unreadable)

      assert Rules.describe(:encrypted) =~ "--identity-file"
      assert Rules.describe(:encrypted) =~ "age -d"
    end

    test "a file that isn't here blocks, wherever else it may be" do
      for code <- [:pruned, :off_site_only, :expired, :probably_expired] do
        assert [%{result: :block, code: :file_not_here}] = verified(:present, :skipped, code)
      end
    end

    test "a result or code this release doesn't know is unknown, never ok" do
      assert [%{result: :unknown, code: :unexpected_result}] = verified(:sha256, :failed, :new)
      assert [%{result: :unknown, code: :unexpected_result}] = verified(:new, :ok)
      assert [%{result: :unknown, code: :unexpected_result}] = verified(:sha256, :odd)
    end
  end

  describe "components/2" do
    test "without a request, whatever the set has" do
      assert Rules.components(nil, [:db]) == {[:db], []}
      assert Rules.components(nil, [:db, :media]) == {[:db, :media], []}
    end

    test "asking for one the set lacks blocks, and the others are still checked" do
      assert {[:db],
              [%{section: :backup, component: :media, result: :block, code: :component_missing}]} =
               Rules.components([:db, :media], [:db])

      assert {[], [%{result: :block}]} = Rules.components([:media], [:db])
    end

    test "one the set has and wasn't asked for is left out" do
      assert Rules.components([:db], [:db, :media]) == {[:db], []}
    end
  end

  describe "run/2" do
    test "stored `verified` is history: true and false decide the same" do
      for verified <- [true, false] do
        checks = Rules.run({:ok, %{status: :succeeded, recorded_verified: verified}}, %{db: true})
        assert Enum.all?(checks, &(&1.result == :ok))
      end
    end

    test "a failed run with a verified component says so and blocks only in-app use" do
      for status <- [:failed, :canceled, :skipped] do
        checks = Rules.run({:ok, %{status: status}}, %{db: true, media: false})

        assert [
                 %{result: :warn, code: :run_failed_component_verified, component: :db},
                 %{result: :warn, code: :run_failed, component: :media}
               ] = pick(checks, :backup, :run_status)

        assert [%{result: :block, code: :run_not_succeeded}] = pick(checks, :in_app, :run_status)
        refute Enum.any?(checks, &(&1.section == :backup and &1.result in [:block, :unknown]))
      end
    end

    test "no run is fine; a run that couldn't be read is unknown" do
      assert [%{section: :backup, result: :ok, code: :not_recorded}] = Rules.run({:ok, nil}, %{})

      assert [%{section: :backup, result: :unknown, code: :run_not_read}] =
               Rules.run({:error, :unreachable}, %{})
    end
  end

  describe "in_progress/2" do
    test "only a lock that was read, and holds another backup or none, passes" do
      assert %{result: :ok} = Rules.in_progress({:ok, nil}, "20261118-031700")
      assert %{result: :ok} = Rules.in_progress({:ok, "20261119-031700"}, "20261118-031700")

      assert %{result: :block, code: :in_progress} =
               Rules.in_progress({:ok, "20261118-031700"}, "20261118-031700")

      for error <- [{:error, :unreachable}, {:error, :timeout}, {:error, :refused}] do
        assert %{section: :backup, result: :unknown, code: :lock_not_read} =
                 Rules.in_progress(error, "20261118-031700")
      end
    end
  end

  describe "unchanged/1" do
    test "a change blocks, and one that couldn't be ruled out is unknown" do
      assert %{section: :backup, result: :ok} = Rules.unchanged(:same)
      assert %{section: :backup, result: :block, code: :files_changed} = Rules.unchanged(:changed)
      assert %{section: :backup, result: :unknown} = Rules.unchanged(:unknown)
    end
  end

  describe "migrations/3" do
    defp set(list), do: {:ok, MapSet.new(list)}

    defp migrations(dump, release, live \\ {:error, :unreachable}),
      do: Rules.migrations(dump, release, live)

    test "newer and unknown are separate, both block in-app use, and the backup stays good" do
      checks = migrations(set([1, 2, 5, 9]), set([1, 3, 5]))

      assert [%{result: :block, code: :migrations_newer, values: [9]}] =
               pick(checks, :in_app, :migrations_newer)

      assert [%{result: :block, code: :migrations_unknown, values: [2]}] =
               pick(checks, :in_app, :migrations_unknown)

      assert Enum.all?(pick(checks, :backup, :archive_migrations), &(&1.result == :ok))
      refute Enum.any?(checks, &(&1.section != :in_app and &1.result == :block))
    end

    test "a removed plugin's version blocks in-app use even when live has it too" do
      checks = migrations(set([1, 2, 3]), set([1, 3]), set([1, 2, 3]))

      assert [%{result: :block, values: [2]}] = pick(checks, :in_app, :migrations_unknown)
    end

    test "a matching or older dump has neither, and says how many would run" do
      checks = migrations(set([1]), set([1, 2, 3]))
      assert [%{result: :ok}] = pick(checks, :in_app, :migrations_newer)
      assert [%{result: :ok}] = pick(checks, :in_app, :migrations_unknown)
      assert [%{result: :ok, count: 2}] = pick(checks, :in_app, :migrations_pending)
    end

    test "an unreadable dump is unknown for the backup and for in-app use" do
      checks = migrations({:error, :versions_unreadable}, set([1]))

      assert [%{result: :unknown, code: :migrations_not_read}] =
               pick(checks, :backup, :archive_migrations)

      for id <- [:migrations_newer, :migrations_unknown],
          do: assert([%{result: :unknown}] = pick(checks, :in_app, id))
    end

    test "unreadable release files are unknown for in-app use only" do
      checks = migrations(set([1]), {:error, :duplicate_migrations})
      assert [%{result: :ok}] = pick(checks, :backup, :archive_migrations)
      assert [%{result: :unknown}] = pick(checks, :in_app, :migrations_newer)
    end

    test "the live database's versions are compared both ways, as facts" do
      checks = migrations(set([1, 2]), set([1, 2, 3]), set([1, 3]))

      assert [%{result: :warn, code: :live_differs, values: [2, 3], count: 2}] =
               pick(checks, :in_app, :migrations_live)

      assert [%{result: :ok}] =
               migrations(set([1]), set([1]), set([1])) |> pick(:in_app, :migrations_live)

      for code <- [:table_missing, :locked, :unreachable] do
        assert [%{result: :unknown, code: :live_not_read}] =
                 migrations(set([1]), set([1]), {:error, code}) |> pick(:in_app, :migrations_live)
      end
    end
  end

  describe "versions/3" do
    test "no pair is ever called compatible" do
      for client <- [12, 16, 17, 18, 30], source <- [16, 17, 18], server <- [16, 17, 18, 30] do
        checks = Rules.versions({:ok, client}, {:ok, source}, {:ok, server})
        assert [%{result: :unknown}] = pick(checks, :runbook, :client_server_pair)
        assert [%{result: :unknown}] = pick(checks, :in_app, :client_server_pair)
        refute Enum.any?(checks, &(&1.section == :backup))
      end
    end

    test "a server older than the dump's, or than Kiln supports, blocks in-app use only" do
      checks = Rules.versions({:ok, 18}, {:ok, 18}, {:ok, 17})
      assert [%{result: :block, code: :server_older}] = pick(checks, :in_app, :server_version)
      refute Enum.any?(checks, &(&1.section != :in_app and &1.result == :block))

      checks = Rules.versions({:ok, 18}, {:ok, 15}, {:ok, 15})

      assert [%{result: :block, code: :server_unsupported}] =
               pick(checks, :in_app, :server_version)
    end

    test "an unknown version is unknown" do
      for {source, server} <- [{:unknown, {:ok, 17}}, {{:ok, 17}, {:error, :unreachable}}] do
        checks = Rules.versions({:ok, 17}, source, server)
        assert [%{result: :unknown}] = pick(checks, :in_app, :server_version)
      end
    end
  end

  describe "tool/1" do
    test "restore.sh needs pg_restore; without it the backup isn't called bad" do
      assert [%{section: :runbook, result: :block, code: :pg_restore_missing}] =
               Rules.tool({:error, :pg_restore_missing})

      for code <- [:pg_restore_too_old, :pg_restore_version_unknown] do
        assert [%{section: :runbook, result: :unknown, code: ^code}] = Rules.tool({:error, code})
      end

      assert [%{section: :runbook, result: :ok}] = Rules.tool({:ok, %{major: 17}})
    end
  end

  describe "extensions/2" do
    test "one this server lacks blocks in-app use only" do
      assert [%{section: :in_app, result: :block, code: :extension_missing, values: ["vector"]}] =
               Rules.extensions({:ok, ["citext", "vector"]}, {:ok, ["citext"]})
    end

    test "available still isn't proof that it can be created" do
      assert [%{section: :in_app, result: :unknown, code: :extensions_not_proved}] =
               Rules.extensions({:ok, ["citext"]}, {:ok, ["citext"]})

      assert [%{result: :ok, code: :no_extensions}] = Rules.extensions({:ok, []}, {:ok, []})
    end

    test "either list unread is unknown" do
      assert [%{result: :unknown}] = Rules.extensions(:unknown, {:ok, []})
      assert [%{result: :unknown}] = Rules.extensions({:ok, ["citext"]}, {:error, :timeout})
    end
  end

  describe "role/1 and replica/1" do
    test "a missing right is not proved for a future restore, and never blocks" do
      for superuser <- [true, false], createdb <- [true, false], owner <- [true, false] do
        checks = Rules.role({:ok, %{superuser: superuser, createdb: createdb, owner: owner}})
        assert Enum.all?(checks, &(&1.section == :in_app and &1.result in [:ok, :unknown]))

        assert [%{result: createdb_result}] = pick(checks, :in_app, :role_createdb)
        assert createdb_result == if(superuser or createdb, do: :ok, else: :unknown)

        assert [%{result: owner_result}] = pick(checks, :in_app, :role_owner)
        assert owner_result == if(superuser or owner, do: :ok, else: :unknown)
      end

      assert Enum.all?(Rules.role({:error, :no_privilege}), &(&1.result == :unknown))
    end

    test "a replica blocks in-app use; unread is unknown" do
      assert [%{section: :in_app, result: :block, code: :database_is_replica}] =
               Rules.replica({:ok, true})

      assert [%{result: :ok}] = Rules.replica({:ok, false})
      assert [%{result: :unknown}] = Rules.replica({:error, :timeout})
    end
  end

  describe "directory/1 and host_tools/2" do
    test "another backup directory is a warning: the files are checked where they are" do
      for same <- [:same, :unpinned] do
        assert %{section: :backup, result: :ok} = Rules.directory(same)
      end

      assert %{result: :warn, code: :other_directory} = Rules.directory(:other)
      assert %{result: :warn, code: :directory_not_known} = Rules.directory(:unknown)
    end

    test "a missing tool blocks the runbook, and only when the component needs it" do
      none = %{tar: false, sha256: false}
      assert [%{id: :checksum_tool, result: :block}] = Rules.host_tools([:db], none)

      assert [%{id: :checksum_tool, result: :block}, %{id: :tar, result: :block}] =
               Rules.host_tools([:db, :media], none)

      checks = Rules.host_tools([:media], %{tar: true, sha256: true})
      assert Enum.all?(checks, &(&1.section == :runbook and &1.result == :ok))
    end
  end

  describe "what is always said" do
    test "in-app restore isn't available, whatever else is found" do
      assert [%{section: :in_app, result: :block, code: :in_app_unavailable, known: true}] =
               pick(Rules.always([:db]), :in_app, :availability)
    end

    test "the key is never checked" do
      assert [%{result: :unknown, known: false, code: :not_checked, detail: detail}] =
               pick(Rules.always([:db]), :runbook, :secret_key)

      assert detail =~ "SECRET_KEY_BASE"
    end

    test "restore.sh's target is never checked, and media alone needs no key" do
      for components <- [[:db], [:media], [:db, :media]] do
        assert [%{result: :unknown, code: :target_not_checked}] =
                 pick(Rules.always(components), :runbook, :target)
      end

      assert pick(Rules.always([:media]), :runbook, :secret_key) == []
    end
  end

  describe "encrypted/1 and media/1" do
    test "an encrypted component blocks the backup section" do
      assert [%{section: :backup, component: :db, result: :block, code: :encrypted} = check] =
               Rules.encrypted(%{db: true, media: false})

      # The decrypt hint (#3824): the exact age command, then restore.sh.
      assert check.detail =~ "age -d -i <key file> -o <its name without .age> <file>"
      assert check.detail =~ "scripts/restore.sh"
    end

    test "media storage is a fact: it never touches the backup or the runbook" do
      for storage <- [:local, :s3, :other],
          layout <- [:one_root, :separate, :not_local, :unknown] do
        checks = Rules.media(%{storage: storage, layout: layout})
        assert [%{section: :in_app, component: :media}] = checks
      end
    end
  end
end
