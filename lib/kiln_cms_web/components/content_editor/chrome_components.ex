defmodule KilnCMSWeb.ContentEditor.ChromeComponents do
  @moduledoc """
  The content editor's sticky action-bar chrome (Theme A, #1311): state and
  freshness pills, schedule chips, the presence roster, word count and the
  accessibility chip, the autosave indicator and the workflow buttons. Moved
  verbatim from `KilnCMSWeb.ContentEditorLive`; events stay untargeted, so
  they keep landing on the enclosing LiveView.
  """

  use KilnCMSWeb, :html

  import KilnCMSWeb.ContentEditor.Shared, only: [color_for: 1, initials: 1]

  alias KilnCMS.CMS.WorkingCopy

  # Sticky editor action bar (Theme A). Sits just under the console shell header
  # (`sticky top-14`, below the shell's `top-0` z-20 bar) so Save, workflow, and
  # the live save state are always reachable no matter how long the content runs.
  # The `EditorActionBar` hook publishes the bar's stuck bottom edge as a CSS
  # variable so each rich-text block's formatting toolbar (`.rt-block-toolbar`)
  # can stick just beneath it while a long block scrolls past.
  attr :kind, :atom, required: true
  attr :record, :any, required: true
  attr :save_state, :atom, required: true
  attr :tier, :atom, required: true
  attr :editors_can_publish, :boolean, default: false
  attr :conflict, :boolean, required: true
  # The record was trashed or deleted while open (#2332): no reload helps.
  attr :gone, :boolean, default: false
  # A gone record came back from the trash (#2529): still in conflict, and
  # Save stays off until "Reload latest".
  attr :restored, :boolean, default: false
  attr :editors, :list, required: true
  attr :actor, :any, required: true
  attr :word_count, :integer, required: true
  attr :a11y_report, :map, required: true
  # A live document's settings edited but not yet saved (docs/working-copy.md):
  # its text autosaves into the working copy, its settings wait for Save.
  attr :settings_dirty?, :boolean, default: false
  # When the record was last written by anyone: the stamp the save line shows
  # between saves. `nil` only for a record whose `updated_at` is unknown.
  attr :saved_at, :any, default: nil
  # How many records link here (#1594): an unpublish asks first when any do.
  attr :backlink_count, :integer, default: 0

  def editor_action_bar(assigns) do
    # Resolved once per render rather than per interpolation: `words_per_minute/0`
    # WARNS on a misconfigured value, so reading it three times turned one bad
    # config line into three log lines per keystroke.
    wpm = KilnCMS.CMS.Calculations.ReadingTime.words_per_minute()

    assigns =
      assigns
      |> assign(:wpm, wpm)
      |> assign(:reading_minutes, reading_minutes(assigns.word_count, wpm))
      |> assign(:pending?, WorkingCopy.pending?(assigns.record))

    ~H"""
    <div
      id="editor-action-bar"
      phx-hook="EditorActionBar"
      class="sticky top-14 z-10 rounded-lg border border-base-content/10 bg-base-100/90 px-3 py-2.5 shadow-sm backdrop-blur"
    >
      <div class="flex flex-wrap items-center gap-x-4 gap-y-2">
        <div class="flex flex-wrap items-center gap-2">
          <span class={[
            "inline-flex items-center gap-1.5 rounded-full px-2.5 py-1 text-xs font-medium",
            state_badge_class(@record.state)
          ]}>
            <span class="size-1.5 rounded-full bg-current opacity-70"></span>
            {pill_label(@record.state, @pending?)}
          </span>
          <%!-- The freshness axis, next to the workflow one because they are
                orthogonal and an editor needs both at a glance: this document
                is Published *and* eight months past its review
                (docs/content-lifecycles.md). Renders nothing when fresh, which
                is nearly always. --%>
          <.health_badge health={@record.health} due_at={@record.due_at} />
          <%!-- Only when the health is actually asking. The attestation is a
                deliberate act, so it gets a button of its own rather than
                riding on Save — an editor who saves a typo fix has not
                re-read the piece. --%>
          <.button
            :if={@record.health in [:due, :overdue, :expired]}
            type="button"
            phx-click="mark_reviewed"
            size="sm"
          >
            {gettext("Mark reviewed")}
          </.button>
          <%!-- After saving a schedule, nothing else says it exists (U-M4). --%>
          <span
            :if={@record.scheduled_at && @record.state in [:draft, :in_review]}
            class="inline-flex items-center gap-1 text-xs text-base-content/70"
          >
            <.icon name="hero-clock" class="size-3.5" />
            {gettext("Publishes")}
            <time
              id="scheduled-publish-badge"
              phx-hook="LocalTime"
              datetime={DateTime.to_iso8601(@record.scheduled_at)}
            >{Calendar.strftime(@record.scheduled_at, "%b %-d, %H:%M")} UTC</time>
          </span>
          <span
            :if={@record.unpublish_at && @record.state == :published}
            class="inline-flex items-center gap-1 text-xs text-base-content/70"
          >
            <.icon name="hero-clock" class="size-3.5" />
            {expiry_verb(@record.expiry_action)}
            <time
              id="scheduled-unpublish-badge"
              phx-hook="LocalTime"
              datetime={DateTime.to_iso8601(@record.unpublish_at)}
            >{Calendar.strftime(@record.unpublish_at, "%b %-d, %H:%M")} UTC</time>
          </span>
          <.presence_roster editors={@editors} current_id={@actor.id} />

          <%!-- Word count and reading time (#492). Free to render: the count
                comes from `@seo_body_stats`, which the advisory panel already
                folds from the block tree and memoizes on a `phash2` digest, so
                this adds no per-keystroke walk of its own. --%>
          <span
            :if={@word_count > 0}
            class="inline-flex items-center gap-1 text-xs text-base-content/70"
            title={gettext("Reading time is an estimate at %{wpm} words per minute.", wpm: @wpm)}
          >
            <.icon name="hero-book-open" class="size-3.5" />
            {ngettext("%{count} word", "%{count} words", @word_count, count: @word_count)} &middot; {ngettext(
              "%{count} min read",
              "%{count} min read",
              @reading_minutes,
              count: @reading_minutes
            )}
          </span>

          <%!-- Accessibility summary (#495). Up here rather than only in the
                inspector rail because a panel three sections down is one an
                author has to already care about to find — and the people this
                helps are the ones who don't yet know there's a problem.
                Free to render: the report is computed for the panel anyway.

                A button, not a badge: it opens the Settings tab, where the
                Accessibility section lives — the "expandable to the panel"
                half of the ask. It reuses the tab strip's own event, so there
                is one code path that changes which panel is showing.

                Switching the tab alone was not enough: Accessibility is six
                sections down the Settings panel, so the click appeared to do
                nothing. `data-kiln-reveal` names the section; the client
                (assets/js/reveal_section.js) waits for the patch that renders
                it, then scrolls to it and moves focus there.

                Hidden on a brand-new page: greeting an author with a verdict
                on an empty draft is noise. NOT gated on `total`, which is a
                trap — a check that passes counts as *applicable*, so an empty
                document reports one passing check and the chip would render
                "Accessible" on a page with nothing in it. Content, or a
                finding to show, is the honest signal. --%>
          <button
            :if={@a11y_report.findings != [] or @word_count > 0}
            id="a11y-chip"
            type="button"
            phx-click="switch_inspector_tab"
            phx-value-tab="settings"
            data-kiln-reveal="inspector-accessibility"
            aria-controls="inspector-accessibility"
            class={[
              "inline-flex items-center gap-1.5 rounded-full px-2 py-1 text-xs font-medium",
              a11y_chip_class(@a11y_report.grade)
            ]}
            title={a11y_chip_title(@a11y_report)}
          >
            <.icon name={a11y_chip_icon(@a11y_report.grade)} class="size-3.5" />
            {a11y_chip_label(@a11y_report)}
          </button>
        </div>

        <div class="ml-auto flex flex-wrap items-center gap-2">
          <%!-- On a live document the line speaks for two things at once: the
                text, which autosaves into the working copy, and the settings,
                which wait for Save. An unsaved setting wins — Save covers both
                — and a saved working copy says where the words went. --%>
          <.autosave_status
            :if={@record.state == :draft or @save_state != :saved or @settings_dirty? or @pending?}
            state={if @settings_dirty?, do: :unsaved, else: @save_state}
            pending?={@pending?}
            saved_at={@saved_at}
          />
          <.workflow_buttons
            state={@record.state}
            tier={@tier}
            pending?={@pending?}
            editors_can_publish={@editors_can_publish}
            backlink_count={@backlink_count}
          />
          <%!-- `data-flush-body`: every rich-text block settles its debounced
                body push on this button's mousedown, before the click's
                round trip, so a Save can never miss the last keystrokes
                (see the flush guard in rich_text.js). --%>
          <.button
            type="submit"
            variant="primary"
            disabled={@conflict}
            data-flush-body
            phx-disable-with={gettext("Saving…")}
            title={
              cond do
                @gone ->
                  gettext("This content was moved to the trash or deleted, so it can't be saved.")

                @restored ->
                  gettext("Reload to keep editing; saving is paused after a restore.")

                @conflict ->
                  gettext("Reload to resolve the edit conflict before saving.")

                true ->
                  nil
              end
            }
          >
            {gettext("Save draft")}
          </.button>
        </div>
      </div>
    </div>
    """
  end

  # Same arithmetic as `KilnCMS.CMS.Calculations.ReadingTime`, applied to the
  # in-progress draft rather than the saved record — so the editor's number and
  # the one consumers read off the API agree once the draft is saved.
  # Traffic-light vocabulary, shared with the grade pill in the panel
  # (`KilnCMSWeb.AdvisoryComponents`) so the chip and the section it scrolls to
  # can never disagree about what colour this document is.
  defp a11y_chip_class(:good), do: "bg-success/15 text-success-ink hover:bg-success/25"
  defp a11y_chip_class(:ok), do: "bg-warning/20 text-warning-ink hover:bg-warning/30"
  defp a11y_chip_class(:poor), do: "bg-error/12 text-error-ink hover:bg-error/20"

  defp a11y_chip_icon(:good), do: "hero-check-circle"
  defp a11y_chip_icon(_grade), do: "hero-exclamation-circle"

  # The count, not the grade word: "2 issues" is the actionable number, and
  # the colour already carries the severity.
  defp a11y_chip_label(%{findings: []}), do: gettext("Accessible")

  defp a11y_chip_label(%{findings: findings}) do
    ngettext("%{count} a11y issue", "%{count} a11y issues", length(findings),
      count: length(findings)
    )
  end

  defp a11y_chip_title(%{findings: []}),
    do: gettext("No accessibility issues found. Opens the Accessibility panel.")

  defp a11y_chip_title(_report),
    do: gettext("Opens the Accessibility panel.")

  defp reading_minutes(0, _wpm), do: 0
  defp reading_minutes(words, wpm), do: ceil(words / wpm)

  # The state word. A live document whose working copy has run ahead reads
  # "Live · draft" (docs/working-copy.md): still live to readers, a draft to
  # the editor, and the button beside it turns into "Publish changes".
  defp pill_label(:published, true), do: gettext("Live · draft")
  defp pill_label(state, _pending?), do: state_label(state)

  # Pill color for a content state in the action bar. Uses the `*-ink` tokens
  # for the same reason CoreComponents.badge/1 does: the bare accent on its own
  # pale tint only reaches ~2-4:1 in light mode.
  defp state_badge_class(:published), do: "bg-success/15 text-success-ink"
  defp state_badge_class(:in_review), do: "bg-warning/15 text-warning-ink"
  # /70 rather than /60 to match badge/1's neutral tone — /60 lands at 3.8:1.
  defp state_badge_class(:archived), do: "bg-base-content/10 text-base-content/70"
  defp state_badge_class(_), do: "bg-info/15 text-info-ink"

  attr :editors, :list, required: true
  attr :current_id, :string, required: true

  # Live "who's editing" roster — overlapping colored avatar chips (one per
  # collaborator, in the same color as their cursor/lock badges) plus a count.
  # Hidden when you're the only one here. Self is sorted first and tagged
  # "(you)".
  def presence_roster(assigns) do
    others = Enum.reject(assigns.editors, &(&1.id == assigns.current_id))
    roster = Enum.sort_by(assigns.editors, &{&1.id != assigns.current_id, &1.name})

    assigns =
      assign(assigns, others: others, roster: roster, count: length(assigns.editors))

    ~H"""
    <div :if={@others != []} class="flex items-center gap-2">
      <div class="flex">
        <span
          :for={e <- @roster}
          title={e.name <> if(e.id == @current_id, do: gettext(" (you)"), else: "")}
          class={[
            "-ml-1.5 flex size-6 items-center justify-center rounded-full text-[10px] font-semibold text-white ring-2 ring-base-100 first:ml-0",
            color_for(e.id)
          ]}
        >
          {initials(e.name)}
        </span>
      </div>
      <span class="text-xs text-base-content/70">{gettext("%{count} editing", count: @count)}</span>
    </div>
    """
  end

  attr :state, :atom, required: true
  attr :pending?, :boolean, default: false
  attr :saved_at, :any, default: nil

  # The save line next to the workflow/Save buttons. It says only what it
  # knows: a save that landed ("Saved", loud for a moment, then the clock
  # stamp of that save), an autosave that failed validation (`:error`, #136),
  # or edits a non-draft is holding for the Save button (`:unsaved`). A draft
  # with a change queued behind the debounce (`:pending`) keeps the stamp —
  # the old "Saving…" there described a request that did not exist yet, and
  # could not tell a slow server from a dead line.
  #
  # The `SavedTicker` hook owns the words for the `:saved`/`:pending` states:
  # it flashes "Saved" whenever `data-at` moves, fades to "Last saved 14:32",
  # and turns to "Offline — not saving" while the socket is down or has gone
  # quiet (see liveness.js). The server-rendered text is the no-JS fallback
  # and the first paint. The wording travels as data attributes so the hook
  # speaks the page's locale — with `%{time}` bound to itself, because the
  # hook fills the clock in and Gettext would otherwise log a missing binding.
  def autosave_status(assigns) do
    assigns = assign(assigns, :at_ms, saved_at_ms(assigns.saved_at))

    ~H"""
    <span
      id="save-status"
      phx-hook="SavedTicker"
      data-state={@state}
      data-at={@at_ms}
      data-word-saved={gettext("Saved")}
      data-word-just-now={gettext("Last saved · just now")}
      data-word-stamp={gettext("Last saved %{time}", time: "%{time}")}
      data-word-narrow={gettext("saved %{time}", time: "%{time}")}
      data-word-tooltip={gettext("The last save was at %{time}.", time: "%{time}")}
      data-word-offline={gettext("Offline — not saving")}
      class={["save-status text-xs", status_class(@state)]}
      aria-live="polite"
    >
      <span data-words>
        <%= case @state do %>
          <% :saved when @pending? -> %>
            <%!-- Live · draft: the words are safe, and not yet what readers get. --%>
            {gettext("Saved to the working copy")}
          <% state when state in [:saved, :pending] -> %>
            {gettext("Saved")}
          <% :synced -> %>
            <%!-- Collab: a co-editor persists; text edits are already in the
                  shared doc. Fields outside the text still need Save. --%>
            {gettext("Synced live — co-editor saves")}
          <% :error -> %>
            {gettext("Couldn't autosave — check for errors")}
          <% _ -> %>
            {gettext("Unsaved changes")}
        <% end %>
      </span>
    </span>
    """
  end

  defp status_class(:error), do: "text-error"
  defp status_class(_state), do: "text-base-content/70"

  defp saved_at_ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)
  defp saved_at_ms(_other), do: nil

  attr :state, :atom, required: true
  attr :tier, :atom, required: true
  attr :pending?, :boolean, default: false

  attr :editors_can_publish, :boolean,
    default: false,
    doc:
      "the site lets editors publish (`KilnCMS.CMS.EditorialSettings`) — the policy decides; this only offers the button"

  attr :backlink_count, :integer,
    default: 0,
    doc: "records whose links point here (#1594); unpublishing asks first when any do"

  def workflow_buttons(assigns) do
    assigns =
      assign(
        assigns,
        :may_publish?,
        assigns.tier == :admin or (assigns.tier == :editor and assigns.editors_can_publish)
      )

    ~H"""
    <%!-- Offered to an editor even where they may publish: review stays
          available to anyone who wants a second pair of eyes. --%>
    <button
      :if={@state == :draft and @tier == :editor}
      type="button"
      phx-click="workflow"
      data-flush-body
      phx-value-action="submit"
      phx-disable-with={gettext("Submitting…")}
      class="btn btn-sm btn-default"
    >
      {gettext("Submit for review")}
    </button>
    <button
      :if={@state in [:draft, :in_review] and @may_publish?}
      type="button"
      phx-click="workflow"
      data-flush-body
      phx-value-action="publish"
      phx-disable-with={gettext("Publishing…")}
      class="btn btn-sm btn-default"
    >
      {if @state == :in_review and @tier == :admin,
        do: gettext("Approve & publish"),
        else: gettext("Publish now")}
    </button>
    <button
      :if={@state == :in_review and @tier == :admin}
      type="button"
      phx-click="workflow"
      data-flush-body
      phx-value-action="return"
      phx-disable-with={gettext("Working…")}
      class="btn btn-sm btn-default"
    >
      {gettext("Request changes")}
    </button>
    <span
      :if={@state == :in_review and @tier == :editor and not @may_publish?}
      class="text-xs text-base-content/70"
    >
      {gettext("Awaiting admin approval")}
    </span>
    <%!-- Taking content down is the same approval step as putting it up
          (#2134): Unpublish is offered to whoever the Publish button is. --%>
    <button
      :if={@state == :published and not @pending? and @may_publish?}
      type="button"
      phx-click="workflow"
      data-flush-body
      phx-value-action="unpublish"
      phx-disable-with={gettext("Working…")}
      data-confirm={unpublish_confirm(@backlink_count)}
      data-confirm-action={gettext("Unpublish")}
      data-confirm-danger
      class="btn btn-sm btn-default"
    >
      {gettext("Unpublish")}
    </button>
    <%!-- Live · draft (docs/working-copy.md): the primary verb is now handing
          the working copy over, and the rest — discarding it, unpublishing —
          moves into a menu so the bar does not grow a fourth button. A
          `<details>` menu, not a JS dropdown: it needs no hook, and the buttons
          inside it are ordinary `phx-click`s. Not gated on tier: editing a live
          document's text is already an editor's to do through Save, and this
          publishes nothing an editor could not already ship that way. --%>
    <button
      :if={@state == :published and @pending?}
      id="publish-changes"
      type="button"
      phx-click="workflow"
      phx-value-action="publish_changes"
      phx-disable-with={gettext("Publishing…")}
      class="btn btn-sm btn-default"
    >
      {gettext("Publish changes")}
    </button>
    <details :if={@state == :published and @pending?} id="live-draft-menu" class="relative">
      <summary
        class="btn btn-sm btn-default cursor-pointer list-none"
        aria-label={gettext("More actions")}
        title={gettext("More actions")}
      >
        <.icon name="hero-ellipsis-horizontal" class="size-4" />
      </summary>
      <ul class="absolute right-0 z-20 mt-1 w-56 rounded-lg border border-base-content/10 bg-base-100 p-1 shadow-lg">
        <li>
          <button
            type="button"
            phx-click="workflow"
            phx-value-action="discard_changes"
            data-confirm={
              gettext(
                "Discard the changes? The published text comes back in the editor; what you wrote is kept as a version."
              )
            }
            data-confirm-action={gettext("Discard changes")}
            data-confirm-danger
            class="w-full rounded px-3 py-1.5 text-left text-sm hover:bg-base-200"
          >
            {gettext("Discard the changes")}
          </button>
        </li>
        <li :if={@may_publish?}>
          <button
            type="button"
            phx-click="workflow"
            phx-value-action="unpublish"
            data-confirm={unpublish_confirm(@backlink_count)}
            data-confirm-action={gettext("Unpublish")}
            data-confirm-danger
            class="w-full rounded px-3 py-1.5 text-left text-sm hover:bg-base-200"
          >
            {gettext("Unpublish")}
          </button>
        </li>
      </ul>
    </details>
    <button
      :if={@state == :archived}
      type="button"
      phx-click="workflow"
      data-flush-body
      phx-value-action="unarchive"
      phx-disable-with={gettext("Working…")}
      class="btn btn-sm btn-default"
    >
      {gettext("Unarchive")}
    </button>
    """
  end

  # Unpublishing a record other records link to breaks those links for
  # readers (#1594) — their edges stop being readable, and a front end that
  # follows a reference gets a 404. Say so before it happens; no prompt when
  # nothing links here.
  defp unpublish_confirm(0), do: nil

  defp unpublish_confirm(count) do
    ngettext(
      "%{count} other record links here. Readers will no longer be able to follow that link. Unpublish?",
      "%{count} other records link here. Readers will no longer be able to follow those links. Unpublish?",
      count,
      count: count
    )
  end
end
