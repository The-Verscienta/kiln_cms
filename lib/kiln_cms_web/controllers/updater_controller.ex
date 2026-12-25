defmodule KilnCMSWeb.UpdaterController do
  @moduledoc """
  The three endpoints the updater calls (ADR 0121): the program outside the
  app that verifies a signed release and swaps the image.
  `KilnCMSWeb.UpdaterJSON` has the bodies and their contract.

    * `GET /api/updater/request`: the open upgrade request, or
      `"request": null`. Writes nothing and records nothing, so it is safe to
      poll.
    * `POST /api/updater/request/claim` with `{"claim_id": "…"}`: take the
      open request, under a random id the updater makes up (16 to 64
      letters, digits, `_` and `-`; a uuid will do). The same id from the
      same credential again answers the same request, unchanged, so a lost
      answer does not strand the updater.
    * `POST /api/updater/reports` with `{"outcome", "reason", "trigger",
      "from_version", "to_version", "request_id"}`: store what the updater
      did or refused. A terminal outcome closes the request it names, when
      this credential may close it.

  ## Who may call them

  The updater's credential and nothing else
  (`KilnCMSWeb.Plugs.UpdaterAuth`): every other request, a platform
  administrator's session or API key included, is the plug's one `401`. The
  credential then reaches exactly these three actions, and the policies on
  `KilnCMS.Security.UpgradeRequest` and `KilnCMS.Security.UpgradeReport` are
  the only gate: this controller checks nothing itself. The credential on a
  claim and on a report is the actor's own, never an input.

  These routes are **not** behind the console's admin allowlist: the updater
  runs on the host and calls the site's public address, and the credential
  has its own networks. They grant no cross-origin access
  (`KilnCMSWeb.Plugs.ApiCORS` leaves them alone) and are not in the OpenAPI
  document.

  ## Answers

  | Status | `code` | When |
  |---|---|---|
  | 200 | | the open request (or none), or the claimed request |
  | 201 | | the report was stored |
  | 401 | `invalid_updater_token` | no valid updater token; also a claim whose credential was revoked or expired while the claim was being made |
  | 404 | `no_open_request` | a claim when no request is open: none was asked for, or it was cancelled, closed or ran out of time |
  | 409 | `claimed_by_another` | a claim of a request held under another claim id, or by another credential |
  | 422 | `invalid_claim_id` | a claim whose `claim_id` is missing or not of that shape |
  | 422 | `invalid_report` | a report with no outcome or trigger, a value that is not a lowercase name, a version that is not a final `X.Y.Z`, no `from_version` or `to_version` when the outcome is not `refused`, or a `request_id` that is not a uuid |
  | 503 | `temporarily_unavailable` | a report that is well formed but could not be stored just now (its security event could not be written, or the request it names ended while it was being closed), with `retry-after: 5`; nothing was changed, send it again |
  | 429 | `too_many_requests` | the `:auth` rate limit, per address, with `retry-after` |
  | 500 | `internal_server_error` | a database or server failure; nothing was changed, ask again |

  An outcome, reason or trigger this release has no name for is **not** a
  `422`: it is stored as `unknown` or `other`. Every answer, refusals
  included, is `cache-control: private, no-store`.
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.Security
  alias KilnCMS.Security.Errors.UpgradeRequestRefused
  alias KilnCMS.Security.UpgradeRequest
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.UpdaterJSON

  @report_fields ~w(outcome reason trigger from_version to_version request_id)

  @doc "The open upgrade request, or none."
  def show(conn, _params) do
    actor = Ash.PlugHelpers.get_actor(conn)

    case Security.open_upgrade_request(actor: actor) do
      {:ok, request} ->
        json(conn, UpdaterJSON.show(%{request: request, credential_id: actor.credential_id}))

      {:error, error} ->
        failed(conn, error, "read")
    end
  end

  @doc "Claim the open upgrade request under the `claim_id` sent."
  def claim(conn, params) do
    actor = Ash.PlugHelpers.get_actor(conn)
    claim_id = params["claim_id"]

    if UpgradeRequest.claim_id?(claim_id) do
      claim_open(conn, actor, claim_id)
    else
      ApiError.send(
        conn,
        :unprocessable_entity,
        "invalid_claim_id",
        "claim_id must be 16 to 64 letters, digits, underscores or hyphens."
      )
    end
  end

  defp claim_open(conn, actor, claim_id) do
    with {:ok, %UpgradeRequest{} = open} <- Security.open_upgrade_request(actor: actor),
         {:ok, claimed} <-
           Security.claim_upgrade_request(open, %{claim_id: claim_id},
             actor: actor,
             context: Security.Recorder.context(conn)
           ) do
      json(conn, UpdaterJSON.show(%{request: claimed, credential_id: actor.credential_id}))
    else
      {:ok, nil} -> no_open_request(conn)
      {:error, error} -> claim_refused(conn, error, UpgradeRequestRefused.reason(error))
    end
  end

  defp claim_refused(conn, _error, :claimed_by_another) do
    ApiError.send(
      conn,
      :conflict,
      "claimed_by_another",
      "The upgrade request is claimed under another claim id, or by another credential."
    )
  end

  # It ended between the read and the claim.
  defp claim_refused(conn, _error, :not_open), do: no_open_request(conn)

  # The credential was revoked, or ran out, between the plug and the claim's
  # lock: the answer a revoked credential gets at the plug.
  defp claim_refused(conn, _error, :credential_not_live),
    do: KilnCMSWeb.Plugs.UpdaterAuth.refuse(conn)

  defp claim_refused(conn, error, _reason), do: failed(conn, error, "claim")

  defp no_open_request(conn),
    do: ApiError.send(conn, :not_found, "no_open_request", "No upgrade request is open.")

  @doc "Store a report of what the updater did or refused."
  def report(conn, params) do
    actor = Ash.PlugHelpers.get_actor(conn)

    with {:ok, attrs} <- report_attrs(params),
         {:ok, report} <-
           Security.report_upgrade(attrs,
             actor: actor,
             context: Security.Recorder.context(conn)
           ) do
      closed? = Ash.Resource.get_metadata(report, :closed_request?) == true

      conn
      |> put_status(:created)
      |> json(UpdaterJSON.report(%{report: report, closed_request: closed?}))
    else
      :error -> invalid_report(conn)
      {:error, error} -> report_refused(conn, error)
    end
  end

  # `422` only when every error is about a field the updater sent. An
  # invalid-class error that is not (the request it names ended between the
  # report's two looks at it, say) says nothing against the report: the same
  # report may go through, so it is a `503`, not "your report is malformed".
  defp report_refused(conn, %Ash.Error.Invalid{errors: errors} = error) do
    if errors != [] and Enum.all?(errors, &about_input?/1) do
      invalid_report(conn)
    else
      Logger.warning(
        "Updater report not stored, and not for its input: " <>
          inspect(Enum.map(errors, & &1.__struct__))
      )

      try_again(conn, error)
    end
  end

  # The updater's own right to report was settled by the plug and the policy
  # before the action ran, so a refusal here is one inside it: the write of
  # the security event, or the close of the request, was refused. The report
  # is not at fault for that either.
  defp report_refused(conn, %Ash.Error.Forbidden{} = error) do
    Logger.warning("Updater report not stored: a write inside it was refused")
    try_again(conn, error)
  end

  defp report_refused(conn, error), do: failed(conn, error, "report")

  defp about_input?(%type{field: field})
       when type in [
              Ash.Error.Changes.InvalidAttribute,
              Ash.Error.Changes.InvalidArgument,
              Ash.Error.Changes.Required
            ],
       do: report_field?(field)

  defp about_input?(%Ash.Error.Changes.InvalidChanges{fields: fields})
       when is_list(fields) and fields != [],
       do: Enum.all?(fields, &report_field?/1)

  defp about_input?(_error), do: false

  defp report_field?(field) when is_atom(field), do: Atom.to_string(field) in @report_fields
  defp report_field?(field), do: field in @report_fields

  defp try_again(conn, _error) do
    conn
    |> put_resp_header("retry-after", "5")
    |> ApiError.send(
      :service_unavailable,
      "temporarily_unavailable",
      "The report could not be stored just now. Nothing was changed; send it again."
    )
  end

  # The six fields, each a string or absent (`null` is absent). Anything
  # else under one of those names is refused here, so the resource is only
  # ever handed text.
  defp report_attrs(params) do
    Enum.reduce_while(@report_fields, {:ok, %{}}, fn field, {:ok, attrs} ->
      case params[field] do
        nil -> {:cont, {:ok, attrs}}
        value when is_binary(value) -> {:cont, {:ok, Map.put(attrs, field, value)}}
        _other -> {:halt, :error}
      end
    end)
  end

  defp invalid_report(conn) do
    ApiError.send(
      conn,
      :unprocessable_entity,
      "invalid_report",
      "The report is not valid: outcome and trigger are required lowercase names, reason is " <>
        "optional, from_version and to_version are final X.Y.Z versions (required unless the " <>
        "outcome is refused), and request_id is a uuid."
    )
  end

  defp failed(conn, error, what) do
    # The error's class only: never the request, the report or a credential.
    Logger.error("Updater #{what} failed: #{inspect(Ash.Error.to_error_class(error).__struct__)}")

    ApiError.send(
      conn,
      :internal_server_error,
      "internal_server_error",
      "The request could not be served. Nothing was changed; try again."
    )
  end
end
