defmodule KilnCMS.Backups.PingWorkerLookupTest do
  @moduledoc """
  What `KilnCMS.Backups.PingWorker` records and retries when its URL's host
  can't be looked up. It matches `KilnCMS.Webhooks.SafeUrl`'s two reasons word
  for word.

  Apart from `KilnCMS.Backups.PingWorkerTest`, and `async: false`, as the
  resolver is node-wide config.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.BackupSchedules

  alias KilnCMS.Backups
  alias KilnCMS.Backups.PingWorker
  alias KilnCMS.Repo
  alias KilnCMS.Test.PinnedFetch

  @moduletag :capture_log

  @host "hc-ping.example.com"

  for {what, answer, sentence, reason} <- [
        {"fails", {:error, :nxdomain}, "the host name could not be resolved", :dns},
        {"times out", {:error, :timeout}, "timed out resolving the host name", :timeout}
      ] do
    test "a lookup that #{what} is recorded and retried" do
      schedule = schedule!(%{ping_url: "https://#{@host}/0b8e5c4a"})

      run =
        Backups.start_run!(
          %{
            stamp: "20261130-000001",
            trigger: "schedule",
            chain_id: Ash.UUID.generate(),
            components: [:db],
            scheduled_components: [:db],
            schedule_ids: [schedule.id]
          },
          actor: Backups.system()
        )

      run = Backups.finish_run!(run, %{offsite_status: :complete}, actor: Backups.system())

      [job] =
        Repo.all(
          from(j in Oban.Job,
            where:
              j.worker == "KilnCMS.Backups.PingWorker" and
                fragment("?->>'run_id'", j.args) == ^run.id
          )
        )

      PinnedFetch.enable!([@host], fn _request -> Req.Response.new(status: 200) end,
        resolve: fn _host -> unquote(answer) end
      )

      assert perform_job(PingWorker, job.args) == {:error, unquote(reason)}
      assert_received {:lookup, @host}

      assert %{last_ping_error: unquote(sentence), last_ping_at: nil} =
               Backups.get_backup_schedule!(schedule.id, actor: Backups.system())
    end
  end
end
