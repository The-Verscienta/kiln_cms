defmodule KilnCMS.Accounts.Registrations.ExpiryWorker do
  @moduledoc """
  Turns away registrations still unconfirmed after the site's
  `KilnCMS.CMS.SiteRegistration.expire_unconfirmed_after_days` (#2515), every
  site that has it on.

  For each site (`KilnCMS.Accounts.list_org_ids/0`) it reads the setting as
  `KilnCMS.Accounts.RegistrationPolicy.settings/1` does
  (`KilnCMS.OrgSettings.system(:registrations)`), and on a site with a day
  count runs `KilnCMS.Accounts.Registrations.expire_unconfirmed/2`: oldest
  first, at most `Registrations.expiry_cap/0` rows per site per run, each
  through `OrgMembership.:expire_registration` as the `:registration_expiry`
  system actor. The rows become `:rejected`; the accounts are always kept,
  nobody is mailed, and each records `registration_rejected` with
  `expired: true`.

  A site whose setting cannot be read is skipped, never treated as on: the
  setting decides whether anything is rejected at all. A site whose run fails
  is logged and skipped too, so it cannot hold up the others; the run then
  returns an error and Oban retries it. A retry is harmless: a rejected row
  is no longer waiting.

  ## When it runs

  Daily, from the crontab (`:registration_expiry_cron`, default
  `"20 4 * * *"`; `KILN_REGISTRATION_EXPIRY_CRON`, `false` turns it off).
  Deduplicated for an hour, like `KilnCMS.Forms.RetentionWorker`, so
  overlapping runs do not process a site twice at once.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 3600,
      fields: [:worker],
      states: [:scheduled, :available, :executing, :retryable, :suspended, :completed]
    ]

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.Registrations

  @typedoc "Rows turned away, sites skipped (setting unreadable) and sites that failed."
  @type result :: %{
          rejected: non_neg_integer(),
          skipped_sites: non_neg_integer(),
          failed: non_neg_integer()
        }

  @none %{rejected: 0, skipped_sites: 0, failed: 0}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case run() do
      %{failed: 0, rejected: rejected} ->
        if rejected > 0,
          do:
            Logger.info("registration expiry: #{rejected} unconfirmed registrations turned away")

        :ok

      %{failed: failed} ->
        {:error, "registration expiry: #{failed} sites could not be processed"}
    end
  end

  @doc """
  Whether this server schedules the job: `false` when
  `:registration_expiry_cron` (`KILN_REGISTRATION_EXPIRY_CRON`) is off or
  unparseable, so the crontab leaves it out and nothing expires. The console
  reads it to say so beside the setting.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: KilnCMS.Application.cron_expression(:registration_expiry_cron) != nil

  @doc "Expire every site that has the setting on; see the moduledoc."
  @spec run() :: result()
  def run do
    Enum.reduce(Accounts.list_org_ids(), @none, fn org_id, acc ->
      org_id |> expire_org() |> add(acc)
    end)
  end

  defp expire_org(org_id) do
    case RegistrationPolicy.settings(org_id) do
      {:ok, %{expire_unconfirmed_after_days: days}} when is_integer(days) ->
        expire(org_id, days)

      {:ok, _off} ->
        @none

      {:error, :unavailable} ->
        # `RegistrationPolicy` has logged why.
        %{rejected: 0, skipped_sites: 1, failed: 0}
    end
  end

  defp expire(org_id, days) do
    case Registrations.expire_unconfirmed(org_id, days) do
      {:ok, %{rejected: rejected}} ->
        %{rejected: rejected, skipped_sites: 0, failed: 0}

      {:error, error} ->
        not_expired(org_id, error)
    end
  rescue
    # A query raised (a database error): skip this site like one that
    # returned an error. Rows rejected before the raise stay rejected, and a
    # retry picks up the rest.
    error -> not_expired(org_id, error)
  end

  defp not_expired(org_id, error) do
    Logger.warning(
      "registration expiry: org_id=#{org_id} not processed: " <> Exception.message(error)
    )

    %{rejected: 0, skipped_sites: 0, failed: 1}
  end

  defp add(a, b),
    do: %{
      rejected: a.rejected + b.rejected,
      skipped_sites: a.skipped_sites + b.skipped_sites,
      failed: a.failed + b.failed
    }
end
