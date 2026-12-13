defmodule KilnCMS.Security.Posture.Checks.PreOperationBackupsTest do
  @moduledoc """
  `core.pre_operation_backups` (#2228): warns while
  `BACKUP_BEFORE_ALLOW_FAILURE` lets an operation run after a failed backup.

  `async: false`: it changes the VM-wide `KilnCMS.Backups.Before` env.
  """
  use ExUnit.Case, async: false

  import KilnCMS.PostureFixtures, only: [context: 2]

  alias KilnCMS.Security.Posture.Checks.PreOperationBackups

  setup do
    original = Application.get_env(:kiln_cms, KilnCMS.Backups.Before, [])
    backups = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(backups, :enabled, true))

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups.Before, original)
      Application.put_env(:kiln_cms, KilnCMS.Backups, backups)
    end)
  end

  test "passes when a failed backup stops every operation" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before, [])

    assert %{status: :pass, summary: summary, facts: %{allow_failure: [], enabled: true}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    refute summary =~ "No backup is taken"
  end

  test "warns while the override names an operation" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before, allow_failure: [:migrate])

    assert %{status: :warn, summary: summary, facts: %{allow_failure: ["migrate"]}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_BEFORE_ALLOW_FAILURE"
    assert summary =~ "migrate"
  end

  test "is not applicable while no operation takes a backup, override or not" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
      migrate: false,
      empty_trash: false,
      delete_form: false,
      allow_failure: [:migrate, :empty_trash, :delete_form]
    )

    assert %{status: :n_a, summary: summary, facts: %{enabled: false}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_BEFORE_MIGRATE=false"
    assert summary =~ "BACKUP_BEFORE_EMPTY_TRASH=false"
    assert summary =~ "BACKUP_BEFORE_DELETE_FORM=false"

    Application.put_env(:kiln_cms, KilnCMS.Backups.Before, allow_failure: [:migrate])
    Application.put_env(:kiln_cms, KilnCMS.Backups, enabled: false)

    assert %{status: :n_a, summary: summary} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_ENABLED=false"
  end

  test "still warns about an editor operation's override while the migrate backup is off" do
    for allowed <- [[:migrate, :empty_trash, :delete_form], [:empty_trash]] do
      Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
        migrate: false,
        allow_failure: allowed
      )

      assert %{status: :warn, summary: summary, facts: %{enabled: true}} =
               PreOperationBackups.run(context(nil, build_env: :prod))

      assert summary =~ "lets these run after a failed backup: empty_trash"
      assert summary =~ "No backup is taken before migrate (BACKUP_BEFORE_MIGRATE=false)."
    end
  end

  test "does not warn about an override for an operation that takes no backup" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
      delete_form: false,
      allow_failure: [:delete_form]
    )

    assert %{status: :pass, summary: summary, facts: %{allow_failure: ["delete_form"]}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "No backup is taken before delete_form (BACKUP_BEFORE_DELETE_FORM=false)."
  end

  test "names the operations that take no backup when it passes" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
      empty_trash: false,
      delete_form: false
    )

    assert %{status: :pass, summary: summary} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "A failed backup stops the operation it was taken for."

    assert summary =~
             "No backup is taken before empty_trash, delete_form " <>
               "(BACKUP_BEFORE_EMPTY_TRASH=false, BACKUP_BEFORE_DELETE_FORM=false)."
  end

  test "lists only the overridden operations whose backup is on" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
      empty_trash: false,
      allow_failure: [:migrate, :empty_trash, :delete_form]
    )

    assert %{status: :warn, summary: summary} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "after a failed backup: migrate, delete_form."
    assert summary =~ "No backup is taken before empty_trash (BACKUP_BEFORE_EMPTY_TRASH=false)."
  end

  test "points at a stable docs anchor" do
    assert %{docs_url: url} = PreOperationBackups.run(context(nil, build_env: :prod))
    assert String.ends_with?(url, "docs/security-posture.md#pre-operation-backups")
  end

  test "is a deployment check" do
    assert PreOperationBackups.scope() == :deployment
    assert PreOperationBackups.id() == "core.pre_operation_backups"
  end
end
