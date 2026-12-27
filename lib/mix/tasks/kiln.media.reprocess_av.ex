defmodule Mix.Tasks.Kiln.Media.ReprocessAv do
  @shortdoc "Re-enqueue audio/video items missing a duration or a poster (#3295)"

  @moduledoc """
  Runs `KilnCMS.Media.AVWorker` again for every audio or video item without a
  duration, and every public video without a poster.

      mix kiln.media.reprocess_av
      mix kiln.media.reprocess_av --org <uuid>

  A release has no Mix: there, run `KilnCMS.Release.reprocess_av/1` through
  `bin/kiln_cms rpc`.

  An upload whose processing met a storage outage recovers by itself once the
  store answers (`KilnCMS.Media.DeriveSweepWorker`). This is for the items it
  doesn't know about: uploaded before the upgrade that added it, given up on
  after 32 days, or processed while ffmpeg wasn't installed.

  Work runs on the `:media` Oban queue at the lowest priority, and an item
  with a job already waiting is not enqueued twice. A file ffprobe can't
  measure stays without a duration, so it is enqueued again on every run.
  """

  use Mix.Task

  alias KilnCMS.Media.Regeneration

  @switches [org: :string]

  @impl Mix.Task
  def run(args) do
    {opts, _argv} = OptionParser.parse!(args, strict: @switches)
    Mix.Task.run("app.start")

    org_id = opts[:org] || KilnCMS.Accounts.default_org_id()
    if warning = Regeneration.av_tools_warning(), do: Mix.shell().info(warning)

    org_id
    |> Regeneration.run_av()
    |> Regeneration.describe_av(org_id)
    |> Mix.shell().info()
  end
end
