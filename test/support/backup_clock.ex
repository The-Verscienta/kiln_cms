defmodule KilnCMS.Test.BackupClock do
  @moduledoc "Control the backup script's clock through the test's private PATH."

  def next_stamp!(ctx, stamp) do
    {:ok, at} = KilnCMS.Backups.Artifact.parse_stamp(stamp)
    fixed_clock!(ctx, DateTime.to_unix(at) + 1)
  end

  # Freeze "date -u +FMT" on BSD and GNU. Preserve explicit conversions.
  def fixed_clock!(ctx, epoch) when is_integer(epoch) do
    real = System.find_executable("date")
    path = Path.join(ctx.bin, "date")

    File.write!(path, """
    #!/bin/sh
    case "$2" in -d | -r) exec "#{real}" "$@" ;; esac
    "#{real}" -u -r #{epoch} "$2" 2>/dev/null || exec "#{real}" -u -d @#{epoch} "$2"
    """)

    File.chmod!(path, 0o755)
  end
end
