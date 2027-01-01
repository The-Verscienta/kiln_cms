defmodule KilnCMS.Security.Changes.RecordWebhookEndpointChange do
  @moduledoc """
  The `:webhook_endpoint_changed` audit event (#3800, #4031, #4042): who decided where
  the site's content is sent, and which of it. Built on
  `KilnCMS.Security.Changes.Record`, in the transaction, so the event commits
  or rolls back with the endpoint.

  Declared on `KilnCMS.CMS.WebhookEndpoint`'s `:create`, `:update` and
  `:destroy`. A create and a delete are always recorded; an update only when
  the URL, the on/off switch or the set of events changed, one event for all
  three. The same events in another order, or one listed twice, are no change.

  Switching an endpoint off after repeated failures
  (`:record_delivery_failure`) is the delivery pipeline's doing, not a
  person's, so it does not declare this change. An admin switching it back on
  is recorded.

  The target is the endpoint. Metadata, never the URL, old or new, nor the
  secret:

    * `change` - `"created"`, `"repointed"` (another URL, whatever else
      changed), `"updated"` or `"removed"`;
    * `format` - the delivery format, `"kiln"` or `"slack"`;
    * `added` / `removed` - how many events an update subscribed it to and
      unsubscribed it from; only when the set changed;
    * `enabled` - whether an update left it on; only when that changed;
    * `unpublished_events` - the events carrying unpublished content
      (`KilnCMS.CMS.WebhookEndpoint.carries_drafts?/1`) that its URL receives
      now and did not before, names comma-joined
      (`KilnCMS.Security.Changes.RecordAudienceChange.join/1`). An endpoint
      that is off receives none, so switching one on names those it already
      had, and so does another URL. Left out when there are none;
    * `form_events` - on the same terms, the events carrying what visitors
      typed into a form (`KilnCMS.CMS.WebhookEndpoint.carries_submissions?/1`):
      `form.submitted`.

  Only what the write itself changed counts. An admin's page may have been read
  before the pipeline switched the endpoint off: saving another field there
  does not say the admin did. Such a save may name events the
  endpoint, being off, does not receive until it is switched on.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Changes.StoreWebhookUrl
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.Changes.RecordAudienceChange

  @impl true
  def change(changeset, _opts, context) do
    Record.change(
      changeset,
      [
        type: :webhook_endpoint_changed,
        when: &changed?/2,
        target: fn endpoint, _changeset -> {"webhook_endpoint", endpoint.id} end,
        metadata: fn endpoint, changeset ->
          changeset.action.type
          |> metadata(before(endpoint, changeset), endpoint)
          |> Map.put("format", WebhookEndpoint.format_name(endpoint.format))
        end
      ],
      context
    )
  end

  defp changed?(endpoint, %{action: %{type: :update}} = changeset) do
    before = before(endpoint, changeset)

    before.url != WebhookEndpoint.url(endpoint) or before.active != endpoint.active or
      events(before) != events(endpoint)
  end

  defp changed?(_endpoint, _changeset), do: true

  # The endpoint without this write. A field the write did not touch is taken as
  # the update returned it, so it never counts as changed.
  defp before(endpoint, changeset) do
    for field <- [:active, :events],
        into: %{url: StoreWebhookUrl.url_before(changeset, endpoint)} do
      source =
        if Ash.Changeset.changing_attribute?(changeset, field),
          do: changeset.data,
          else: endpoint

      {field, Map.fetch!(source, field)}
    end
  end

  defp metadata(:create, _before, endpoint),
    do: Map.put(sensitive_events(endpoint, nil), "change", "created")

  defp metadata(:destroy, _before, _endpoint), do: %{"change" => "removed"}

  # nil values are left out by the sanitizer.
  defp metadata(:update, before, endpoint) do
    old = events(before)
    new = events(endpoint)
    repointed? = before.url != WebhookEndpoint.url(endpoint)

    endpoint
    |> sensitive_events(if(repointed?, do: nil, else: before))
    |> Map.merge(%{
      "change" => if(repointed?, do: "repointed", else: "updated"),
      "added" => if(old != new, do: length(new -- old)),
      "removed" => if(old != new, do: length(old -- new)),
      "enabled" => if(before.active != endpoint.active, do: endpoint.active == true)
    })
  end

  # The events worth naming that `endpoint`'s URL receives now and did not
  # `before` (nil: it received nothing from this endpoint).
  defp sensitive_events(endpoint, before) do
    gained = received(endpoint) -- received(before)

    %{
      "unpublished_events" => names(gained, &WebhookEndpoint.carries_drafts?/1),
      "form_events" => names(gained, &WebhookEndpoint.carries_submissions?/1)
    }
  end

  defp names(events, carries?),
    do: events |> Enum.filter(carries?) |> RecordAudienceChange.join()

  # The events an endpoint receives as it is.
  defp received(%{active: true} = endpoint), do: events(endpoint)
  defp received(_inactive_or_nil), do: []

  # Sorted and without repeats, so two lists are equal when the sets are.
  defp events(endpoint), do: endpoint.events |> List.wrap() |> Enum.uniq() |> Enum.sort()
end
