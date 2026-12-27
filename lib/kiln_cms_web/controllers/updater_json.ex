defmodule KilnCMSWeb.UpdaterJSON do
  @moduledoc """
  The bodies of the updater's endpoints (`/api/updater/*`, ADR 0121,
  `KilnCMSWeb.UpdaterController`).

  The open request, from `GET /api/updater/request` and
  `POST /api/updater/request/claim`:

      {
        "version": 1,
        "request": {
          "id": "0c0f6a52-…",
          "target_version": "1.19.0",
          "state": "claimed",
          "expires_at": "2026-12-25T14:00:00Z",
          "claimed_by_me": true
        }
      }

  With no open request the GET answers `"request": null`.

  A stored report, from `POST /api/updater/reports`:

      {
        "version": 1,
        "report": {
          "id": "5d3b9c1e-…",
          "outcome": "upgraded",
          "reason": null,
          "trigger": "button",
          "from_version": "1.18.2",
          "to_version": "1.19.0",
          "request_id": "0c0f6a52-…",
          "reported_at": "2026-12-25T13:05:12Z"
        },
        "closed_request": true
      }

  Every field is chosen here, one by one; none is derived from the row, so a
  column added to `KilnCMS.Security.UpgradeRequest` or
  `KilnCMS.Security.UpgradeReport` stays private until it is added here on
  purpose. Never emitted: the claim id, any credential's id, who asked.

  ## The contract

    * **Additive only**, from the release these endpoints shipped in, like
      `KilnCMSWeb.PluginHealthJSON`: a field may be added, never removed,
      renamed or retyped. `version` changes only for a change that breaks
      that, and then only alongside a major release. The updater and the app
      are different versions by design, so an updater must ignore a field it
      does not know.
    * **Open value sets.** `state`, `outcome`, `reason` and `trigger` may
      gain a value in a later release. A value this release has no name for
      is `"unknown"`, and an updater must read a `state` it does not know as
      "not mine to act on".
    * `state` is `pending` or `claimed` today: no other state is open.
      `claimed_by_me` is whether the credential that asked holds the claim;
      it is `false` on a pending request.
    * `outcome` and `reason` are what was **stored**, which can differ from
      what was sent: a name this release does not know is stored as
      `unknown` (an outcome or a trigger) or `other` (a reason).
    * `closed_request` is whether this report closed the request it names.
      `false` is not an error: the request may have ended already, or belong
      to another credential.
    * Times are UTC, ISO 8601, to the second.
  """

  alias KilnCMS.Security.UpgradeReport
  alias KilnCMS.Security.UpgradeRequest

  @version 1

  @doc "The bodies' `version`: bumped only for a change that breaks the contract."
  @spec version() :: pos_integer()
  def version, do: @version

  @doc """
  The body for the open `request` (or `nil`, when none is open), as seen by
  the credential `credential_id`.
  """
  @spec show(%{request: UpgradeRequest.t() | nil, credential_id: String.t()}) :: map()
  def show(%{request: nil}), do: %{"version" => @version, "request" => nil}

  def show(%{request: %UpgradeRequest{} = request, credential_id: credential_id}) do
    %{
      "version" => @version,
      "request" => %{
        "id" => request.id,
        "target_version" => request.target_version,
        "state" => name(request.state),
        "expires_at" => timestamp(request.expires_at),
        "claimed_by_me" =>
          request.state == :claimed and is_binary(credential_id) and
            request.claimed_by_credential_id == credential_id
      }
    }
  end

  @doc "The body for a stored `report`, and whether it closed the request it names."
  @spec report(%{report: UpgradeReport.t(), closed_request: boolean()}) :: map()
  def report(%{report: %UpgradeReport{} = report, closed_request: closed?}) do
    %{
      "version" => @version,
      "report" => %{
        "id" => report.id,
        "outcome" => name(report.outcome),
        "reason" => name(report.reason),
        "trigger" => name(report.trigger),
        "from_version" => report.from_version,
        "to_version" => report.to_version,
        "request_id" => report.request_id,
        "reported_at" => timestamp(report.reported_at)
      },
      "closed_request" => closed? == true
    }
  end

  # A value a newer release wrote (`KilnCMS.Types.UnknownAtom`) is "unknown":
  # its text is not this release's to hand out.
  defp name(nil), do: nil
  defp name(value) when is_atom(value), do: Atom.to_string(value)
  defp name(_unknown), do: "unknown"

  defp timestamp(%DateTime{} = at), do: at |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp timestamp(nil), do: nil
end
