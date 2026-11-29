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

    assert %{status: :pass, facts: %{allow_failure: [], enabled: true}} =
             PreOperationBackups.run(context(nil, build_env: :prod))
  end

  test "warns while the override names an operation" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before, allow_failure: [:migrate])

    assert %{status: :warn, summary: summary, facts: %{allow_failure: ["migrate"]}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_BEFORE_ALLOW_FAILURE"
    assert summary =~ "migrate"
  end

  test "is not applicable while no backup is taken before migrations, override or not" do
    Application.put_env(:kiln_cms, KilnCMS.Backups.Before,
      migrate: false,
      allow_failure: [:migrate]
    )

    assert %{status: :n_a, summary: summary, facts: %{enabled: false}} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_BEFORE_MIGRATE=false"

    Application.put_env(:kiln_cms, KilnCMS.Backups.Before, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, enabled: false)

    assert %{status: :n_a, summary: summary} =
             PreOperationBackups.run(context(nil, build_env: :prod))

    assert summary =~ "BACKUP_ENABLED=false"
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
