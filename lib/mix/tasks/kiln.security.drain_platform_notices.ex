defmodule Mix.Tasks.Kiln.Security.DrainPlatformNotices do
  @shortdoc "Deliver pending platform notices before rolling back to v1.13.0"

  @moduledoc """
  Deliver the platform notices still pending (#3509): v1.13.0 cannot load
  them, so one left pending when the last node on this release stops is
  never sent.

      mix kiln.security.drain_platform_notices --dry-run
      mix kiln.security.drain_platform_notices

  `--dry-run` lists what it would deliver and sends nothing. Prints one line
  per notice (its id and when it was raised), a summary, and whether rolling
  back now loses one. Exits non-zero when a notice could not be delivered.
  See `KilnCMS.Security.PlatformNoticeDrain`.

  In a release (no Mix), on a node still on this release:
  `bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'`.
  """
  use Mix.Task

  @requirements ["app.start"]

  @impl Mix.Task
  def run(argv) do
    {opts, _rest} = OptionParser.parse!(argv, strict: [dry_run: :boolean])

    result = KilnCMS.Security.PlatformNoticeDrain.run(dry_run: opts[:dry_run] == true)
    shell = Mix.shell()
    Enum.each(KilnCMS.Security.PlatformNoticeDrain.report(result), &shell.info/1)

    if result.failed != [], do: exit({:shutdown, 1})
  end
end
