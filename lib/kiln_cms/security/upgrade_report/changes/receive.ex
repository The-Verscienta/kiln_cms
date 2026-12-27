defmodule KilnCMS.Security.UpgradeReport.Changes.Receive do
  @moduledoc """
  What receiving a `KilnCMS.Security.UpgradeReport` does besides storing it,
  all in the report's own transaction:

    * stamps `credential_id` from the actor (`KilnCMS.Security.Updater`),
      never from input. An actor without a credential is refused whatever
      the policy said;
    * for a terminal outcome that names a request, closes that request when
      it may (`KilnCMS.Security.UpgradeRequest.closable_by?/3`, judged on
      the row locked and on the database's clock; then `:close`, which
      records its own event). A request that is missing, ended, out of time
      or claimed by another credential is left as it is, and the report is
      stored all the same;
    * records `upgrade_report_received` in the instance security log, saying
      whether a request was closed, and says the same on the report it
      returns (`report.__metadata__.closed_request?`), for the answer the
      updater gets.

  The request is read and closed as `KilnCMS.Security.upgrades_system/0`:
  the updater's own grants stop at the open request and its claim. A read or
  a write here that fails, or an event that cannot be written, fails the
  report, and nothing is stored.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpgradeReport
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMS.Security.UpgradeRequest.Clock

  @impl true
  def change(changeset, _opts, context) do
    changeset
    # In a hook, so a caller the policy refuses is told so, not this.
    |> Ash.Changeset.before_action(&stamp_credential(&1, context.actor))
    |> Ash.Changeset.after_action(fn changeset, report ->
      with {:ok, closed?} <- close_request(report),
           :ok <- record(changeset, report, closed?) do
        {:ok, Ash.Resource.put_metadata(report, :closed_request?, closed?)}
      end
    end)
  end

  defp stamp_credential(changeset, %Updater{credential_id: id}) when is_binary(id),
    do: Ash.Changeset.force_change_attribute(changeset, :credential_id, id)

  defp stamp_credential(changeset, _actor) do
    Ash.Changeset.add_error(
      changeset,
      Ash.Error.Changes.InvalidChanges.exception(
        fields: [:credential_id],
        message: "a report needs the updater's credential"
      )
    )
  end

  defp close_request(%{request_id: request_id} = report) when is_binary(request_id) do
    if UpgradeReport.terminal?(report.outcome),
      do: close_named(report),
      else: {:ok, false}
  end

  defp close_request(_report), do: {:ok, false}

  defp close_named(report) do
    with {:ok, request} <-
           Security.get_upgrade_request_for_update(
             report.request_id,
             actor: Security.upgrades_system(),
             authorize_with: :error,
             not_found_error?: false
           ) do
      close(request, report)
    end
  end

  defp close(nil, _report), do: {:ok, false}

  defp close(request, report) do
    arguments = %{credential_id: report.credential_id, outcome: Atom.to_string(report.outcome)}

    with true <- UpgradeRequest.closable_by?(request, report.credential_id, Clock.now()),
         {:ok, _closed} <-
           Security.close_upgrade_request(request, arguments, actor: Security.upgrades_system()) do
      {:ok, true}
    else
      false -> {:ok, false}
      {:error, error} -> {:error, error}
    end
  end

  defp record(changeset, report, closed?) do
    result =
      Recorder.record(:upgrade_report_received,
        scope: :instance,
        target_type: "upgrade_report",
        target_id: report.id,
        metadata: %{
          "outcome" => to_string(report.outcome),
          "reason" => report.reason && to_string(report.reason),
          "from_version" => report.from_version,
          "to_version" => report.to_version,
          "trigger" => to_string(report.trigger),
          "request_id" => report.request_id,
          "credential_id" => report.credential_id,
          "closed_request" => closed?
        },
        request: changeset.context[Recorder.context_key()]
      )

    case result do
      {:error, error} -> {:error, error}
      _ok_or_skipped -> :ok
    end
  end
end
