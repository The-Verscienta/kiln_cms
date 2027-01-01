defmodule KilnCMSWeb.VersionDiffComponents do
  @moduledoc """
  Renders a `KilnCMS.CMS.VersionDiff` — the editor's side-by-side version
  comparison (#467).

  The diff itself is computed in the CMS layer; everything here is presentation:
  the human labels for attribute names and block types, and the markup for a
  word-level run. The modal shell is `KilnCMSWeb.CoreComponents.modal/1` (#693),
  which owns the scrim, the focus trap, Escape and the ARIA wiring.

  Changed prose renders as real `<del>`/`<ins>` elements rather than coloured
  spans. Colour alone doesn't survive a screen reader or a monochrome display,
  and "what changed" is the entire content of this view. For the same reason the
  tints carry `*-ink` rather than the raw accent: an accent used as text on its
  own pale tint only reaches ~2-4:1 (see the ink-token note in `assets/css/app.css`).
  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext

  import KilnCMSWeb.CoreComponents, only: [icon: 1, modal: 1]

  alias KilnCMS.CMS.FieldDisplay
  alias KilnCMS.CMS.VersionDiff

  @doc """
  The compare modal.

  `left` and `right` are the two sides being compared, each
  `%{label: String.t(), version_id: String.t() | nil}` — a `nil` `version_id`
  means the unsaved working draft, which has nothing to restore to.
  """
  attr :diff, VersionDiff, required: true
  attr :left, :map, required: true
  attr :right, :map, required: true

  # Custom-field rows (#2294): the definitions in scope, by field name, give a
  # row its label and its typed value; `display` is the media / reference
  # targets the diff names, resolved once by the caller as the reader.
  attr :definitions, :map, default: %{}
  attr :display, :map, default: nil

  # Whether the Restore buttons are offered, and why not (#2294 follow-up). The
  # `restore` handler enforces the same rule; this only keeps the UI honest.
  attr :can_restore?, :boolean, default: true
  attr :restore_refusal, :string, default: nil

  def version_compare(assigns) do
    ~H"""
    <.modal id="version-compare-dialog" on_close="close_compare">
      <:title>{gettext("Compare versions")}</:title>
      <:subtitle>
        <div class="flex flex-wrap items-center gap-2">
          <.side_label side={@left} can_restore?={@can_restore?} restore_refusal={@restore_refusal} />
          <.icon name="hero-arrow-right" class="size-4 shrink-0" />
          <.side_label side={@right} can_restore?={@can_restore?} restore_refusal={@restore_refusal} />
        </div>
      </:subtitle>

      <.diff_body diff={@diff} definitions={@definitions} display={@display} />
    </.modal>
    """
  end

  attr :diff, VersionDiff, required: true
  attr :definitions, :map, default: %{}
  attr :display, :map, default: nil
  attr :identical, :string, default: nil

  defp diff_body(assigns) do
    ~H"""
    <div class="flex-1 overflow-y-auto p-4">
      <p :if={!@diff.changed?} class="text-sm text-base-content/70">
        {@identical || gettext("These two versions are identical.")}
      </p>

      <section :if={@diff.fields != []} class="mb-6">
        <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
          {gettext("Fields")}
        </h3>
        <ul class="space-y-3">
          <li :for={field <- @diff.fields} class="rounded border border-base-content/10 p-3">
            <div class="flex flex-wrap items-center gap-2">
              <span class="text-sm font-medium">{field_label(field.name)}</span>
              <.status_pill status={field.status} />
              <%!-- Restore sits a few inches away in this same modal, and it
                      moves editorial content only — workflow and attribution
                      are left as they are. Saying so here is the difference
                      between a documented rule and a silent no-op (#691). The
                      rationale is a visible line rather than a `title=`
                      tooltip: `/editor` ships as an installable PWA (#65),
                      and a phone has no hover. --%>
              <.pill :if={!field.restorable?} tone="bg-base-200 text-base-content/70">
                {gettext("Not restored")}
              </.pill>
            </div>
            <p :if={!field.restorable?} class="mt-1 text-xs text-base-content/70">
              {gettext(
                "Restoring a version reverts editorial content. Workflow state, schedule and author stay as they are."
              )}
            </p>
            <.field_body field={field} definitions={@definitions} display={@display} />
          </li>
        </ul>
      </section>

      <%!-- Gated on `changed?`, not on the block list: an identical pair still
              carries every block as `:unchanged`, and printing "No changes"
              forty times under a banner saying the versions are identical is
              noise, not context. --%>
      <section :if={@diff.changed? && @diff.blocks != []}>
        <h3 class="mb-2 text-xs font-semibold uppercase tracking-wide text-base-content/70">
          {gettext("Content blocks")}
        </h3>
        <ol class="space-y-2">
          <li
            :for={block <- @diff.blocks}
            class={[
              "rounded border p-3",
              block_border(block)
            ]}
          >
            <div class="flex flex-wrap items-center gap-2">
              <span class="text-sm font-medium">{block_label(block.type)}</span>
              <.status_pill status={block.status} />
              <.pill :if={block.moved?} tone="bg-info/20 text-info-ink">
                {gettext("Moved %{from} → %{to}",
                  from: block.old_index + 1,
                  to: block.new_index + 1
                )}
              </.pill>
            </div>

            <p
              :if={block.status == :unchanged && !block.moved?}
              class="mt-1 text-xs text-base-content/70"
            >
              {gettext("No changes")}
            </p>

            <p :if={block.inline} class="mt-2 text-sm leading-relaxed">
              <.runs runs={block.inline} />
            </p>

            <%!-- Rendered alongside the prose runs, not instead of them. A
                    block whose text is untouched but whose `level`, `citation`
                    or `alt` changed produces an all-`:eq` inline diff, and
                    gating this on `inline == nil` hid the only thing that
                    actually changed. `VersionDiff` drops the prose fields from
                    `fields` when it emitted runs for them. --%>
            <dl :if={block.fields != []} class="mt-2 space-y-1 text-sm">
              <div :for={change <- block.fields} class="flex flex-wrap items-baseline gap-2">
                <dt class="text-xs uppercase tracking-wide text-base-content/70">
                  {change.name}
                </dt>
                <dd class="flex flex-wrap items-baseline gap-2">
                  <.value_pair old={change.old} new={change.new} />
                </dd>
              </div>
            </dl>
          </li>
        </ol>
      </section>
    </div>
    """
  end

  @doc """
  The restore preview (#2294): what restoring a version will change, shown
  before it happens, with the confirm step.

  `preview` is the map the editor builds from `RestoreVersion.preview/3`:
  `:label` (the version), `:version_id`, `:diff` (the current document against
  what the restore will leave; `nil` when the restore would fail), `:definitions`,
  `:display`, `:dropped` (stored custom keys the restore discards), `:left_out`
  (values it can't bring back, `KilnCMS.CMS.RestoredValues`) and `:error`
  (why it would fail, or `nil`). Confirm is offered only when `:error` is `nil`.
  """
  attr :preview, :map, required: true

  def restore_preview(assigns) do
    ~H"""
    <.modal id="restore-preview-dialog" on_close="cancel_restore">
      <:title>{gettext("Restore this version?")}</:title>
      <:subtitle>
        <span class="truncate rounded bg-base-200 px-2 py-0.5 text-xs">{@preview.label}</span>
      </:subtitle>

      <div class="flex min-h-0 flex-1 flex-col">
        <p
          :if={@preview.error}
          id="restore-preview-error"
          role="alert"
          class="m-4 rounded border border-error/40 bg-error/10 p-3 text-sm text-error-ink"
        >
          {@preview.error}
        </p>

        <section
          :if={@preview.dropped != []}
          id="restore-preview-dropped"
          class="m-4 rounded border border-warning/40 bg-warning/10 p-3"
        >
          <h3 class="text-sm font-medium text-warning-ink">
            {gettext("These custom fields will be discarded")}
          </h3>
          <p class="mt-1 text-xs text-base-content/70">
            {gettext(
              "That version stored a value for each of these, but no field definition declares it any more."
            )}
          </p>
          <ul class="mt-2 flex flex-wrap gap-2">
            <li
              :for={key <- @preview.dropped}
              data-dropped-key={key}
              class="rounded bg-base-200 px-2 py-0.5 font-mono text-xs"
            >
              {key}
            </li>
          </ul>
        </section>

        <section
          :if={@preview.left_out != []}
          id="restore-preview-left-out"
          class="m-4 rounded border border-warning/40 bg-warning/10 p-3"
        >
          <h3 class="text-sm font-medium text-warning-ink">
            {gettext("These values can't be brought back")}
          </h3>
          <p class="mt-1 text-xs text-base-content/70">
            {gettext(
              "Everything else in that version is restored. A field left without a value stays blank, even if it is required."
            )}
          </p>
          <ul class="mt-2 list-disc space-y-1 pl-5 text-sm">
            <li :for={entry <- @preview.left_out} data-left-out={entry.field}>
              {entry.message}
            </li>
          </ul>
        </section>

        <.diff_body
          :if={@preview.diff}
          diff={@preview.diff}
          definitions={@preview.definitions}
          display={@preview.display}
          identical={gettext("Restoring this version would not change anything.")}
        />
      </div>

      <div class="flex justify-end gap-2 border-t border-base-content/10 p-4">
        <button type="button" phx-click="cancel_restore" class="btn btn-sm btn-default">
          {gettext("Cancel")}
        </button>
        <button
          :if={!@preview.error}
          type="button"
          id="confirm-restore"
          phx-click="confirm_restore"
          phx-value-version_id={@preview.version_id}
          class="btn btn-sm btn-primary"
        >
          {gettext("Restore this version")}
        </button>
      </div>
    </.modal>
    """
  end

  attr :side, :map, required: true
  attr :can_restore?, :boolean, default: true
  attr :restore_refusal, :string, default: nil

  defp side_label(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1.5">
      <span class="truncate rounded bg-base-200 px-2 py-0.5 text-xs">{@side.label}</span>
      <button
        :if={@side.version_id}
        type="button"
        phx-click={@can_restore? && "restore"}
        phx-value-version_id={@side.version_id}
        disabled={!@can_restore?}
        aria-disabled={to_string(!@can_restore?)}
        title={@restore_refusal}
        class="btn-link text-xs text-primary-ink hover:underline disabled:cursor-not-allowed disabled:opacity-50 disabled:no-underline"
      >
        {gettext("Restore")}
      </button>
    </span>
    """
  end

  @doc """
  The per-key detail of one whole-map conflict row (#2294): each custom field
  that differs between the live value (`old`) and the draft's (`new`), with
  its label, the typed value on each side and an added / removed / changed
  pill. Renders nothing for an empty list, never an empty box.
  """
  attr :entries, :list, required: true
  attr :definitions, :map, default: %{}
  attr :display, :map, default: nil
  attr :id, :string, required: true

  def entry_detail(assigns) do
    assigns = assign(assigns, :display, assigns.display || FieldDisplay.empty_context())

    ~H"""
    <dl :if={@entries != []} id={@id} class="w-full space-y-1 text-sm">
      <div
        :for={entry <- @entries}
        class="flex flex-wrap items-baseline gap-2"
        data-custom-field={entry.key}
      >
        <dt class="text-xs uppercase tracking-wide text-base-content/70">
          {entry_label(@definitions, entry.key)}
        </dt>
        <dd class="flex flex-wrap items-baseline gap-2">
          <.status_pill status={entry.status} />
          <.item_changes
            :if={Map.get(entry, :items)}
            items={entry.items}
            definition={Map.get(@definitions, entry.key)}
            display={@display}
          />
          <.value_pair
            :if={!Map.get(entry, :items)}
            old={entry.old}
            new={entry.new}
            format={&entry_side(Map.get(@definitions, entry.key), entry, &1, @display)}
          />
        </dd>
      </div>
    </dl>
    """
  end

  attr :field, :map, required: true
  attr :definitions, :map, default: %{}
  attr :display, :map, default: nil

  defp field_body(assigns) do
    assigns = assign(assigns, :display, assigns.display || FieldDisplay.empty_context())

    ~H"""
    <p :if={@field.inline} class="mt-1 text-sm leading-relaxed">
      <.runs runs={@field.inline} />
    </p>

    <dl :if={@field.entries != []} class="mt-1 space-y-1 text-sm">
      <div
        :for={entry <- @field.entries}
        class="flex flex-wrap items-baseline gap-2"
        data-custom-field={entry.key}
      >
        <dt class="text-xs uppercase tracking-wide text-base-content/70">
          {entry_label(@definitions, entry.key)}
        </dt>
        <dd class="flex flex-wrap items-baseline gap-2">
          <.status_pill status={entry.status} />
          <.item_changes
            :if={Map.get(entry, :items)}
            items={entry.items}
            definition={Map.get(@definitions, entry.key)}
            display={@display}
          />
          <.value_pair
            :if={!Map.get(entry, :items)}
            old={entry.old}
            new={entry.new}
            format={&entry_side(Map.get(@definitions, entry.key), entry, &1, @display)}
          />
        </dd>
      </div>
    </dl>

    <p :if={is_nil(@field.inline) && @field.entries == []} class="mt-1 text-sm">
      <.value_pair old={@field.old} new={@field.new} />
    </p>
    """
  end

  defp entry_side(definition, entry, value, display) do
    other = if value == entry.old, do: entry.new, else: entry.old
    FieldDisplay.display_change(definition, value, other, display)
  end

  # The per-item diff of a flexible field (#2282): one row per item that was
  # added, removed, changed or moved, in the new order. Items that only kept
  # their place are not listed.
  attr :items, :list, required: true
  attr :definition, :any, default: nil
  attr :display, :map, required: true

  defp item_changes(assigns) do
    assigns =
      assign(
        assigns,
        :shown,
        Enum.reject(assigns.items, &(&1.status == :unchanged and not &1.moved?))
      )

    ~H"""
    <ol class="w-full space-y-1" data-flexible-items>
      <li
        :for={item <- @shown}
        class="flex flex-wrap items-baseline gap-2"
        data-item-id={item.id}
        data-item-status={item.status}
      >
        <.status_pill :if={item.status != :unchanged} status={item.status} />
        <.pill :if={item.moved? or item.status == :unchanged} tone="bg-info/20 text-info-ink">
          {gettext("Moved")}
        </.pill>
        <.value_pair
          old={if item.status in [:added, :unchanged], do: nil, else: item.old}
          new={if item.status == :removed, do: nil, else: item.new}
          format={&FieldDisplay.display_item(@definition, &1, @display)}
        />
      </li>
    </ol>
    """
  end

  attr :old, :any, required: true
  attr :new, :any, required: true
  attr :format, :any, default: &FieldDisplay.format/1

  defp value_pair(assigns) do
    ~H"""
    <del :if={present?(@old)} class="rounded bg-error/20 px-1 text-error-ink">{@format.(@old)}</del>
    <.icon :if={present?(@old) && present?(@new)} name="hero-arrow-right" class="size-3 shrink-0" />
    <ins :if={present?(@new)} class="rounded bg-success/20 px-1 text-success-ink no-underline">
      {@format.(@new)}
    </ins>
    <span :if={!present?(@old) && !present?(@new)} class="text-base-content/70">—</span>
    """
  end

  # Runs are rendered inline, relying on HTML's normal whitespace collapsing.
  # The tokenizer keeps each run's own separators, so the joined runs already
  # read as the original prose — and `whitespace-pre-wrap` would additionally
  # preserve the template's newlines *between* runs, breaking a sentence onto one
  # line per changed word.
  attr :runs, :list, required: true

  defp runs(assigns) do
    ~H"""
    <%= for {op, text} <- @runs do %>
      <del :if={op == :del} class="bg-error/20 text-error-ink">{text}</del>
      <ins :if={op == :ins} class="bg-success/20 text-success-ink no-underline">{text}</ins>
      <span :if={op == :eq}>{text}</span>
    <% end %>
    """
  end

  # The one pill shape in this view. Three call sites render side by side in the
  # same flex row, so a padding or radius tweak on one of them is immediately
  # visible against the other two.
  attr :tone, :string, required: true
  slot :inner_block, required: true

  defp pill(assigns) do
    ~H"""
    <span class={["rounded px-1.5 py-0.5 text-[10px] font-medium uppercase tracking-wide", @tone]}>
      {render_slot(@inner_block)}
    </span>
    """
  end

  attr :status, :atom, required: true

  defp status_pill(assigns) do
    ~H"""
    <.pill tone={status_class(@status)}>{status_label(@status)}</.pill>
    """
  end

  defp status_class(:added), do: "bg-success/20 text-success-ink"
  defp status_class(:removed), do: "bg-error/20 text-error-ink"
  defp status_class(:changed), do: "bg-warning/20 text-warning-ink"
  defp status_class(_unchanged), do: "bg-base-200 text-base-content/70"

  defp status_label(:added), do: gettext("Added")
  defp status_label(:removed), do: gettext("Removed")
  defp status_label(:changed), do: gettext("Changed")
  defp status_label(_unchanged), do: gettext("Unchanged")

  defp block_border(%{status: :added}), do: "border-success/40"
  defp block_border(%{status: :removed}), do: "border-error/40"
  defp block_border(%{status: :changed}), do: "border-warning/40"
  defp block_border(%{moved?: true}), do: "border-info/40"
  defp block_border(_block), do: "border-base-content/10"

  defp present?(nil), do: false
  defp present?(""), do: false
  defp present?(value) when is_map(value), do: map_size(value) > 0
  defp present?(value) when is_list(value), do: value != []
  defp present?(_value), do: true

  # A field with no definition (retired, renamed or deleted since the version
  # was saved) keeps its stored key, which is all that is left to name it.
  defp entry_label(definitions, key) do
    case Map.get(definitions, key) do
      %{label: label} when is_binary(label) and label != "" -> label
      _retired -> key
    end
  end

  # The labels, keyed rather than ordered (#712). Display order is
  # `KilnCMS.CMS.VersionFields.field_order/0`'s business and is not restated
  # here: the same nineteen names in the same order used to live in both places,
  # independently maintained, with nothing to notice when they stopped agreeing.
  @labels %{
    title: "Title",
    working_title: "Working title",
    slug: "Slug",
    path_alias: "Path alias",
    excerpt: "Excerpt",
    state: "State",
    audience: "Audience",
    locale: "Locale",
    seo_title: "SEO title",
    seo_description: "SEO description",
    seo_keywords: "SEO keywords",
    seo_image: "SEO image",
    canonical_url: "Canonical URL",
    noindex: "Hide from search engines",
    nofollow: "Do not follow links",
    published_at: "Published at",
    scheduled_at: "Scheduled at",
    proposed_publish_at: "Proposed publish date",
    unpublish_at: "Unpublish at",
    expiry_action: "On expiry",
    review_after_days: "Review every (days)",
    last_reviewed_at: "Last reviewed",
    author_id: "Author",
    category_id: "Category",
    featured_image_id: "Featured image",
    custom_fields: "Custom fields",
    # Where the document sits (#1597). Reported, because a move belongs in
    # history; not restorable — see `KilnCMS.CMS.VersionFields`.
    parent_id: "Parent",
    position: "Order among siblings"
  }

  @field_order KilnCMS.CMS.VersionFields.field_order()

  # A compile-time gate, in both directions. Reading `field_order/0` here makes
  # this module recompile whenever that list moves, so neither drift survives a
  # build:
  #
  #   * an ordered name with no label would fall through to
  #     `Phoenix.Naming.humanize/1` — untranslated, with nothing going red
  #   * a label for a name nobody orders is a dead clause that stays forever
  #
  # `content_editor_compare_test.exs` still gates the wider question this cannot
  # see: an attribute a *resource* declares that reached neither list.
  @unlabelled Enum.reject(@field_order, &Map.has_key?(@labels, &1))
  @unordered @labels |> Map.keys() |> Enum.reject(&(&1 in @field_order))

  if @unlabelled != [] or @unordered != [] do
    raise """
    KilnCMSWeb.VersionDiffComponents labels and \
    KilnCMS.CMS.VersionFields.field_order/0 have drifted.

      no label, would render untranslated: #{inspect(@unlabelled)}
      labelled but never ordered (dead):   #{inspect(@unordered)}
    """
  end

  @field_labels Enum.map(@field_order, &{&1, Map.fetch!(@labels, &1)})

  @doc """
  The attributes `field_label/1` has an explicit translated label for.

  In `KilnCMS.CMS.VersionFields.field_order/0` order, and equal to it as a set —
  see the compile-time gate above.
  """
  @spec labelled_fields() :: [atom()]
  def labelled_fields, do: Keyword.keys(@field_labels)

  @doc """
  Human label for a diffed attribute.

  Falls back to the humanized attribute name, which is untranslated — see
  `labelled_fields/0`.
  """
  @spec field_label(atom()) :: String.t()
  for {field, label} <- @field_labels do
    # `gettext/1` extracts at compile time, so the msgid has to reach it as a
    # literal — which it does, because `unquote/1` substitutes before expansion.
    def field_label(unquote(field)), do: gettext(unquote(label))
  end

  def field_label(name), do: name |> to_string() |> Phoenix.Naming.humanize()

  defp block_label(nil), do: gettext("Block")
  defp block_label(type), do: type |> to_string() |> Phoenix.Naming.humanize()
end
