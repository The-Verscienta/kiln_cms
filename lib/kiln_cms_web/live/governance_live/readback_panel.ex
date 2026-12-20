defmodule KilnCMSWeb.GovernanceLive.ReadbackPanel do
  @moduledoc """
  "What consumer pages showed" on the governance trail (#3951): one row per
  read-back check, with what it expected, how it ended and every look behind
  that.

  The words are chosen not to claim more than was seen. A look is one anonymous
  request from this server, so the panel says what *the page showed Kiln*, and
  never what readers saw. And whether a check is still going is decided by
  `KilnCMS.Readback.outcome/1`, not by the state, which a check that ended
  without an answer keeps as it was.

  `governance_readback_test.exs` fails when a state or a reason has no words
  here.
  """
  use KilnCMSWeb, :html

  import KilnCMSWeb.GovernanceLive.Times

  # The newest, on the page; the JSON export has them all.
  @shown 50

  attr :checks, :list, required: true, doc: "`readback_checks` of `KilnCMS.Governance.trail/3`"

  def readback_panel(assigns) do
    assigns =
      assigns
      |> assign(:rows, Enum.take(assigns.checks, @shown))
      |> assign(:total, length(assigns.checks))

    ~H"""
    <section id="readback-checks" class="space-y-3">
      <div>
        <h2 class="text-lg font-medium">{gettext("What consumer pages showed")}</h2>
        <p class="text-sm text-base-content/70">
          {gettext(
            "After a webhook is answered, Kiln requests the page you approved and compares the revision it carries. Each look is one anonymous request from this server: another CDN region, a browser cache or an open tab may differ. Times are UTC."
          )}
        </p>
      </div>
      <p :if={@rows == []} class="text-sm text-base-content/70">
        {gettext(
          "No checks for this item. A check is made once a page address is approved for its content type."
        )}
        <.link navigate={~p"/editor/webhooks"} class="link">{gettext("Open webhooks")}</.link>
      </p>
      <div
        :if={@rows != []}
        class="overflow-x-auto"
        tabindex="0"
        role="group"
        aria-label={gettext("Read-back checks")}
      >
        <table class="table">
          <thead>
            <tr>
              <th scope="col">{gettext("When")}</th>
              <th scope="col">{gettext("Change")}</th>
              <th scope="col">{gettext("Page")}</th>
              <th scope="col">{gettext("Expected")}</th>
              <th scope="col">{gettext("Webhook answered")}</th>
              <th scope="col">{gettext("Result")}</th>
              <th scope="col">{gettext("Time taken")}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={check <- @rows} id={"readback-#{check.id}"} class="align-top">
              <td class="whitespace-nowrap text-base-content/70">
                {when_str(check.transitioned_at)}
              </td>
              <td class="whitespace-nowrap">{kind_label(check.kind)}</td>
              <td class="max-w-xs text-xs" data-role="page">
                <code :if={check.page_url} class="block break-all">{check.page_url}</code>
                <span :if={is_nil(check.page_url)} class="text-base-content/70">
                  {gettext("address not known")}
                </span>
                <span class="mt-1 block truncate text-base-content/70">
                  {check.endpoint_url || "—"}
                  <i :if={is_nil(check.endpoint_id)}>({gettext("deleted endpoint")})</i>
                </span>
              </td>
              <td class="text-xs" data-role="expected">{expected(check)}</td>
              <td class="whitespace-nowrap text-xs text-base-content/70">
                {when_str(check.acknowledged_at)}
              </td>
              <td class="min-w-64 space-y-1 text-xs" data-role="result">
                <.badge variant={outcome_variant(check.outcome)}>
                  {outcome_label(check.outcome)}
                </.badge>
                <p>{outcome_detail(check)}</p>
                <.looks check={check} />
              </td>
              <td class="whitespace-nowrap text-xs" data-role="elapsed">{took(check.elapsed)}</td>
            </tr>
          </tbody>
        </table>
      </div>
      <p :if={@total > length(@rows)} class="text-xs text-base-content/70">
        {gettext("The newest %{shown} of %{total} checks. The JSON export has them all.",
          shown: length(@rows),
          total: @total
        )}
      </p>
      <p :if={@rows != []} class="text-xs text-base-content/70">
        {gettext(
          "Time taken is a range: the page changed some time between two looks. Checks are kept for %{days} days.",
          days: KilnCMS.CMS.ReadbackCheck.retention_days()
        )}
      </p>
    </section>
    """
  end

  attr :check, :map, required: true

  defp looks(assigns) do
    ~H"""
    <details :if={@check.observations != []}>
      <summary class="text-base-content/70">
        {ngettext("%{count} look", "%{count} looks", @check.looks)}
        <span class="sr-only">
          {gettext("at the page for the change of %{at}", at: when_str(@check.transitioned_at))}
        </span>
      </summary>
      <ol class="mt-1 space-y-1">
        <li :for={look <- @check.observations}>
          <span class="whitespace-nowrap text-base-content/70">
            {Calendar.strftime(look.at, "%Y-%m-%d %H:%M:%S")}
          </span>
          {look_label(look)}
          <span :if={look.http_status} class="text-base-content/70">
            (HTTP {look.http_status})
          </span>
        </li>
      </ol>
      <p :if={@check.address_last_showed} class="mt-1 text-base-content/70" data-role="address">
        {address_label(@check.address_last_showed)}
      </p>
    </details>
    """
  end

  # ── Words ──────────────────────────────────────────────────────────────────

  defp kind_label(:publish), do: gettext("Published")
  defp kind_label(:update), do: gettext("Live edit")
  defp kind_label(:withdraw), do: gettext("Withdrawn")
  defp kind_label(other), do: to_string(other)

  defp expected(%{kind: :withdraw, withdrawal_condition: :gone}),
    do: gettext("The page answers 404 or 410")

  defp expected(%{kind: :withdraw, withdrawal_condition: :marker}),
    do: gettext("The page carries the withdrawn marker")

  defp expected(%{kind: :withdraw}), do: "—"

  defp expected(check) do
    gettext("The revision of %{at}, or a newer one",
      at: Calendar.strftime(check.expected_revision, "%Y-%m-%d %H:%M:%S")
    )
  end

  @doc "A check's outcome (`KilnCMS.Readback.outcome/1`), as its badge reads."
  @spec outcome_label(atom() | struct()) :: String.t()
  def outcome_label(:in_progress), do: gettext("In progress")
  def outcome_label(:no_answer), do: gettext("Ended without an answer")
  def outcome_label(:verified), do: gettext("Change seen")
  def outcome_label(:stale), do: gettext("Still the old version")
  def outcome_label(:unreachable), do: gettext("Page not reached")
  def outcome_label(:unsupported), do: gettext("Can't tell")
  def outcome_label(:not_delivered), do: gettext("Webhook not delivered")
  def outcome_label(:superseded), do: gettext("Replaced")
  def outcome_label(other), do: to_string(other)

  defp outcome_variant(:verified), do: "success"
  defp outcome_variant(:stale), do: "error"
  defp outcome_variant(:not_delivered), do: "error"
  defp outcome_variant(:unreachable), do: "warning"
  defp outcome_variant(:unsupported), do: "warning"
  defp outcome_variant(:no_answer), do: "warning"
  defp outcome_variant(:in_progress), do: "info"
  defp outcome_variant(_superseded_or_unknown), do: "neutral"

  defp outcome_detail(%{outcome: :in_progress, observations: []} = check) do
    if check.acknowledged_at,
      do: gettext("The webhook was answered. The page has not been looked at yet."),
      else: gettext("Waiting for the endpoint to answer the webhook.")
  end

  defp outcome_detail(%{outcome: :in_progress} = check) do
    gettext("So far: %{result} Next look: %{at}.",
      result: check.observations |> List.last() |> look_label(),
      at: when_str(check.next_look_at)
    )
  end

  defp outcome_detail(%{outcome: :no_answer, acknowledged_at: nil}),
    do:
      gettext(
        "It was never known whether the endpoint answered the webhook, so the page was not looked at."
      )

  defp outcome_detail(%{outcome: :no_answer}),
    do:
      gettext(
        "The webhook was answered, but no look at the page was finished in time to mean anything."
      )

  defp outcome_detail(%{outcome: :not_delivered}),
    do: gettext("The webhook was given up on, so the page was not looked at.")

  defp outcome_detail(%{outcome: :superseded}),
    do: gettext("A newer change, or a change to the approved address, took its place.")

  defp outcome_detail(%{observations: [_ | _] = looks}), do: looks |> List.last() |> look_label()
  defp outcome_detail(_unknown), do: nil

  @doc "What one look found, as a sentence."
  @spec look_label(%{
          required(:state) => term(),
          required(:reason) => term(),
          optional(atom()) => term()
        }) ::
          String.t()
  def look_label(%{state: :verified}), do: gettext("The page showed what was expected.")
  def look_label(%{reason: nil, state: state}), do: outcome_label(state)
  def look_label(%{reason: reason}), do: reason_label(reason)

  @doc "A reason code of `KilnCMS.CMS.ReadbackObservation`, as a sentence."
  @spec reason_label(atom() | struct()) :: String.t()
  def reason_label(:dns), do: gettext("The page's host name could not be looked up.")
  def reason_label(:connection), do: gettext("The connection to the page failed.")
  def reason_label(:timeout), do: gettext("The page did not answer in time.")

  def reason_label(:blocked_address),
    do: gettext("The host points to a private address, which Kiln does not request.")

  def reason_label(:busy), do: gettext("This server was too busy to make the request.")

  def reason_label(:http_status),
    do: gettext("The page answered with a status that is not a page.")

  def reason_label(:redirect), do: gettext("The page redirects, and Kiln does not follow.")
  def reason_label(:no_marker), do: gettext("The page carries no revision marker.")
  def reason_label(:bad_marker), do: gettext("The page's revision marker could not be read.")

  def reason_label(:other_document),
    do: gettext("The page carries the marker of another document.")

  def reason_label(:ambiguous_revision),
    do:
      gettext(
        "The page showed a revision that can't be told apart from the one before this change."
      )

  def reason_label(:condition_not_agreed),
    do: gettext("The page showed a withdrawal, but not in the way agreed for this address.")

  def reason_label(:no_address),
    do: gettext("The address of this document's page could not be worked out.")

  def reason_label(:address_never_seen),
    do:
      gettext(
        "The page is gone, but Kiln had not last seen this document there, so that proves nothing."
      )

  def reason_label(:gone_once),
    do: gettext("The page is gone. A second look has to confirm it.")

  def reason_label(:older_revision), do: gettext("The page showed an older revision.")
  def reason_label(:not_found), do: gettext("The page is not there.")
  def reason_label(:still_shown), do: gettext("The page still showed the withdrawn document.")

  def reason_label(:shows_withdrawn),
    do: gettext("The page says the document is withdrawn, and it is not.")

  def reason_label(other), do: to_string(other)

  # Not a result, and said so: a verified withdrawal reads "was not there".
  defp address_label(:shown),
    do:
      gettext(
        "About the address, not this result: when it last answered clearly, this document was there."
      )

  defp address_label(:not_shown),
    do:
      gettext(
        "About the address, not this result: when it last answered clearly, this document was not there."
      )

  defp address_label(_unknown), do: nil

  defp took(nil), do: "—"
  defp took(%{from_ms: 0, to_ms: to}), do: gettext("at most %{time}", time: elapsed(to))

  defp took(%{from_ms: from, to_ms: to}),
    do: gettext("between %{from} and %{to}", from: elapsed(from), to: elapsed(to))
end
