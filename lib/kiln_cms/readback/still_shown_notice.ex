defmodule KilnCMS.Readback.StillShownNotice do
  @moduledoc """
  Telling a site's admins that a page went on showing a document after it was
  withdrawn (#3980).

  A withdrawal's read-back check (`KilnCMS.Readback`) that ends **Still shown**
  is on the document's governance page, and nobody opens that page until they
  already suspect something. So each admin gets a notice in the bell, and an
  email.

  ## When

  Once per check, as it settles, not once per look. Only a withdrawal that ends
  `:stale` (`due?/1`), one the sweep expired in that state included. A page Kiln
  could not reach, or could not tell about, says nothing: neither is a sighting
  of the document.

  The write that settles the check queues the job
  (`KilnCMS.Readback.StillShownWorker`) in its own transaction, as a backup
  run's report is (ADR 0094), so a node that dies right after cannot lose it.
  The job may run twice, and an admin still gets one row and one email per check
  (`KilnCMS.Notifications.record_once_per_check!/2`).

  Nothing is sent when the news is old by the time the job runs: the document
  is live again, or a newer check of the same page is already open.

  ## When it stops being so

  A settled check never changes, but the page may, and nobody looks at it
  again. So the words are in the past tense and carry the time of the look:
  they stay true in an inbox that keeps its read rows. The notice stops asking
  for attention, by being marked read, once a newer check of the same document
  at the same endpoint opens or verifies (`resolve/1`). An endpoint has one
  target per content type, so that is the same target, or the one that took its
  place.

  Marking read is best effort: when it fails, what is left is an unread notice
  that is still true as it is worded.

  ## What it says, and to whom

  The endpoint by its masked URL (`KilnCMS.Webhooks.display_url/1`, ADR 0028),
  never the one it is sent to. The document's title is in the bell only: what
  was withdrawn may be the title itself, and a mail leaves the site.

  To `KilnCMS.Webhooks.HealthNotice.recipients/1` of the check's own site: the
  people who hear that its webhooks fail. `User.notify_on_webhook_failure` mutes
  the email only.
  """
  require Ash.Query
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User.Senders.SendStillShown
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ReadbackCheck
  alias KilnCMS.Notifications
  alias KilnCMS.Readback
  alias KilnCMS.Webhooks
  alias KilnCMS.Webhooks.HealthNotice

  @event :withdrawn_page_still_shown

  @doc "The notification event this module writes."
  @spec event() :: :withdrawn_page_still_shown
  def event, do: @event

  @doc "Whether `check` is a withdrawal that ended with the document still shown."
  @spec due?(struct()) :: boolean()
  def due?(%{kind: :withdraw} = check), do: Readback.outcome(check) == :stale
  def due?(_check), do: false

  @doc """
  Tell the site's admins about the check `check_id`, unless they were told or it
  is old news. For `KilnCMS.Readback.StillShownWorker`: raises when something
  could not be read, and returns `{:error, :not_all_told}` when an admin could
  not be told, or an account could not be judged, so the job runs again. One
  admin's failure stops no other's, and nobody is told twice.
  """
  @spec announce(Ash.UUID.t(), Ash.UUID.t()) :: :ok | {:error, :not_all_told}
  def announce(check_id, org_id) do
    # With its endpoint and delivery, as `Readback.for_document/4` reads it: the
    # delivery's copy of the address outlives the endpoint.
    check =
      CMS.get_readback_check!(
        check_id,
        [
          not_found_error?: false,
          load: [
            endpoint: Ash.Query.select(CMS.WebhookEndpoint, [:url]),
            delivery: Ash.Query.select(CMS.WebhookDelivery, [:endpoint_url, :payload])
          ]
        ] ++ Readback.read_opts(org_id)
      )

    cond do
      is_nil(check) or not due?(check) ->
        :ok

      # Old news. An earlier run may have told some admins before it was.
      Readback.live?(check) or overtaken?(check) ->
        mark_read([check.id], check.document_id, check.org_id)

      true ->
        tell(check)
    end
  end

  @doc """
  `check` has opened, or verified: mark the unread notices about the other
  withdrawals of its document at its endpoint read, for every admin of the
  site. Not by the clock: it answers for the page as it is now, so whichever was
  dispatched first, the other's sighting is over. Returns `:ok`; never raises.
  """
  @spec resolve(struct()) :: :ok
  def resolve(%{endpoint_id: nil}), do: :ok

  def resolve(%{id: id, endpoint_id: endpoint_id, document_id: document_id, org_id: org_id}) do
    ReadbackCheck
    |> Ash.Query.filter(
      endpoint_id == ^endpoint_id and document_id == ^document_id and id != ^id and
        kind == :withdraw and state == :stale and not is_nil(settled_at)
    )
    |> Ash.Query.select([:id])
    |> checks(org_id)
    |> Enum.map(& &1.id)
    |> mark_read(document_id, org_id)
  rescue
    error -> not_marked(id, Exception.message(error))
  catch
    # A pool that times out exits, and this runs behind a publish too.
    kind, _reason -> not_marked(id, kind)
  end

  defp mark_read([], _document_id, _org_id), do: :ok

  defp mark_read(check_ids, document_id, org_id) do
    for admin <- HealthNotice.recipients(org_id) do
      with {:error, _errors} <-
             Notifications.mark_still_shown_read(admin, org_id, document_id, check_ids),
           do: not_marked(document_id, "refused for admin #{admin.id}")
    end

    :ok
  end

  defp not_marked(what, why) do
    Logger.error("Still-shown notices not marked read for #{what}: #{why}")
    :ok
  end

  # A newer check that is, or was, looked at. A superseded one may have been
  # late when it opened, which its time does not show.
  defp overtaken?(%{endpoint_id: nil}), do: false

  defp overtaken?(check) do
    %{endpoint_id: endpoint_id, document_id: document_id, transitioned_at: at} = check

    ReadbackCheck
    |> Ash.Query.filter(
      endpoint_id == ^endpoint_id and document_id == ^document_id and
        transitioned_at > ^at and state != :superseded
    )
    |> Ash.Query.select([:id])
    |> Ash.Query.limit(1)
    |> checks(check.org_id)
    |> Enum.any?()
  end

  defp checks(query, org_id),
    do: CMS.list_readback_checks!([query: query] ++ Readback.read_opts(org_id))

  defp tell(check) do
    endpoint = endpoint(check)
    looked_at = check.last_stale_at || check.settled_at

    Logger.warning(
      "Read-back check #{check.id}: the page fed by #{endpoint} still showed " <>
        "#{check.document_type} #{check.document_id} after it was withdrawn"
    )

    org =
      Accounts.get_organization!(check.org_id, actor: Accounts.system(), authorize_with: :error)

    row = %{
      org_id: org.id,
      event: @event,
      content_type: check.document_type,
      content_id: check.document_id,
      block_id: nil,
      title: title(check),
      excerpt: excerpt(endpoint, looked_at),
      actor_id: nil,
      actor_name: nil,
      # What the excerpt is made of, so the bell and the inbox can say it in
      # the reader's language (`KilnCMSWeb.NotificationText`).
      details: %{
        "check_id" => check.id,
        "endpoint" => endpoint,
        "looked_at" => DateTime.to_iso8601(looked_at)
      }
    }

    mail = %{
      document_type: check.document_type,
      document_id: check.document_id,
      endpoint: endpoint,
      looked_at: looked_at
    }

    {admins, unreadable} = HealthNotice.judged_recipients(org.id)
    told = for admin <- admins, do: tell(admin, org, row, mail)

    # A check that opened meanwhile found no rows to mark. Whichever of the two
    # comes last sees the other.
    if overtaken?(check), do: mark_read([check.id], check.document_id, org.id)

    if unreadable == 0 and Enum.all?(told), do: :ok, else: {:error, :not_all_told}
  end

  # The mail is queued with the row, or neither is kept.
  defp tell(admin, org, row, mail) do
    row
    |> Map.put(:user_id, admin.id)
    |> Notifications.record_once_per_check!(fn ->
      if admin.notify_on_webhook_failure and admin.email,
        do: SendStillShown.deliver(admin, org, mail)
    end)

    true
  rescue
    error ->
      Logger.error("Admin #{admin.id} not told of a page: " <> Exception.message(error))
      false
  end

  defp excerpt(endpoint, at) do
    "The page fed by #{endpoint} still showed it when Kiln last looked, " <>
      "on #{Calendar.strftime(at, "%Y-%m-%d %H:%M")} UTC."
  end

  # As `KilnCMS.Webhooks.RetractionLost` names it: an `unpublished` payload
  # carries the title, a `deleted` one the slug.
  defp title(%{delivery: %{payload: %{} = payload}, document_id: id}) do
    Enum.find_value(["title", "slug"], id, fn key ->
      case payload[key] do
        value when is_binary(value) and value != "" -> String.slice(value, 0, 200)
        _none -> nil
      end
    end)
  end

  defp title(%{document_id: id}), do: id

  defp endpoint(%{endpoint: %{url: url}}) when is_binary(url), do: Webhooks.display_url(url)

  defp endpoint(%{delivery: %{endpoint_url: url}}) when is_binary(url),
    do: Webhooks.display_url(url)

  defp endpoint(_neither), do: "a deleted endpoint"
end
