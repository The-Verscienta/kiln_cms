defmodule KilnCMSWeb.PublishChangesComponents do
  @moduledoc """
  What the content list says about its bulk **Publish changes**
  (`KilnCMS.CMS.BulkPublishChanges`): the question before it runs, the counts
  after, and the list of what was refused, each with its reason and a link.
  """
  use KilnCMSWeb, :html

  alias KilnCMSWeb.WorkflowMessages

  @doc "The question, for the planned items that have changes to publish."
  @spec confirm_prompt([map()]) :: String.t()
  def confirm_prompt(plan) do
    ngettext(
      "Publish the unpublished changes of %{count} item? Everything waiting on it goes live immediately, including what other people saved.",
      "Publish the unpublished changes of %{count} items? Everything waiting on them goes live immediately, including what other people saved.",
      Enum.count(plan, &(&1.status == :pending))
    )
  end

  attr :plan, :list, required: true, doc: "`BulkPublishChanges.plan/2`"

  @doc "The ticked items the run leaves alone, if any. It describes the question."
  def confirm_rest(assigns) do
    assigns = assign(assigns, :counts, Enum.frequencies_by(assigns.plan, & &1.status))

    ~H"""
    <div id="bulk-confirm-rest" class="order-last basis-full text-xs empty:hidden">
      <p :if={count = @counts[:skipped]}>
        {ngettext(
          "%{count} other selected item has no unpublished changes and stays as it is.",
          "%{count} other selected items have no unpublished changes and stay as they are.",
          count
        )}
      </p>
      <p :if={count = @counts[:unreadable]}>
        {ngettext(
          "%{count} other selected item could not be checked just now and stays as it is.",
          "%{count} other selected items could not be checked just now and stay as they are.",
          count
        )}
      </p>
      <p :if={count = @counts[:gone]}>{counted(:gone, count)}</p>
    </div>
    """
  end

  @doc "How many were published, skipped, refused and gone, as sentences."
  @spec summary([map()]) :: String.t()
  def summary(results) do
    counts = Enum.frequencies_by(results, & &1.status)

    [
      ngettext(
        "Published the changes of %{count} item.",
        "Published the changes of %{count} items.",
        Map.get(counts, :published, 0)
      )
      | for(
          status <- [:skipped, :refused, :gone],
          count = counts[status],
          do: counted(status, count)
        )
    ]
    |> Enum.join(" ")
  end

  defp counted(:skipped, count) do
    ngettext(
      "%{count} item skipped: it has no unpublished changes.",
      "%{count} items skipped: they have no unpublished changes.",
      count
    )
  end

  defp counted(:refused, count) do
    ngettext(
      "%{count} item refused: the reason is above the list.",
      "%{count} items refused: the reasons are above the list.",
      count
    )
  end

  defp counted(:gone, count),
    do: ngettext("%{count} item no longer exists.", "%{count} items no longer exist.", count)

  @doc """
  The refused `results`, each with its `:message` for `actor` on `org`. Worked
  out once, after the run: a policy's refusal reads settings to say why.
  """
  @spec refused([map()], map(), map()) :: [map()]
  def refused(results, actor, org) do
    for %{status: :refused} = result <- results,
        do: Map.put(result, :message, reason(result, actor, org))
  end

  attr :refused, :list, required: true, doc: "`refused/3`"

  @doc "The refused items. Closed with the LiveView's `close_publish_report` event."
  def report(assigns) do
    ~H"""
    <section
      id="publish-changes-report"
      aria-labelledby="publish-changes-report-title"
      class="rounded-lg border border-warning/30 bg-warning/10 px-3 py-2 text-sm"
    >
      <div class="flex items-start justify-between gap-3">
        <h2 id="publish-changes-report-title" class="font-medium">
          {ngettext(
            "The changes of %{count} item were not published",
            "The changes of %{count} items were not published",
            length(@refused)
          )}
        </h2>
        <button type="button" phx-click="close_publish_report" class="btn btn-sm btn-default">
          {gettext("Close")}
        </button>
      </div>
      <ul class="mt-1 max-h-72 space-y-1 overflow-y-auto">
        <li :for={result <- @refused} id={"publish-changes-refused-#{result.id}"}>
          <.link
            navigate={~p"/editor/content/#{result.kind}/#{result.id}"}
            class="font-medium underline underline-offset-2"
          >
            {result.title || gettext("An item that could not be read")}
          </.link>
          <span class="block text-base-content/70">{result.message}</span>
        </li>
      </ul>
    </section>
    """
  end

  defp reason(%{reason: :stale}, _actor, _org),
    do:
      gettext(
        "It was changed after you chose Publish changes. Check it, then publish its changes again."
      )

  defp reason(%{reason: :severity}, _actor, _org),
    do:
      gettext(
        "The change touches a safety field. Open it to publish and say how much the change matters."
      )

  defp reason(%{reason: :change_note}, _actor, _org),
    do:
      gettext(
        "This site asks why for every change to this type. Open it to publish and give a reason."
      )

  defp reason(%{reason: :conflict}, _actor, _org),
    do:
      gettext(
        "The live page was changed after this draft was saved. Open it to choose which version to keep."
      )

  defp reason(%{reason: :unreadable}, _actor, _org),
    do: gettext("This item could not be checked just now. Try again.")

  defp reason(%{reason: error, kind: kind}, actor, org) do
    resource =
      case KilnCMS.CMS.ContentTypes.get(kind, org.id) do
        # A dynamic type is stored as an entry.
        %{resource: resource} -> resource || KilnCMS.CMS.Entry
        nil -> nil
      end

    WorkflowMessages.error("publish_changes", error, actor: actor, org: org, resource: resource)
  rescue
    # Why can't be read just now. The run is done, so its report is not lost for it.
    error ->
      if KilnCMS.Accounts.Scoping.lookup_error?(error),
        do: gettext("You don't have permission to do that."),
        else: reraise(error, __STACKTRACE__)
  end
end
