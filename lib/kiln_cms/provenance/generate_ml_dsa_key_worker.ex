defmodule KilnCMS.Provenance.GenerateMlDsaKeyWorker do
  @moduledoc """
  Generates the instance's ML-DSA-65 content-signing key (#3829), when
  provenance is on, an RSA key resolves and there is no ML-DSA-65 key yet.

  `/setup` makes both keys. This job is for an install that already has its RSA
  one, generated or mounted, and for a scrubbed clone, which gets both of its
  own (`KilnCMS.Staging.Scrub`).

  ## When it runs

  `KilnCMS.Application` enqueues it on boot, ten minutes out, so a rolling
  deploy is normally over first: a node of the previous release can't publish
  the new key. Not where a key exists or this runtime has no ML-DSA-65.
  `config :kiln_cms, :ml_dsa_key_generation_on_boot, false` turns the boot
  enqueue off (the test and e2e builds do). `perform/1` can be run by hand:

      bin/kiln_cms rpc "KilnCMS.Provenance.GenerateMlDsaKeyWorker.perform(%Oban.Job{})"

  Unique among unfinished jobs only: one that finished with nothing to do must
  not stop the next boot from trying.

  ## What it leaves alone

  A key that exists and can't sign (revoked, mounted and unreadable, or stored
  and unusable) is logged, not replaced: see
  `KilnCMS.Provenance.MlDsaKey.describe/1`.

  A clone's RSA key is made by `KilnCMS.Provenance.GenerateKeyWorker`, queued
  with this job, so with no RSA key this one waits a few minutes for it. It
  waits as long on a node without ML-DSA-65, so another one can take it.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 20,
    unique: [
      period: 86_400,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended]
    ]

  require Logger

  alias KilnCMS.Config.Report
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.MlDsaKey

  @snooze_seconds 30
  @max_snoozes 10

  @impl Oban.Worker
  def perform(%Oban.Job{} = job) do
    case Provenance.enabled?() && Provenance.key_status() do
      :available -> generate(MlDsaKey.status(), job)
      :missing -> wait(job)
      _off_or_unusable -> :ok
    end
  end

  # For the RSA key, or for a node that can make this one. Not for ever: an
  # install nobody has set up yet has no RSA key either, and `/setup` makes both.
  defp wait(%{meta: %{"snoozed" => count}}) when count >= @max_snoozes, do: :ok
  defp wait(_job), do: {:snooze, @snooze_seconds}

  defp generate(:missing, _job) do
    # authorize?: false — the action is platform-admin only and a job has no
    # actor. Safe: it takes no input, and an active key is never replaced.
    case MlDsaKey.generate(authorize?: false) do
      {:ok, _done} -> :ok
      # As text: Oban stores what is returned here with the job.
      {:error, reason} -> {:error, MlDsaKey.describe(reason)}
    end
  end

  defp generate(:unavailable, _job), do: {:error, MlDsaKey.describe(:unavailable)}
  defp generate(:available, _job), do: :ok
  defp generate(:unsupported, job), do: wait(job)

  defp generate(problem, _job) do
    Logger.warning(MlDsaKey.describe(problem))
    :ok
  end

  @doc """
  Queue the job ten minutes out, unless one is waiting already, a key exists or
  this runtime has no ML-DSA-65. Never raises: a node must not fail to start
  because this could not be queued.
  """
  @spec enqueue() :: :ok
  def enqueue do
    if Provenance.enabled?() and
         Report.probe(:unavailable, &MlDsaKey.status/0) in [:missing, :unavailable],
       do: insert(),
       else: :ok
  rescue
    error -> log_failure(error)
  end

  defp insert do
    case %{} |> new(schedule_in: 600) |> Oban.insert() do
      {:ok, _job} -> :ok
      {:error, reason} -> log_failure(reason)
    end
  end

  defp log_failure(reason) do
    Logger.warning("ML-DSA-65 signing key generation not queued: #{inspect(reason)}")
    :ok
  end
end
