defmodule KilnCMSWeb.CoreComponents do
  @moduledoc """
  Provides core UI components.

  At first glance, this module may seem daunting, but its goal is to provide
  core building blocks for your application, such as tables, forms, and
  inputs. The components consist mostly of markup and are well-documented
  with doc strings and declarative assigns. You may customize and style
  them in any way you want, based on your application growth and needs.

  The foundation for styling is Tailwind CSS, a utility-first CSS framework,
  on top of KilnCMS's own semantic design tokens (defined in `assets/css/app.css`
  via `@theme`): `base-100`/`base-200`/`base-300`/`base-content` for surfaces and
  text, `primary`/`secondary`/`accent`/`neutral` for brand, and
  `info`/`success`/`warning`/`error` for status — used as ordinary Tailwind color
  utilities (`bg-base-100`, `text-error`, …). Here are useful references:

    * [Tailwind CSS](https://tailwindcss.com) - the foundational framework
      we build on. You will use it for layout, sizing, flexbox, grid, and
      spacing.

    * [Heroicons](https://heroicons.com) - see `icon/1` for usage.

    * [Phoenix.Component](https://phoenix-live-view.hexdocs.pm/Phoenix.Component.html) -
      the component system used by Phoenix. Some components, such as `<.link>`
      and `<.form>`, are defined there.

  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Phoenix.LiveView.JS

  # Shared field styling (token-based; no DaisyUI). Used by input/select/textarea.
  defp input_base do
    "w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2 text-sm " <>
      "text-base-content transition placeholder:text-base-content/70 focus:border-primary/50 " <>
      "focus:outline-none focus:ring-2 focus:ring-primary/20 disabled:cursor-not-allowed disabled:opacity-60"
  end

  defp input_error_class, do: "border-error/60 focus:border-error/60 focus:ring-error/20"
  defp field_label_class, do: "mb-1 block text-sm font-medium text-base-content"

  @doc """
  Renders flash notices.

  ## Examples

      <.flash kind={:info} flash={@flash} />
      <.flash
        id="welcome-back"
        kind={:info}
        phx-mounted={show("#welcome-back") |> JS.remove_attribute("hidden")}
        hidden
      >
        Welcome Back!
      </.flash>
  """
  attr :id, :string, doc: "the optional id of flash container"
  attr :flash, :map, default: %{}, doc: "the map of flash messages to display"
  attr :title, :string, default: nil
  attr :kind, :atom, values: [:info, :error], doc: "used for styling and flash lookup"
  attr :rest, :global, doc: "the arbitrary HTML attributes to add to the flash container"

  slot :inner_block, doc: "the optional inner block that renders the flash message"

  def flash(assigns) do
    assigns = assign_new(assigns, :id, fn -> "flash-#{assigns.kind}" end)

    ~H"""
    <div
      :if={msg = render_slot(@inner_block) || Phoenix.Flash.get(@flash, @kind)}
      id={@id}
      phx-click={JS.push("lv:clear-flash", value: %{key: @kind}) |> hide("##{@id}")}
      phx-hook={@kind == :info && "FlashAutoDismiss"}
      role="alert"
      class="fixed top-3 right-3 z-50"
      {@rest}
    >
      <div class={[
        "flex items-start gap-3 rounded-lg border bg-base-100 px-4 py-3 text-base-content shadow-lg w-80 sm:w-96 max-w-80 sm:max-w-96 text-wrap",
        @kind == :info && "border-info/30",
        @kind == :error && "border-error/30"
      ]}>
        <.icon :if={@kind == :info} name="hero-information-circle" class="size-5 shrink-0 text-info" />
        <.icon
          :if={@kind == :error}
          name="hero-exclamation-circle"
          class="size-5 shrink-0 text-error"
        />
        <div>
          <p :if={@title} class="font-semibold">{@title}</p>
          <p>{msg}</p>
        </div>
        <div class="flex-1" />
        <button type="button" class="group self-start cursor-pointer" aria-label={gettext("close")}>
          <.icon name="hero-x-mark" class="size-5 opacity-70 group-hover:opacity-100" />
        </button>
      </div>
    </div>
    """
  end

  @doc """
  Renders a button with navigation support.

  ## Examples

      <.button>Send!</.button>
      <.button phx-click="go" variant="primary">Send!</.button>
      <.button navigate={~p"/"}>Home</.button>
  """
  attr :rest, :global, include: ~w(href navigate patch method download name value disabled type)
  attr :class, :any, default: nil, doc: "extra classes, added after the `.btn` ones"
  attr :variant, :string, values: ~w(primary danger ghost)
  attr :size, :string, default: nil, values: [nil, "sm"]
  slot :inner_block, required: true

  def button(%{rest: rest} = assigns) do
    # The `.btn` family lives in the Kiln component kit (assets/css/app.css) so
    # buttons stay identical whether written as `<.button>` or a raw `class="btn
    # …"` in a template. See docs/design-language.md.
    variant =
      case assigns[:variant] do
        "primary" -> "btn-primary"
        "danger" -> "btn-danger"
        "ghost" -> "btn-ghost"
        nil -> "btn-default"
      end

    # A caller's `class` (spacing, alignment) adds to the button classes rather
    # than replacing them — replacing left a bare, unstyled <button>.
    assigns =
      assign(assigns, :class, ["btn", variant, assigns[:size] == "sm" && "btn-sm", assigns.class])

    if rest[:href] || rest[:navigate] || rest[:patch] do
      ~H"""
      <.link class={@class} {@rest}>
        {render_slot(@inner_block)}
      </.link>
      """
    else
      ~H"""
      <button class={@class} {@rest}>
        {render_slot(@inner_block)}
      </button>
      """
    end
  end

  @doc """
  Renders a small status pill.

  ## Examples

      <.badge>draft</.badge>
      <.badge variant="success">published</.badge>

  `outline` is the quieter tone: use it for a badge that qualifies another
  badge next to it, so the pair reads as primary-then-refinement.
  """
  attr :variant, :string,
    default: "neutral",
    values: ~w(neutral outline primary success warning error info)

  attr :class, :any, default: nil
  slot :inner_block, required: true

  def badge(assigns) do
    # Pale accent tint + the matching `*-ink` token, which is the accent
    # darkened for light surfaces and the raw accent in dark (see app.css).
    # The bare accents only reach ~2.1-4.2:1 as text on their own tint in
    # light mode, and `text-warning-content` — ink meant for a SOLID fill —
    # inverts to 1.4:1 on the tint in dark.
    tones = %{
      "neutral" => "bg-base-200 text-base-content/70",
      "outline" => "border border-base-content/25 text-base-content/70",
      "primary" => "bg-primary/12 text-primary-ink",
      "success" => "bg-success/15 text-success-ink",
      "warning" => "bg-warning/20 text-warning-ink",
      "error" => "bg-error/12 text-error-ink",
      "info" => "bg-info/12 text-info-ink"
    }

    assigns = assign(assigns, :tone, Map.fetch!(tones, assigns.variant))

    ~H"""
    <span class={[
      "inline-flex items-center rounded-full px-2.5 py-0.5 text-xs font-medium",
      @tone,
      @class
    ]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc """
  What happens to a record at its `unpublish_at`, as the short verb a list
  row or confirm puts before the date: its `expiry_action` decides it.

  ## Examples

      expiry_verb(:unpublish) #=> "Unpublishes"
      expiry_verb(:archive)   #=> "Archives"
  """
  def expiry_verb(:archive), do: gettext("Archives")
  def expiry_verb(:flag), do: gettext("Flagged expired")
  # One a newer release wrote (#3508): its stored name, never a promise that
  # this release will unpublish the record.
  def expiry_verb(%KilnCMS.Types.UnknownAtom{value: value}), do: value
  def expiry_verb(_unpublish), do: gettext("Unpublishes")

  @doc """
  Renders a small status pill for content workflow states (draft / in_review /
  published / archived). The label is translated via Gettext.

  ## Examples

      <.state_badge state={:draft} />
      <.state_badge state={:published} />
  """
  attr :state, :atom, required: true
  attr :class, :any, default: nil

  def state_badge(assigns) do
    variant =
      case assigns.state do
        :published -> "success"
        :in_review -> "warning"
        :archived -> "neutral"
        _ -> "info"
      end

    assigns =
      assigns
      |> assign(:variant, variant)
      |> assign(:label, state_label(assigns.state))

    ~H"""
    <.badge variant={@variant} class={@class}>{@label}</.badge>
    """
  end

  @doc """
  Renders a status pill for a content record's lifecycle `health`
  (`docs/content-lifecycles.md`).

  Renders nothing at all for `:fresh`, and that is the design: healthy is the
  overwhelming majority of every list, and a grey "Fresh" pill on four hundred
  rows is noise that trains an editor to stop reading the column the one time
  it says something. Absence means fine; a pill means act.

  ## Examples

      <.health_badge health={:overdue} />
      <.health_badge health={record.health} due_at={record.due_at} />
  """
  attr :health, :atom, required: true
  attr :due_at, :any, default: nil
  attr :class, :any, default: nil

  def health_badge(assigns) do
    variant =
      case assigns.health do
        # Expiry is the loudest: the document is live past the date someone
        # said it should stop being live.
        :expired -> "error"
        :overdue -> "error"
        :due -> "warning"
        :due_soon -> "info"
        _ -> "neutral"
      end

    assigns =
      assigns
      |> assign(:variant, variant)
      |> assign(:label, health_label(assigns.health))

    ~H"""
    <span
      :if={@health not in [:fresh, nil]}
      title={health_title(@health, @due_at)}
    >
      <.badge variant={@variant} class={@class}>{@label}</.badge>
      <%!-- A `title` reaches a mouse, not a screen reader or a keyboard
            (#1839): the same sentence, spoken after the label. --%>
      <span class="sr-only">{health_title(@health, @due_at)}</span>
    </span>
    """
  end

  @doc "Returns a translated human label for a lifecycle health atom."
  def health_label(health) do
    case health do
      :fresh -> gettext("Fresh")
      :due_soon -> gettext("Due soon")
      :due -> gettext("Review due")
      :overdue -> gettext("Overdue")
      :expired -> gettext("Expired")
      _ -> to_string(health)
    end
  end

  # The badge says what; the tooltip says what it means and when, because
  # "Overdue" without a date leaves the editor to open the record to find out
  # how overdue — and a bare "Due soon" never said what was due (#1839).
  defp health_title(:expired, _due_at), do: gettext("Past its unpublish date and still published")

  defp health_title(health, %DateTime{} = due_at),
    do:
      gettext("%{meaning} Review date: %{date}.",
        meaning: health_meaning(health),
        date: Calendar.strftime(due_at, "%Y-%m-%d")
      )

  defp health_title(health, _due_at), do: health_meaning(health)

  @doc """
  One plain sentence on what a lifecycle `health` asks of the editor — the
  badge's tooltip and screen-reader text, and the calendar's health key.
  """
  def health_meaning(:due_soon), do: gettext("Its review date is coming up.")

  def health_meaning(:due),
    do: gettext("Its review date has arrived: check it is still accurate.")

  def health_meaning(:overdue),
    do: gettext("Its review date passed over a week ago: check it now.")

  def health_meaning(:expired), do: gettext("Past its unpublish date and still published")
  def health_meaning(_health), do: nil

  @doc "Returns a translated human label for a content workflow state atom."
  def state_label(state) do
    case state do
      :draft -> gettext("Draft")
      :in_review -> gettext("In review")
      :published -> gettext("Published")
      :archived -> gettext("Archived")
      _ -> to_string(state)
    end
  end

  @doc """
  The content list's per-row status mark, in words — the default (#1323).

  Says the one thing the rest of the row does not: that the item's slug group
  is still missing a variant in some configured locale. The workflow state is
  the `<.state_badge>`, and a pending publish or unpublish is its own dated
  line, so the only bit of `content_trigram/1` left to spell out is this one.
  Renders nothing for a fully translated item (and on a single-locale site,
  where every item is), so the mark is read rather than scanned past.

  The opt-in alternative is `content_trigram/1`; which one a user sees is
  `status_marks/1` of their account.

  ## Examples

      <.content_status_marks translated={false} />
  """
  attr :translated, :boolean, required: true

  def content_status_marks(assigns) do
    ~H"""
    <span
      :if={!@translated}
      data-status-mark="untranslated"
      class="inline-flex items-center gap-1 text-xs text-base-content/70"
    >
      <.icon name="hero-language" class="size-3.5 shrink-0" />
      {gettext("Missing translations")}
    </span>
    """
  end

  @doc """
  Which status marks a user has chosen for the content list (`User.status_marks`):
  `:trigrams` only when they opted in. Anything else — no user, a struct from
  before the column, a field policy's `%Ash.ForbiddenField{}` — gets `:words`.
  """
  def status_marks(%{status_marks: :trigrams}), do: :trigrams
  def status_marks(_user), do: :words

  @doc """
  Renders a bagua trigram: three stacked lines, each solid (yang) or broken
  (yin), given bottom line first. Used for the opt-in per-item status glyph
  derived from workflow bits (see `content_trigram/1`).

  ## Examples

      <.trigram lines={[false, true, true]} label="xun · wind" />
  """
  attr :lines, :list, required: true, doc: "three booleans, bottom line first; true = solid"
  attr :label, :string, required: true, doc: "accessible name, also the hover tooltip"
  attr :class, :any, default: nil

  def trigram(assigns) do
    ~H"""
    <svg
      viewBox="0 0 20 13"
      class={["inline-block h-3 w-5 shrink-0", @class]}
      role="img"
      aria-label={@label}
    >
      <title>{@label}</title>
      <%= for {solid?, row} <- Enum.with_index(Enum.reverse(@lines)) do %>
        <rect :if={solid?} x="0" y={row * 5} width="20" height="3" rx="1" fill="currentColor" />
        <rect :if={!solid?} x="0" y={row * 5} width="8.5" height="3" rx="1" fill="currentColor" />
        <rect :if={!solid?} x="11.5" y={row * 5} width="8.5" height="3" rx="1" fill="currentColor" />
      <% end %>
    </svg>
    """
  end

  @doc """
  The composite content-status trigram: three workflow bits rendered as one of
  the eight trigrams — published (bottom line), a variant in every configured
  locale (middle), a pending scheduled transition (top); solid = yes. The
  `<.state_badge>` next to it spells the workflow state out; this is the
  at-a-glance composite, named in the tooltip.

  Opt-in (`User.status_marks == :trigrams`, #1323): a glyph from the I-Ching is
  a theme for people who already read it, so the default content list uses
  `content_status_marks/1` instead. The accessible label still spells all three
  bits out after the trigram's name.

  ## Examples

      <.content_trigram published={true} translated={false} scheduled={true} />
  """
  attr :published, :boolean, required: true
  attr :translated, :boolean, required: true
  attr :scheduled, :boolean, required: true
  attr :class, :any, default: nil

  def content_trigram(assigns) do
    lines = [assigns.published, assigns.translated, assigns.scheduled]

    label =
      Enum.join(
        [
          trigram_name(lines),
          if(assigns.published, do: gettext("published"), else: gettext("not published")),
          if(assigns.translated, do: gettext("translated"), else: gettext("translation gaps")),
          if(assigns.scheduled, do: gettext("scheduled"), else: gettext("no schedule"))
        ],
        " · "
      )

    assigns = assign(assigns, lines: lines, label: label)

    ~H"""
    <.trigram lines={@lines} label={@label} class={@class} />
    """
  end

  # The pinyin name and image of the trigram whose lines (bottom first) are
  # the given booleans — the tooltip vocabulary for `content_trigram/1`.
  defp trigram_name([true, true, true]), do: "qian · heaven"
  defp trigram_name([true, true, false]), do: "dui · lake"
  defp trigram_name([true, false, true]), do: "li · fire"
  defp trigram_name([true, false, false]), do: "zhen · thunder"
  defp trigram_name([false, true, true]), do: "xun · wind"
  defp trigram_name([false, true, false]), do: "kan · water"
  defp trigram_name([false, false, true]), do: "gen · mountain"
  defp trigram_name([false, false, false]), do: "kun · earth"

  @doc """
  A modal dialog or side drawer — scrim, focus trap, Escape, close button (#693).

  Five hand-rolled shells used to carry these seven invariants each — scrim,
  `phx-hook="FocusTrap"`, `role="dialog"`, `aria-modal`, `aria-labelledby`,
  `tabindex="-1"`, Escape — and they had already drifted apart on `z-50` vs
  `z-40`, `bg-black/20` vs `bg-black/40`, and five different close-event names.
  Drift in a decorative class is cosmetic; drift in `aria-labelledby` is a
  dialog a screen reader cannot announce, and nothing renders differently when
  that happens.

  ## Escape is scoped to the dialog, not the window

  Every one of those shells bound `phx-window-keydown`. Two of them could be open
  at once — the image picker over the compare modal — and then one Escape press
  dispatched *both* close events while two focus traps fought over focus.

  Here it is `data-close-event`, handled by the `FocusTrap` hook. That indirection
  is not a preference: LiveView's key binding reads the attribute off the **exact**
  event target and does not walk ancestors, so a `phx-keydown` on the panel never
  fires — this hook has just moved focus to a button inside it. A plain listener
  in the hook gets the bubbled event from whatever descendant holds focus, and
  since the dialogs are DOM siblings exactly one of them sees any given press:
  the one the person is actually in. Nesting is well-defined rather than
  accidental.

  Focus does leave the panel by routes nobody controls — Safari does not focus a
  `<button>` on click, a patch can remove the focused node, browser chrome hands
  focus back to `<body>` — and Escape used to go quiet until it came back. Since
  #1046 the hook also listens on `document` and acts only when focus is inside
  **no** panel, so scoping costs nothing: the dialog you are in still wins, and
  a press from nowhere closes the innermost one.

  ## Variants

    * `:dialog` — centred, the shape a comparison or a confirmation wants.
    * `:drawer` — full-height on the right, the shape a picker wants; it dims the
      page it is beside rather than covering it, so the scrim is lighter.
    * `:compact` — a small centred dialog sized to its content, for a short
      choice (the calendar's "new on this day" type picker).

  The scrim, the trap and the ARIA wiring are not overridable, because those are
  the reason this exists. Neither is the panel's own layout: an earlier `class`
  attribute *replaced* those classes rather than adding to them, so a caller
  reaching for "just a different max-width" would have silently lost
  `flex flex-col`, `bg-base-100` and the drawer's positioning and got an
  unpositioned transparent panel. No caller wanted it; a variant is the honest
  way to add a new shape.

      <.modal id="image-picker-dialog" on_close="close_picker" variant={:drawer}>
        <:title>{gettext("Choose an image")}</:title>
        …
      </.modal>
  """
  attr :id, :string, required: true, doc: "id of the dialog panel; `-title` labels it"
  attr :on_close, :string, required: true, doc: "event pushed by Escape, the scrim and the ✕"
  attr :variant, :atom, default: :dialog, values: [:dialog, :drawer, :compact]

  attr :wrap_title, :boolean,
    default: false,
    doc:
      "wrap a long title onto further lines instead of cutting it with an ellipsis; " <>
        "for a title whose end is the part that tells it apart (a time, an id)"

  attr :rest, :global

  slot :title, required: true
  slot :subtitle, doc: "rendered under the title, inside the labelled header"
  slot :inner_block, required: true

  def modal(assigns) do
    assigns =
      assigns
      |> assign(:panel_class, panel_class(assigns.variant))
      |> assign(:scrim_class, scrim_class(assigns.variant))

    ~H"""
    <div class="fixed inset-0 z-50">
      <div class={["absolute inset-0", @scrim_class]} phx-click={@on_close} aria-hidden="true"></div>
      <div
        id={@id}
        phx-hook="FocusTrap"
        data-close-event={@on_close}
        role="dialog"
        aria-modal="true"
        aria-labelledby={"#{@id}-title"}
        tabindex="-1"
        class={@panel_class}
        {@rest}
      >
        <div class="flex items-start justify-between gap-4 border-b border-base-content/10 p-4">
          <div class="min-w-0">
            <h2
              id={"#{@id}-title"}
              class={[if(@wrap_title, do: "break-words", else: "truncate"), "text-lg font-medium"]}
            >
              {render_slot(@title)}
            </h2>
            <div :if={@subtitle != []} class="mt-1 text-sm text-base-content/70">
              {render_slot(@subtitle)}
            </div>
          </div>
          <button
            type="button"
            phx-click={@on_close}
            aria-label={gettext("Close")}
            class="shrink-0 rounded p-1 text-base-content/70 hover:bg-base-200 hover:text-base-content"
          >
            <.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>

        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  # A drawer sits BESIDE the page rather than over it, so its scrim only dims —
  # the editor stays readable while you pick from the library next to it.
  defp scrim_class(:drawer), do: "bg-black/20"
  defp scrim_class(_dialog), do: "bg-black/40"

  defp panel_class(:drawer) do
    "drawer-in absolute inset-y-0 right-0 flex w-full max-w-md flex-col " <>
      "border-l border-base-content/10 bg-base-100 shadow-xl"
  end

  defp panel_class(:compact) do
    "absolute inset-x-4 top-24 mx-auto flex max-h-[calc(100%-8rem)] max-w-sm flex-col " <>
      "overflow-hidden rounded-lg border border-base-content/10 bg-base-100 shadow-xl"
  end

  defp panel_class(:dialog) do
    "absolute inset-4 mx-auto flex max-w-4xl flex-col overflow-hidden rounded-lg " <>
      "border border-base-content/10 bg-base-100 shadow-xl"
  end

  @doc """
  Renders a centered empty-state: an icon, a message, optional body and action.

  ## Examples

      <.empty_state icon="hero-photo" title="No media yet">
        Upload an image to get started.
      </.empty_state>
  """
  attr :icon, :string, default: "hero-inbox"
  attr :title, :string, required: true
  attr :class, :any, default: nil

  attr :compact, :boolean,
    default: false,
    doc: "less vertical padding, for an empty list inside a section of a longer page"

  attr :rest, :global, doc: "e.g. an `id` for tests and anchors"
  slot :inner_block
  slot :action

  def empty_state(assigns) do
    ~H"""
    <div
      class={[
        "flex flex-col items-center justify-center gap-3 rounded-xl border border-dashed",
        "border-base-content/15 bg-base-100 px-6 text-center",
        if(@compact, do: "py-8", else: "py-12"),
        @class
      ]}
      {@rest}
    >
      <%!-- contrast-ok: decorative empty-state glyph, no information carried --%>
      <.icon name={@icon} class="size-8 text-base-content/30" />
      <div class="space-y-1">
        <p class="text-sm font-medium text-base-content">{@title}</p>
        <p :if={@inner_block != []} class="mx-auto max-w-sm text-sm text-base-content/70">
          {render_slot(@inner_block)}
        </p>
      </div>
      <div :if={@action != []} class="mt-1">{render_slot(@action)}</div>
    </div>
    """
  end

  @doc """
  A long settings page with an "On this page" table of contents (#1680).

  The contents are plain `#anchor` links to ids already on the page — no JS, so
  they work before the socket connects and survive a reload at the anchor. On a
  wide screen the list sits in a sticky right-hand column; below `lg` it is a
  row of chips above the content. Give each target section `scroll-mt-24` so
  the sticky top bar does not cover its heading after the jump.

  ## Examples

      <.page_with_toc id="settings-toc" items={[{"settings-profile", gettext("Profile")}]}>
        <section id="settings-profile" class="scroll-mt-24">…</section>
      </.page_with_toc>
  """
  attr :id, :string, required: true, doc: "the id of the contents `<nav>`"
  attr :items, :list, required: true, doc: "`{anchor_id, label}` pairs, in page order"
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def page_with_toc(assigns) do
    ~H"""
    <div class={["lg:grid lg:grid-cols-[minmax(0,1fr)_12rem] lg:items-start lg:gap-10", @class]}>
      <nav
        id={@id}
        aria-label={gettext("On this page")}
        class="mb-6 lg:sticky lg:top-24 lg:col-start-2 lg:row-start-1 lg:mb-0"
      >
        <p class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
          {gettext("On this page")}
        </p>
        <ul class="flex flex-wrap gap-1.5 lg:flex-col lg:gap-0.5 lg:border-l lg:border-base-content/10">
          <li :for={{anchor, label} <- @items}>
            <a
              href={"#" <> anchor}
              class={[
                "block rounded-full border border-base-content/15 px-2.5 py-0.5 text-sm text-base-content/70 pointer-coarse:py-2.5",
                "transition-colors hover:bg-base-200 hover:text-base-content",
                "lg:-ml-px lg:rounded-none lg:border-0 lg:border-l-2 lg:border-transparent lg:px-3 lg:py-1",
                "lg:hover:border-base-content/30 lg:hover:bg-transparent"
              ]}
            >
              {label}
            </a>
          </li>
        </ul>
      </nav>
      <div class="min-w-0 lg:col-start-1 lg:row-start-1">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Renders an input with label and error messages.

  A `Phoenix.HTML.FormField` may be passed as argument,
  which is used to retrieve the input name, id, and values.
  Otherwise all attributes may be passed explicitly.

  ## Types

  This function accepts all HTML input types, considering that:

    * You may also set `type="select"` to render a `<select>` tag

    * `type="checkbox"` is used exclusively to render boolean values

    * For live file uploads, see `Phoenix.Component.live_file_input/1`

  See https://developer.mozilla.org/en-US/docs/Web/HTML/Element/input
  for more information. Unsupported types, such as radio, are best
  written directly in your templates.

  ## Examples

  ```heex
  <.input field={@form[:email]} type="email" />
  <.input name="my-input" errors={["oh no!"]} />
  ```

  ## Select type

  When using `type="select"`, you must pass the `options` and optionally
  a `value` to mark which option should be preselected.

  ```heex
  <.input field={@form[:user_type]} type="select" options={["Admin": "admin", "User": "user"]} />
  ```

  For more information on what kind of data can be passed to `options` see
  [`options_for_select`](https://phoenix-html.hexdocs.pm/Phoenix.HTML.Form.html#options_for_select/2).
  """
  attr :id, :any, default: nil
  attr :name, :any
  attr :label, :string, default: nil

  attr :hint, :string,
    default: nil,
    doc: "help text shown under the field, and named in the control's `aria-describedby`"

  attr :required, :boolean, default: false, doc: "marks the label and the input required"
  attr :value, :any

  attr :type, :string,
    default: "text",
    values: ~w(checkbox color date datetime-local email file month number password
               search select tel text textarea time url week hidden)

  attr :field, Phoenix.HTML.FormField,
    doc: "a form field struct retrieved from the form, for example: @form[:email]"

  attr :errors, :list, default: []
  attr :checked, :boolean, doc: "the checked flag for checkbox inputs"
  attr :prompt, :string, default: nil, doc: "the prompt for select inputs"
  attr :options, :list, doc: "the options to pass to Phoenix.HTML.Form.options_for_select/2"
  attr :multiple, :boolean, default: false, doc: "the multiple flag for select inputs"
  attr :class, :any, default: nil, doc: "the input class to use over defaults"
  attr :error_class, :any, default: nil, doc: "the input error class to use over defaults"

  attr :reveal, :boolean,
    default: false,
    doc: "for `type=\"password\"`: adds a show/hide toggle (`password_reveal/1`); needs an id"

  attr :rest, :global,
    include: ~w(accept autocomplete capture cols disabled form list max maxlength min minlength
                multiple pattern placeholder readonly required rows size step)

  def input(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(field: nil, id: assigns.id || field.id)
    |> assign(:errors, Enum.map(errors, &translate_error(&1)))
    |> assign_new(:name, fn -> if assigns.multiple, do: field.name <> "[]", else: field.name end)
    |> assign_new(:value, fn -> field.value end)
    |> input()
  end

  def input(%{type: "hidden"} = assigns) do
    ~H"""
    <input type="hidden" id={@id} name={@name} value={@value} {@rest} />
    """
  end

  def input(%{type: "checkbox"} = assigns) do
    assigns =
      assign_new(assigns, :checked, fn ->
        Phoenix.HTML.Form.normalize_value("checkbox", assigns[:value])
      end)

    ~H"""
    <div class="mb-2">
      <label for={@id}>
        <input
          type="hidden"
          name={@name}
          value="false"
          disabled={@rest[:disabled]}
          form={@rest[:form]}
        />
        <span class="flex items-center gap-2 text-sm text-base-content">
          <input
            type="checkbox"
            id={@id}
            name={@name}
            value="true"
            checked={@checked}
            required={@required}
            aria-invalid={@errors != [] && "true"}
            aria-describedby={described_by(@id, @hint, @rest, @errors)}
            class={@class || "size-4 rounded border border-base-content/30 accent-primary"}
            {Map.delete(@rest, :"aria-describedby")}
          />{@label}
        </span>
      </label>
      <.field_errors id={error_id(@id)} errors={@errors} />
      <.field_hint id={hint_id(@id)} hint={@hint} />
    </div>
    """
  end

  def input(%{type: "select"} = assigns) do
    ~H"""
    <.field_wrapper id={@id} label={@label} required={@required} hint={@hint} errors={@errors}>
      <select
        id={@id}
        name={@name}
        required={@required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={described_by(@id, @hint, @rest, @errors)}
        class={[
          @class || input_base() <> " cursor-pointer",
          @errors != [] && (@error_class || input_error_class())
        ]}
        multiple={@multiple}
        {Map.delete(@rest, :"aria-describedby")}
      >
        <option :if={@prompt} value="">{@prompt}</option>
        {Phoenix.HTML.Form.options_for_select(@options, @value)}
      </select>
    </.field_wrapper>
    """
  end

  def input(%{type: "textarea"} = assigns) do
    ~H"""
    <.field_wrapper id={@id} label={@label} required={@required} hint={@hint} errors={@errors}>
      <textarea
        id={@id}
        name={@name}
        required={@required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={described_by(@id, @hint, @rest, @errors)}
        class={[
          @class || input_base() <> " min-h-24",
          @errors != [] && (@error_class || input_error_class())
        ]}
        {Map.delete(@rest, :"aria-describedby")}
      >{Phoenix.HTML.Form.normalize_value("textarea", @value)}</textarea>
    </.field_wrapper>
    """
  end

  # A password box with a show/hide toggle (#1806). The toggle finds its input
  # by id, so a revealable box without one is a caller bug, not a quiet no-op.
  def input(%{type: "password", reveal: true, id: nil}) do
    raise ArgumentError, "<.input type=\"password\" reveal> needs an id (or a field)"
  end

  def input(%{type: "password", reveal: true} = assigns) do
    ~H"""
    <.field_wrapper id={@id} label={@label} required={@required} hint={@hint} errors={@errors}>
      <div class="relative">
        <input
          type="password"
          name={@name}
          id={@id}
          value={Phoenix.HTML.Form.normalize_value("password", @value)}
          required={@required}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={described_by(@id, @hint, @rest, @errors)}
          class={[
            @class || input_base(),
            "pr-10",
            @errors != [] && (@error_class || input_error_class())
          ]}
          {Map.delete(@rest, :"aria-describedby")}
        />
        <.password_reveal for={@id} />
      </div>
    </.field_wrapper>
    """
  end

  # All other inputs text, datetime-local, url, password, etc. are handled here...
  def input(assigns) do
    ~H"""
    <.field_wrapper id={@id} label={@label} required={@required} hint={@hint} errors={@errors}>
      <input
        type={@type}
        name={@name}
        id={@id}
        value={Phoenix.HTML.Form.normalize_value(@type, @value)}
        required={@required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={described_by(@id, @hint, @rest, @errors)}
        class={[
          @class || input_base(),
          @errors != [] && (@error_class || input_error_class())
        ]}
        {Map.delete(@rest, :"aria-describedby")}
      />
    </.field_wrapper>
    """
  end

  # The ids of a field's error container and hint, for `aria-describedby` (#172,
  # #3804). A control without an id gets neither: `"-error"` would name whichever
  # such field came first on the page.
  defp error_id(nil), do: nil
  defp error_id(id), do: "#{id}-error"

  defp hint_id(nil), do: nil
  defp hint_id(id), do: "#{id}-hint"

  # Everything that describes a control, in reading order: its hint, whatever
  # the caller named, its errors. The caller's `aria-describedby` arrives in
  # `rest`; the clauses above drop it from there, since a browser ignores the
  # second of two attributes with one name. `nil` (no attribute) when empty.
  defp described_by(id, hint, rest, errors) do
    [hint && hint_id(id), rest[:"aria-describedby"], errors != [] && error_id(id)]
    |> Enum.filter(& &1)
    |> case do
      [] -> nil
      ids -> Enum.join(ids, " ")
    end
  end

  # Renders a field's validation errors inside an id'd container so the input can
  # reference them via aria-describedby. Screen readers announce them on
  # validate/submit failure (the input is also marked aria-invalid). #172
  attr :id, :any, required: true, doc: "nil when the control has no id"
  attr :errors, :list, default: []

  defp field_errors(assigns) do
    ~H"""
    <div :if={@errors != []} id={@id}>
      <.error :for={msg <- @errors}>{msg}</.error>
    </div>
    """
  end

  # A field label with an optional required marker (Theme D field chrome).
  attr :label, :string, default: nil
  attr :required, :boolean, default: false

  defp field_label(assigns) do
    ~H"""
    <span :if={@label} class={field_label_class()}>
      {@label}<span
        :if={@required}
        class="ml-0.5 text-error"
        title={gettext("Required")}
        aria-hidden="true"
      >*</span>
    </span>
    """
  end

  # Help text under a field (Theme D field chrome), id'd so the control can name
  # it in `aria-describedby` (#3804).
  attr :id, :any, required: true, doc: "nil when the control has no id"
  attr :hint, :string, default: nil

  defp field_hint(assigns) do
    ~H"""
    <p :if={@hint} id={@id} class="mt-1 text-xs text-base-content/70">{@hint}</p>
    """
  end

  # The shared label + control + errors + hint scaffold, so the select/textarea/
  # text `input` clauses don't each re-implement it (and can't drift on the
  # required-marker / help-text wiring). The control is the inner block.
  attr :id, :any, default: nil
  attr :label, :string, default: nil
  attr :required, :boolean, default: false
  attr :hint, :string, default: nil
  attr :errors, :list, default: []
  slot :inner_block, required: true

  defp field_wrapper(assigns) do
    ~H"""
    <div class="mb-2">
      <label for={@id}>
        <.field_label label={@label} required={@required} />
        {render_slot(@inner_block)}
      </label>
      <.field_errors id={error_id(@id)} errors={@errors} />
      <.field_hint id={hint_id(@id)} hint={@hint} />
    </div>
    """
  end

  # Helper used by inputs to generate form errors
  defp error(assigns) do
    ~H"""
    <p class="mt-1.5 flex gap-2 items-center text-sm text-error">
      <.icon name="hero-exclamation-circle" class="size-5" />
      {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  Renders a header with title.
  """
  slot :inner_block, required: true
  slot :subtitle
  slot :actions

  def header(assigns) do
    ~H"""
    <header class={[
      @actions != [] && "flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between",
      "pb-4"
    ]}>
      <div>
        <h1 class="text-xl font-semibold tracking-tight leading-8">
          {render_slot(@inner_block)}
        </h1>
        <p :if={@subtitle != []} class="text-sm text-base-content/70">
          {render_slot(@subtitle)}
        </p>
      </div>
      <div class="flex flex-none flex-wrap items-center gap-2">{render_slot(@actions)}</div>
    </header>
    """
  end

  @doc """
  Renders a table with generic styling.

  ## Examples

      <.table id="users" rows={@users}>
        <:col :let={user} label="id">{user.id}</:col>
        <:col :let={user} label="username">{user.username}</:col>
      </.table>
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :row_id, :any, default: nil, doc: "the function for generating the row id"

  attr :row_click, :any,
    default: nil,
    doc:
      "the function for handling phx-click on each row; the row's first cell is also " <>
        "focusable and fires it on Enter, so the row opens from the keyboard too"

  attr :row_item, :any,
    default: &Function.identity/1,
    doc: "the function for mapping each row before calling the :col and :action slots"

  slot :col, required: true do
    attr :label, :string
  end

  slot :action, doc: "the slot for showing user actions in the last table column"

  def table(assigns) do
    assigns =
      with %{rows: %Phoenix.LiveView.LiveStream{}} <- assigns do
        assign(assigns, row_id: assigns.row_id || fn {id, _item} -> id end)
      end

    ~H"""
    <table class="table table-zebra">
      <thead>
        <tr>
          <th :for={col <- @col} scope="col">{col[:label]}</th>
          <th :if={@action != []} scope="col">
            <span class="sr-only">{gettext("Actions")}</span>
          </th>
        </tr>
      </thead>
      <tbody id={@id} phx-update={is_struct(@rows, Phoenix.LiveView.LiveStream) && "stream"}>
        <tr :for={row <- @rows} id={@row_id && @row_id.(row)}>
          <%!-- A click handler on a <td> is mouse-only: nothing in the row can
                take focus. The first cell carries the keyboard half — Tab
                reaches it, Enter fires the same handler. The pointer cursor
                comes from the `[phx-click]` rule in app.css. --%>
          <td
            :for={{col, i} <- Enum.with_index(@col)}
            phx-click={@row_click && @row_click.(row)}
            phx-keydown={@row_click && i == 0 && @row_click.(row)}
            phx-key={@row_click && i == 0 && "Enter"}
            tabindex={@row_click && i == 0 && "0"}
            class={
              @row_click && i == 0 &&
                "focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
            }
          >
            {render_slot(col, @row_item.(row))}
          </td>
          <td :if={@action != []} class="w-0 font-semibold">
            <div class="flex gap-4">
              <%= for action <- @action do %>
                {render_slot(action, @row_item.(row))}
              <% end %>
            </div>
          </td>
        </tr>
      </tbody>
    </table>
    """
  end

  @doc """
  Renders a data list.

  ## Examples

      <.list>
        <:item title="Title">{@post.title}</:item>
        <:item title="Views">{@post.views}</:item>
      </.list>
  """
  slot :item, required: true do
    attr :title, :string, required: true
  end

  def list(assigns) do
    ~H"""
    <ul class="card divide-y divide-base-content/10">
      <li :for={item <- @item} class="card-pad">
        <div class="text-sm font-medium text-base-content">{item.title}</div>
        <div class="text-sm text-base-content/70">{render_slot(item)}</div>
      </li>
    </ul>
    """
  end

  @doc """
  Renders a [Heroicon](https://heroicons.com).

  Heroicons come in three styles – outline, solid, and mini.
  By default, the outline style is used, but solid and mini may
  be applied by using the `-solid` and `-mini` suffix.

  You can customize the size and colors of the icons by setting
  width, height, and background color classes.

  Icons are extracted from the `deps/heroicons` directory and bundled within
  your compiled app.css by the plugin in `assets/vendor/heroicons.js`.

  ## Examples

      <.icon name="hero-x-mark" />
      <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
  """
  attr :name, :string, required: true
  attr :class, :any, default: "size-4"

  def icon(%{name: "hero-" <> _} = assigns) do
    ~H"""
    <span class={[@name, @class]} />
    """
  end

  @doc """
  The eye button that shows or hides what has been typed into a password box
  (#1806).

  Render it as the password input's next sibling inside a `relative` wrapper,
  and give the input `pr-10` so typing never runs under it — `input/1` with
  `reveal` and `KilnCMSWeb.AuthPasswordInput` do both.

  It is a `type="button"`, so pressing it never submits the form, and it works
  entirely through `Phoenix.LiveView.JS`: one click flips the input's `type`
  between `password` and `text`, and the button's own `aria-pressed` and
  `aria-label` with it. Attributes set by a JS command are *sticky* — LiveView
  re-applies them after every patch — so a server re-render (a validation
  round trip on each keystroke) does not snap the box back to dots or the button
  back to "Show password". Nothing is sent to the server. The icon follows
  `aria-pressed` through CSS, so it cannot disagree with what a screen reader
  is told.

  ## Examples

      <div class="relative">
        <input type="password" id="user-password" class="... pr-10" />
        <.password_reveal for="user-password" />
      </div>
  """
  attr :for, :string, required: true, doc: "the id of the password input it controls"

  def password_reveal(assigns) do
    assigns =
      assign(assigns,
        show_label: gettext("Show password"),
        hide_label: gettext("Hide password")
      )

    ~H"""
    <button
      type="button"
      id={@for <> "-reveal"}
      data-password-reveal
      aria-controls={@for}
      aria-pressed="false"
      aria-label={@show_label}
      title={@show_label}
      phx-click={
        JS.toggle_attribute({"type", "password", "text"}, to: "#" <> @for)
        |> JS.toggle_attribute({"aria-pressed", "false", "true"})
        |> JS.toggle_attribute({"aria-label", @show_label, @hide_label})
        |> JS.toggle_attribute({"title", @show_label, @hide_label})
      }
      class={[
        "group absolute inset-y-0 right-0 flex w-10 cursor-pointer items-center justify-center",
        "rounded-r-lg text-base-content/70 transition-colors hover:text-base-content",
        "focus-visible:outline-2 focus-visible:-outline-offset-2 focus-visible:outline-primary"
      ]}
    >
      <%!-- Wrapped, so `hidden` never has to out-rank the icon's own display. --%>
      <span class="inline-flex group-aria-pressed:hidden">
        <.icon name="hero-eye" class="size-5" />
      </span>
      <span class="hidden group-aria-pressed:inline-flex">
        <.icon name="hero-eye-slash" class="size-5" />
      </span>
    </button>
    """
  end

  ## JS Commands

  def show(js \\ %JS{}, selector) do
    JS.show(js,
      to: selector,
      time: 300,
      transition:
        {"transition-all ease-out duration-300",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95",
         "opacity-100 translate-y-0 sm:scale-100"}
    )
  end

  def hide(js \\ %JS{}, selector) do
    JS.hide(js,
      to: selector,
      time: 200,
      transition:
        {"transition-all ease-in duration-200", "opacity-100 translate-y-0 sm:scale-100",
         "opacity-0 translate-y-4 sm:translate-y-0 sm:scale-95"}
    )
  end

  @doc """
  Translates an error message using gettext.
  """
  def translate_error({msg, opts}) do
    # When using gettext, we typically pass the strings we want
    # to translate as a static argument:
    #
    #     # Translate the number of files with plural rules
    #     dngettext("errors", "1 file", "%{count} files", count)
    #
    # However the error messages in our forms and APIs are generated
    # dynamically, so we need to translate them by calling Gettext
    # with our gettext backend as first argument. Translations are
    # available in the errors.po file (as we use the "errors" domain).
    if count = opts[:count] do
      Gettext.dngettext(KilnCMSWeb.Gettext, "errors", msg, msg, count, opts)
    else
      Gettext.dgettext(KilnCMSWeb.Gettext, "errors", msg, opts)
    end
  end

  @doc """
  Translates the errors for a field from a keyword list of errors.
  """
  def translate_errors(errors, field) when is_list(errors) do
    for {^field, {msg, opts}} <- errors, do: translate_error({msg, opts})
  end

  @doc """
  A coarse "how long until", for a deadline where the exact value is noise — the
  forward twin of `ago/1`, and pluralized the same way.

  Rounds **up**. A grant created for three days has 71h59m left a moment later;
  truncating (twice — hours, then days) rendered it "2 days left" beside an
  expiry timestamp three days out. Rounding up keeps the countdown and the
  timestamp in agreement, and never tells someone they have less time than they
  do. A deadline already passed reads as "expired".
  """
  @spec time_left(DateTime.t() | nil) :: String.t()
  def time_left(nil), do: gettext("an unknown time")

  def time_left(%DateTime{} = at) do
    seconds = DateTime.diff(at, DateTime.utc_now(), :second)
    hours = ceil_div(seconds, 3600)

    cond do
      seconds <= 0 ->
        gettext("expired")

      seconds < 3600 ->
        gettext("under an hour left")

      hours < 48 ->
        ngettext("%{count} hour left", "%{count} hours left", hours, count: hours)

      true ->
        days = ceil_div(seconds, 86_400)
        ngettext("%{count} day left", "%{count} days left", days, count: days)
    end
  end

  defp ceil_div(n, d), do: div(n + d - 1, d)

  @doc """
  A coarse "how long ago", for a timestamp where the exact value is noise.

  Shared by the backup panel and the push-device list (#628): both want
  "3 days", neither wants a timestamp, and two copies meant four translated
  msgids with two call sites that could drift in wording.
  """
  @spec ago(DateTime.t() | nil) :: String.t()
  def ago(nil), do: gettext("an unknown time")

  def ago(%DateTime{} = at) do
    seconds = DateTime.diff(DateTime.utc_now(), at, :second)

    cond do
      seconds < 60 ->
        gettext("less than a minute")

      seconds < 3600 ->
        ngettext("%{count} minute", "%{count} minutes", div(seconds, 60), count: div(seconds, 60))

      seconds < 86_400 ->
        ngettext("%{count} hour", "%{count} hours", div(seconds, 3600), count: div(seconds, 3600))

      true ->
        ngettext("%{count} day", "%{count} days", div(seconds, 86_400),
          count: div(seconds, 86_400)
        )
    end
  end

  @invalid_field_errors [
    Ash.Error.Changes.InvalidAttribute,
    Ash.Error.Changes.InvalidArgument,
    Ash.Error.Action.InvalidArgument,
    Ash.Error.Query.InvalidArgument
  ]
  @required_errors [Ash.Error.Changes.Required, Ash.Error.Query.Required]

  @doc """
  One sentence for an Ash write error, for a settings page's flash (#1080).

  `KilnCMSWeb.BrandingLive`, `CodeInjectionLive` and `FeedSettingsLive` each
  carried a private copy of this and the copies had already drifted:
  Branding's rendered `"field: message"` **without** interpolating an error's
  `vars`, so a refused CSP origin or brand token reached the admin as a literal
  `%{value}` template — the exact bug #648 fixed in one of the others. Now one
  copy: every error is rendered through `Exception.message/1`, which is what
  Splode interpolates `vars` in (reading `.message` off the struct hands back
  the raw template, which is how a refused CSP origin once reached the admin as
  a literal `%{value}`). `FormBuilderLive` and `FormSettingsLive` use it too
  (#3275), so no console keeps a private formatter that can drift from it.

  An `Ash.Error.Changes.InvalidAttribute` is rendered as `"<Label>: <its
  message>."` (#3859): Ash's own message wraps it in English, `"Invalid value
  provided for name: …"` with a `"Value: …"` line, which named the raw
  attribute and stayed English in every locale. The label is the caller's
  translated one from `:labels`, else the attribute's name humanised
  (`Phoenix.Naming.humanize/1`), so a flash for two refused fields still says
  which is which. The message goes through the `"errors"` gettext domain, as
  a form field's error does (`translate_error/1`), with every var filled in.
  A validation that translated its own message (with `gettext` in the admin's
  locale) passes through unchanged.

  An `InvalidArgument` is rendered the same way, and a `Required` as
  `"<Label>: is required."` (#3865), so neither shows Ash's English sentence,
  the raw field name or the refused value. A validation that several fields are
  all present says so of each of them. An error of these types without a
  message says "is invalid". The label and message are joined by a translated
  string, since French puts a space before the colon.

  Options:

    * `:forbidden` — the sentence for `%Ash.Error.Forbidden{}` (the caller
      knows what "this" is; the default is generic).
    * `:fallback` — the sentence when the error class carries no message at
      all. Defaults to a generic "could not be saved".
    * `:labels` — a map of attribute to its translated label, as the page
      shows it (`%{script_src: gettext("Script sources")}`), for the subject
      of a refused attribute or argument. An attribute not in it is humanised;
      one mapped to `false` gets no subject, for a message that is already a
      whole sentence (a publish gate's, on `:state`).
  """
  @spec ash_error_message(term(), keyword()) :: String.t()
  def ash_error_message(error, opts \\ [])

  def ash_error_message(%Ash.Error.Forbidden{}, opts) do
    Keyword.get_lazy(opts, :forbidden, fn ->
      gettext("You don't have permission to change this.")
    end)
  end

  def ash_error_message(error, opts) do
    labels = Keyword.get(opts, :labels, %{})

    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.map_join(" ", fn error ->
      error |> without_bread_crumbs() |> error_text(labels) |> sentence()
    end)
    |> case do
      "" -> Keyword.get_lazy(opts, :fallback, fn -> gettext("The change could not be saved.") end)
      message -> message
    end
  end

  # A refused attribute or argument: "<Label>: <its own message>.", without
  # Ash's English "Invalid value provided for <field>:" or the value it prints
  # after it, which for an argument may be a password (#3859, #3865).
  defp error_text(%struct{} = error, labels) when struct in @invalid_field_errors do
    message =
      if is_binary(error.message) and error.message != "",
        do: error.message,
        else: "is invalid"

    labelled(error.field, translated_with(message, error_vars(error)), labels)
  end

  # Ash's own sentence is "attribute <field> is required", in English.
  defp error_text(%struct{} = error, labels) when struct in @required_errors,
    do: labelled(error.field, translated_with("is required", []), labels)

  # `validate present([:host, :from_email])` with one of them blank: Ash's
  # sentence is "host, from_email: exactly 2 of host,from_email must be
  # present". Every one of them is required, so each is said by its label.
  defp error_text(%Ash.Error.Changes.InvalidChanges{fields: [_ | _] = fields} = error, labels) do
    if Keyword.get(error_vars(error), :exactly) == length(fields),
      do: Enum.map_join(fields, " ", &labelled(&1, translated_with("is required", []), labels)),
      else: Exception.message(error)
  end

  defp error_text(error, _labels), do: Exception.message(error)

  # The separator is in the translated string: French puts a space before the
  # colon.
  defp labelled(field, text, labels) do
    case field_label(field, labels) do
      nil -> text |> capitalized() |> with_period()
      label -> with_period(gettext("%{label}: %{message}", label: label, message: text))
    end
  end

  defp field_label(nil, _labels), do: nil

  defp field_label(field, labels) do
    case Map.get(labels, field) do
      label when is_binary(label) -> label
      false -> nil
      _none -> field |> to_string() |> Phoenix.Naming.humanize()
    end
  end

  # Through the `"errors"` domain, like a form field's error, each var filled
  # in as Splode fills it (`inspect/1`). A message naming a placeholder no var
  # binds is only filled, not translated: Gettext would log the missing
  # binding.
  defp translated_with(message, vars) do
    bindings = for {key, value} <- vars, is_atom(key), into: %{}, do: {key, inspect(value)}
    bound = bindings |> Map.keys() |> Enum.map(&Atom.to_string/1)
    named = ~r/%\{(\w+)\}/ |> Regex.scan(message, capture: :all_but_first) |> List.flatten()

    if Enum.all?(named, &(&1 in bound)),
      do: Gettext.dgettext(KilnCMSWeb.Gettext, "errors", message, bindings),
      else: fill(message, bindings)
  end

  defp fill(message, bindings),
    do:
      Enum.reduce(bindings, message, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", value)
      end)

  defp error_vars(%{vars: vars}) when is_list(vars) or is_map(vars), do: Enum.to_list(vars)
  defp error_vars(_error), do: []

  defp capitalized(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest
  defp capitalized(message), do: message

  defp with_period(message) do
    trimmed = String.trim_trailing(message)
    if String.ends_with?(trimmed, [".", "!", "?", "…"]), do: trimmed, else: trimmed <> "."
  end

  # Splode prefixes a message with its bread crumbs ("Error returned from:
  # KilnCMS.CMS.FormField.create"), which name the call path, not anything an
  # admin can act on (#2717: a create's refusal reached the flash with them).
  defp without_bread_crumbs(%{bread_crumbs: [_ | _]} = error), do: %{error | bread_crumbs: []}
  defp without_bread_crumbs(error), do: error

  # Ash's InvalidAttribute renders "field: message." and a validation's own
  # message may already end in "." (CspOrigins does), so the flash ended in
  # ".." (#3275). Collapse a doubled period ending a line (a "Value: …" line
  # may follow it); an ellipsis is left alone.
  defp sentence(message),
    do: Regex.replace(~r/(?<!\.)\.\.$/m, String.trim(message), ".")

  @docs_base "https://github.com/The-Verscienta/kiln_cms/blob/main/docs/"

  @doc """
  The URL of a guide under `docs/`, for a console "Learn more" link — e.g.
  `docs_url("comments.md#from-a-discussion-to-a-task")`. The repository copy,
  like the backup guide the overview links: it is always there, and GitHub
  renders the heading anchors the fragment names.
  """
  @spec docs_url(String.t()) :: String.t()
  def docs_url(page), do: @docs_base <> page

  @doc """
  A "?" button that opens a short, plain-language explanation of the feature
  beside it (#1822): calendar lanes, the health filter, task anchoring.

  The panel is a native `popover` driven by `popovertarget`, so it needs no
  hook and no inline script: the button is a real `<button>` (Tab reaches it,
  Enter/Space open it, and the browser exposes its expanded state), Escape or a
  click elsewhere closes the panel, and the panel follows its button in the
  DOM, so Tab moves on into its "Learn more" link. The open state lives in the
  browser, not in an attribute, so a LiveView patch does not shut it.
  Positioning is `.help-tip-panel` in `app.css`; the `anchor-name` pair is per
  tip because CSS anchor names are page-global.

  `label` is the button's accessible name — say what it explains ("About
  lanes"), since the visible mark is only a "?". `title` heads the panel and
  names it for assistive tech. `learn_more` is an optional docs URL, opened in
  a new tab.

      <.help_tip id="calendar-lanes-help" label={gettext("About lanes")} title={gettext("Lanes")}>
        {gettext("Each lane is one kind of date.")}
      </.help_tip>
  """
  attr :id, :string, required: true, doc: "the panel's id; the button is `<id>-button`"
  attr :label, :string, required: true, doc: "the button's accessible name"
  attr :title, :string, required: true, doc: "the panel's heading"
  attr :learn_more, :string, default: nil, doc: "an optional docs URL"
  attr :class, :any, default: nil
  slot :inner_block, required: true, doc: "one to three plain sentences"

  def help_tip(assigns) do
    ~H"""
    <span class={["inline-flex align-middle", @class]}>
      <button
        type="button"
        id={"#{@id}-button"}
        class="help-tip-button"
        popovertarget={@id}
        aria-label={@label}
        style={"anchor-name: --#{@id}"}
      >
        <.icon name="hero-question-mark-circle" class="size-4" />
      </button>
      <span
        id={@id}
        popover="auto"
        role="dialog"
        aria-labelledby={"#{@id}-title"}
        class="help-tip-panel"
        style={"position-anchor: --#{@id}"}
      >
        <span class="flex items-start justify-between gap-3">
          <span id={"#{@id}-title"} class="block font-semibold">{@title}</span>
          <button
            type="button"
            popovertarget={@id}
            popovertargetaction="hide"
            aria-label={gettext("Close")}
            class="help-tip-button -mr-1 -mt-0.5"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </span>
        <span class="mt-1 block text-base-content/80">{render_slot(@inner_block)}</span>
        <a
          :if={@learn_more}
          href={@learn_more}
          target="_blank"
          rel="noopener"
          class="link mt-2 inline-flex items-center gap-1 text-sm font-medium text-primary-ink"
        >
          {gettext("Learn more")}
          <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
          <span class="sr-only">{gettext("(opens in a new tab)")}</span>
        </a>
      </span>
    </span>
    """
  end
end
