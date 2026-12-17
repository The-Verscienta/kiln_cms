defmodule Mix.Tasks.Kiln.Backup.Preflight do
  @shortdoc "Check a backup before a restore. Restores nothing"

  @moduledoc """
  Check one backup in this backup directory, and facts about the app's
  database. Restores nothing, and is designed not to change anything
  (`KilnCMS.Backups.Restore.Preflight`). In-app restore isn't available; to
  restore, use `scripts/restore.sh`.

      mix kiln.backup.preflight <stamp|id> [--components db,media] [--identity-file PATH] [--json]

  An encrypted backup (`.age`) is checked only with a key:
  `--identity-file` (an absolute path to an age post-quantum key file) or the
  configured key in key mode. Its plaintext stays in memory and goes only
  into `pg_restore`'s standard input.

  Exit 0 means only that the checks finished and the backup section is
  neither blocked nor incomplete. It doesn't mean that a restore will work.

  Unlike the other `mix kiln.backup.*` tasks, this one starts only the repo:
  starting the whole application writes files. Mix itself may still compile
  the checkout first. The files are checked even without a database.

  #{KilnCMS.Backups.Restore.Report.risks()}

  `bin/backup preflight` in a release. Flags, JSON keys and exit codes (0, 1,
  or 2 for a usage error) are `KilnCMS.Backups.CLI`'s; see
  `docs/backup-cli.md`.
  """
  use Mix.Task

  # `KilnCMS.Backups.CLI.switches(:preflight)`, written out so the switch
  # contract test can read it; compiling fails when the two differ.
  @switches [json: :boolean, components: :string, identity_file: :string, help: :boolean]
  if @switches != KilnCMS.Backups.CLI.switches(:preflight),
    do: raise(CompileError, description: "@switches differ from CLI.switches(:preflight)")

  @impl Mix.Task
  def run(argv), do: KilnCMS.Backups.CLI.mix_preflight(argv)
end
