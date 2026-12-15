defmodule KilnCMS.Forms.RetentionWorker do
  @moduledoc """
  Deletes form entries past their retention, every form of every site (#2265).

  For each site (`KilnCMS.Accounts.list_org_ids/0`) it lists the forms and
  runs `FormSubmission`'s `:prune_expired` on each, as the retention prune's
  own system actor (`KilnCMS.Forms.Retention.system/0`, `:form_retention`).
  The action works out each form's cutoff itself, deletes in batches of its
  own transaction each (#3813), and records one `form_entries_deleted`
  security event for each form it deleted from; this worker only walks the
  list.

  One form or site that fails is logged and skipped, so it cannot hold up
  every other site's deletions. A form whose prune raises, rather than
  returning an error, counts as failed too (#3843); the run then returns an error, and Oban
  retries it. A retry is harmless: a pruned entry no longer matches.

  ## When it runs

  Daily, from the crontab (`:form_retention_cron`, default `"40 3 * * *"`;
  `KILN_FORM_RETENTION_CRON`, `false` turns it off). Deduplicated for an
  hour, like `KilnCMS.Jobs.PrivateArgsScrub`.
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
  alias KilnCMS.CMS
  alias KilnCMS.Forms.Retention

  @typedoc "Entries deleted, and the forms or sites that could not be pruned."
  @type result :: %{deleted: non_neg_integer(), failed: non_neg_integer()}

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    case run() do
      %{failed: 0, deleted: deleted} ->
        if deleted > 0, do: Logger.info("form retention: #{deleted} entries deleted")
        :ok

      %{failed: failed} ->
        {:error, "form retention: #{failed} forms or sites could not be pruned"}
    end
  end

  @doc """
  Whether this server schedules the job: `false` when `:form_retention_cron`
  (`KILN_FORM_RETENTION_CRON`) is off or unparseable, so the crontab leaves
  it out and no entry is deleted. The console reads it to hide deletion
  dates that would not be kept (#3813).
  """
  @spec enabled?() :: boolean()
  def enabled?, do: KilnCMS.Application.cron_expression(:form_retention_cron) != nil

  @doc "Prune every form of every site; see the moduledoc."
  @spec run() :: result()
  def run do
    Enum.reduce(Accounts.list_org_ids(), %{deleted: 0, failed: 0}, fn org_id, acc ->
      org_id |> prune_org() |> add(acc)
    end)
  end

  defp prune_org(org_id) do
    actor = Retention.system()

    case CMS.list_forms(actor: actor, authorize?: true, authorize_with: :error, tenant: org_id) do
      {:ok, forms} ->
        Enum.reduce(forms, %{deleted: 0, failed: 0}, fn form, acc ->
          form |> prune_form(org_id, actor) |> add(acc)
        end)

      {:error, error} ->
        Logger.warning(
          "form retention: forms of org_id=#{org_id} not readable: #{Exception.message(error)}"
        )

        %{deleted: 0, failed: 1}
    end
  end

  defp prune_form(form, org_id, actor) do
    case CMS.prune_expired_form_submissions(form.id, actor: actor, tenant: org_id) do
      {:ok, deleted} -> %{deleted: deleted, failed: 0}
      {:error, error} -> not_pruned(form, org_id, error)
    end
  rescue
    # The prune's own queries raise (a database error, a cutoff out of
    # range): skip this form like one that returned an error. Batches it
    # committed before the raise stay deleted, and a retry picks up the rest.
    error -> not_pruned(form, org_id, error)
  end

  defp not_pruned(form, org_id, error) do
    Logger.warning(
      "form retention: form_id=#{form.id} org_id=#{org_id} not pruned: " <>
        Exception.message(error)
    )

    %{deleted: 0, failed: 1}
  end

  defp add(a, b), do: %{deleted: a.deleted + b.deleted, failed: a.failed + b.failed}
end
