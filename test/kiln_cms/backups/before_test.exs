defmodule KilnCMS.Backups.BeforeTest do
  @moduledoc """
  `KilnCMS.Backups.Before` (#2228): the skip / try / override decision, the
  `BACKUP_BEFORE_ALLOW_FAILURE` names, and the operator sentences.

  `async: false`: it changes the VM-wide `KilnCMS.Backups` and
  `KilnCMS.Backups.Before` env and OS environment variables.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Backups.Before
  alias KilnCMS.Config.Env

  @var "BACKUP_BEFORE_ALLOW_FAILURE"

  setup do
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    before = Application.get_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(backups, :enabled, true))
    Application.put_env(:kiln_cms, Before, [])

    on_exit(fn ->
      System.delete_env(@var)
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
      Application.put_env(:kiln_cms, Before, before)
    end)
  end

  defp allow(value) do
    System.put_env(@var, value)
    Env.list_of(@var, Before.allow_failure_names())
  end

  describe "BACKUP_BEFORE_ALLOW_FAILURE as runtime.exs reads it" do
    test "names operations, or all of them" do
      assert {:ok, names} = allow("migrate")
      assert Before.parse_allow_failure(names) == [:migrate]

      assert {:ok, names} = allow(" Empty_Trash , migrate")
      assert Enum.sort(Before.parse_allow_failure(names)) == [:empty_trash, :migrate]

      assert {:ok, names} = allow("all")
      assert :migrate in Before.parse_allow_failure(names)
    end

    test "an unknown name warns and overrides nothing, never read as all" do
      for value <- ["bogus", "migrate,bogus", "*", ","] do
        stderr = capture_io(:stderr, fn -> assert allow(value) == :unrecognized end)
        assert stderr =~ @var
      end
    end
  end

  describe "before/2" do
    test "takes the backup" do
      assert Before.before(:migrate, fn -> {:ok, %{stamp: "x"}} end) == {:ok, %{stamp: "x"}}
    end

    test "a failure blocks" do
      assert Before.before(:migrate, fn -> {:error, :no_pg_dump} end) == {:error, :no_pg_dump}
    end

    test "a failure the override covers goes ahead, but the backup is still tried" do
      Application.put_env(:kiln_cms, Before, allow_failure: [:migrate])
      test = self()

      take = fn ->
        send(test, :tried)
        {:error, :no_pg_dump}
      end

      assert Before.before(:migrate, take) == {:ok, {:overridden, :no_pg_dump}}
      assert_received :tried
    end

    test "an override for another operation does not cover migrate" do
      Application.put_env(:kiln_cms, Before, allow_failure: [:empty_trash, :delete_form])
      assert Before.before(:migrate, fn -> {:error, :no_pg_dump} end) == {:error, :no_pg_dump}
    end

    test "not configured skips without trying" do
      refute_take = fn -> flunk("tried a backup that is not configured") end

      Application.put_env(:kiln_cms, Before, migrate: false)
      assert Before.before(:migrate, refute_take) == {:ok, {:skipped, :operation_off}}

      Application.put_env(:kiln_cms, KilnCMS.Backups, enabled: false)
      assert Before.before(:migrate, refute_take) == {:ok, {:skipped, :disabled}}
    end

    test "a missing tool is a failure, not 'not configured'" do
      assert Before.skip_reason(:migrate) == nil

      assert {:error, :no_database_url} =
               Before.before(:migrate, fn -> {:error, :no_database_url} end)
    end
  end

  test "settings fall back to their defaults" do
    assert Before.migrate_reuse_minutes() == 10
    assert Before.migrate_timeout_ms() == 60 * 60_000
    assert Before.allow_failure() == []
    assert Before.label(:migrate) == "pre-migrate"

    Application.put_env(:kiln_cms, Before,
      migrate_reuse_minutes: -1,
      migrate_timeout_ms: 0,
      allow_failure: :all
    )

    assert Before.migrate_reuse_minutes() == 10
    assert Before.migrate_timeout_ms() == 60 * 60_000
    assert Before.allow_failure() == []
  end

  test "describe/1 names variables, never a path or a URL" do
    reasons = [
      :disabled,
      :operation_off,
      :no_database_url,
      :no_pg_dump,
      :no_pg_restore,
      {:refused, :refused_conninfo},
      {:insufficient_space,
       %{component: :db, path: "/var/backups/kiln/db", free: 1024, needed: 300 * 1_048_576}},
      {:exit_status, "pg_dump", 1, "could not open /var/backups/kiln/db/x: postgres://u:pw@h/db"},
      {:exit_status, "pg_dump", :timeout, ""},
      {:exit_status, "pg_restore", 1, "/var/backups/kiln/db/x"},
      {:lock_wait, 60_000},
      :database_mismatch,
      :database_unconfirmed,
      :no_stamp,
      {:file, "BACKUP_DIR", :eacces},
      {:operation_off, :empty_trash},
      {:operation_off, :delete_form},
      :keep_timeout,
      :no_directory,
      :not_here,
      :not_queued,
      {:keep, :set_taken},
      {:keep, :backup_dir_elsewhere},
      :busy,
      :too_many_backups,
      :backup_timeout,
      :expired,
      :retried,
      :not_an_admin,
      :not_covered,
      {:backup_failed, "no_pg_dump"},
      {:read_holds, "DBConnection.ConnectionError"},
      %RuntimeError{message: "/var/backups/kiln/db u:pw@h"},
      {:weird, "/var/backups/kiln/db"}
    ]

    for reason <- reasons do
      text = Before.describe(reason)
      refute text =~ "/var/", inspect(reason)
      refute text =~ "u:pw@", inspect(reason)
      refute text =~ "%{", inspect(reason)
    end

    assert Before.describe({:file, "BACKUP_DIR", :eacces}) ==
             "Could not write BACKUP_DIR (permission denied)."
  end

  describe "describe_for_operator/1 (#3842)" do
    test "an unknown reason keeps its detail for the boot log, credentials redacted" do
      reason =
        {:weird, "postgres://kiln:hunter2secret@db.internal/kiln",
         password: "s3cr3tvalue", opts: %{"api_key" => "k3yvalue99"}}

      # The site admin's sentence: the kind only.
      assert Before.describe(reason) == "The backup failed (weird)."

      text = Before.describe_for_operator(reason)
      assert text =~ "The backup failed (weird). Detail: {:weird, "
      assert text =~ "postgres://***@db.internal/kiln"
      refute text =~ "hunter2secret"
      refute text =~ "s3cr3tvalue"
      refute text =~ "k3yvalue99"
      assert text =~ ~S{password: "***"}
    end

    test "an exception's message reaches the operator, redacted" do
      text = Before.describe_for_operator(%RuntimeError{message: "token=abcdef123456 refused"})
      assert text =~ "The backup failed (RuntimeError). Detail: %RuntimeError{"
      assert text =~ "token=***"
      refute text =~ "abcdef123456"
    end

    test "a .keep reason none of its sentences knows keeps its detail too" do
      text = Before.describe_for_operator({:keep, {:odd, "token=abcdef123456"}})
      assert text =~ "with a .keep marker (odd). Detail: {:keep, {:odd, "
      refute text =~ "abcdef123456"
    end

    test "the detail is bounded" do
      text = Before.describe_for_operator({:weird, String.duplicate("x", 50_000)})
      assert String.length(text) < 1_100
    end

    test "a known reason gets its sentence alone" do
      for reason <- [
            :disabled,
            :no_pg_dump,
            {:exit_status, "pg_dump", 1, "pg_dump: error: postgres://u:pw@h/db"},
            {:file, "BACKUP_DIR", :eacces},
            :keep_timeout
          ] do
        assert Before.describe_for_operator(reason) == Before.describe(reason), inspect(reason)
      end
    end
  end
end
