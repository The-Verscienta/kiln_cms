defmodule KilnCMSWeb.ContentEditor.InspectorComponents do
  @moduledoc """
  Function components for the content editor's right inspector rail (Theme A):
  the tab strip and section cards, the Settings panel's building blocks
  (assignment/tasks, releases, document notes, tag picker, custom field inputs,
  featured image, social card) and the History/Preview panel pieces (#1311).

  Moved verbatim from `KilnCMSWeb.ContentEditorLive`. Events stay untargeted,
  so they keep landing on the enclosing LiveView, and nothing here introduces
  a `<form>` — the whole rail renders inside the page's own editor form, where
  the HTML parser silently drops a nested one.
  """

  use KilnCMSWeb, :html

  import KilnCMSWeb.BlockDiscussionComponents, only: [comment_card: 1]

  import KilnCMSWeb.ContentEditor.Shared,
    only: [blank_to_nil: 1, selected_tag_ids: 2, user_label: 1, with_counts: 2]

  alias KilnCMS.CMS.FieldConstraints
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldWidgets
  alias KilnCMSWeb.ContentEditor.Conditional
  alias KilnCMSWeb.ContentEditor.GroupRows
  alias KilnCMSWeb.ContentEditor.HoursOpenNow
  alias KilnCMSWeb.ContentEditor.HoursPaste
  alias KilnCMSWeb.ContentEditor.StringParams

  # The scalar lists that render one input per item (#2289); a multiple
  # `:select` keeps its tag picker. Of those, a date, date-time, time or
  # colour box holds one whole value and adds it by Enter or its Add button.
  @list_input_types KilnCMS.CMS.ScalarLists.types() -- [:select]
  @whole_value_types [:date, :datetime, :time, :color]
  # A plugin type's list (#2680) is whole-value when its input is a picker.
  @whole_value_inputs ~w(date datetime-local time color month week)

  require Logger

  # Whether this record currently carries a passphrase (#496). Derived from the
  # record rather than kept as an assign, so it cannot go stale against a save —
  # the rail only ever needs to know *that* one is set, never what it is.
  def content_locked?(record), do: not is_nil(Map.get(record || %{}, :access_password_hash))
  # Options for the media custom fields; other field types need none (a
  # reference searches its target itself — `ReferencePicker`). A gallery takes
  # the library rows themselves: it renders thumbnails, and a just-picked id
  # whose snapshot hasn't resolved yet looks its url up here.
  # Both media shapes take the library rows themselves: they render thumbnails,
  # and a just-picked id whose snapshot hasn't resolved yet looks its url up here.
  def custom_field_options(%{field_type: :media}, media), do: media

  def custom_field_options(_definition, _media), do: []
  # Why the intelligence panel came back empty.
  #
  # "Publish this page to index it" used to be one of the answers, and it is
  # gone because it stopped being true (#852): an unpublished anchor now has its
  # centroid computed in memory, so a never-published draft compares like any
  # other document. What is left is the operator's setting, and genuinely
  # finding nothing.
  def intel_empty_reason(record) do
    if KilnCMS.Search.semantic?() do
      empty_document_reason(record)
    else
      gettext("Semantic search is off, so there is nothing to compare against.")
    end
  end

  # An empty document has no block text to embed, so there is nothing to compare
  # *from* — distinct from comparing and finding nothing, and fixable by writing
  # something rather than by waiting.
  defp empty_document_reason(record) do
    if blank_document?(record) do
      gettext("Add some content — suggestions come from what this page says.")
    else
      gettext("Nothing similar found.")
    end
  end

  # Shares `BlockIndexer`'s projection rather than re-deriving "has any text":
  # the question the panel is answering is "was there anything to embed", and
  # the answer has to be the one the embedder would give. It also handles an
  # unloaded `blocks` without raising.
  defp blank_document?(record), do: KilnCMS.Search.BlockIndexer.embedding_inputs(record) == []

  # Why the suggestion list came back empty — an unexplained empty panel reads
  # as broken. Same #852 change: the anchor no longer has to be published for
  # its neighbours to be found, so "publish this page" is no longer the reason.
  # (Only the *neighbours* are still published-only, which is a property of the
  # reader-facing surface and not something the author can act on here.)
  # Semantic search is checked FIRST, unlike the duplicates panel. With it off,
  # `Seo.Links.candidates/2` falls back to a keyword search built from the title
  # and focus keyphrase, which never reads the blocks — so telling the author to
  # add content would be advice that changes nothing.
  def link_empty_reason(record) do
    cond do
      not KilnCMS.Search.semantic?() ->
        gettext("No related pages matched. Enabling semantic search improves these results.")

      blank_document?(record) ->
        gettext("Add some content — suggestions come from what this page says.")

      true ->
        gettext("No related pages found yet.")
    end
  end

  # Accessible tag picker (#153): a labeled checkbox group replacing the native
  # <select multiple> (no ⌘/Ctrl needed). Each tag is its own labeled control;
  # the array submits under the same `tag_ids[]` name the relationship expects.
  #
  # Tags are sectioned by their `TagGroup` — collapsible, alphabetical within a
  # section, with a client-side filter box — so a large vocabulary stays
  # scannable. Groups may be scoped to certain content types; groups that don't
  # apply to `kind` are omitted.
  attr :form, :any, required: true
  attr :tag_index, :any, required: true
  attr :record, :any, required: true
  attr :open_sections, :any, required: true
  attr :tag_query, :string, default: ""
  attr :tags_capped?, :boolean, default: false
  attr :tag_limit, :integer, default: 500
  # Whether the editor may add a tag from the filter box (#1805) — the
  # `CMS.can_create_tag?/3` answer, so a role the Taxonomy policies refuse is
  # never offered a button that would only fail.
  attr :can_create?, :boolean, default: false
  # A tag set the type shares across locales, on a translation (#1859): shown,
  # not editable. The checkboxes are disabled, and a hidden input per ticked
  # tag re-sends the set unchanged, as `category_field/1` does for its select.
  attr :locked, :boolean, default: false

  def tag_picker(assigns) do
    # A **MapSet**, not a list (#528). Membership is tested three times per tag
    # — the checkbox, the section count, and the filter — and this component
    # re-renders on every `validate`, i.e. per keystroke anywhere in the form.
    selected = selected_tag_ids(assigns.form, assigns.record)

    # The skeleton — which tag sits in which section, and its downcased filter
    # key — is computed once per RECORD change (`refresh_tag_index/1`), not per
    # render. Only the per-section tick counts depend on `selected`, so only
    # they are recomputed here.
    sections = with_counts(assigns.tag_index.sections, selected)
    filtering? = assigns.tag_query != ""

    assigns =
      assigns
      |> assign(:selected, selected)
      |> assign(:sections, sections)
      |> assign(:filtering?, filtering?)
      # "Create tag “…”" (#1805) is offered while the query names no tag the
      # picker is showing. A name that does exist elsewhere (a group scoped to
      # another type) is still safe to submit: the server ticks that tag
      # rather than making a second one.
      |> assign(:offer_create?, offer_create?(assigns, sections, filtering?))
      # The checkboxes still post under `tag_ids[]`; `merge_tag_params/2`
      # rewrites that into `add_tag_ids`/`remove_tag_ids` at submit time, so the
      # wire name the browser posts and the argument the changeset takes are
      # deliberately not the same thing (#638).
      |> assign(:name, assigns.form[:tag_ids].name <> "[]")
      # Why an empty picker is empty, which is not one question but two, and the
      # difference is what the editor should do next (#524). `pickable` and
      # `sections` are narrowed independently — every tag in the org can sit in
      # groups scoped to *other* content types, with none of them on this record,
      # and then there are tags but nothing to show. The old guard keyed the
      # whole body on `pickable`, so that case rendered a legend, a filter box
      # and nothing else — no explanation, and no way to tell it from a bug.
      |> assign(
        :empty_reason,
        cond do
          assigns.tag_index.pickable? == false and not filtering? -> :no_tags
          sections == [] and filtering? -> :no_match
          sections == [] -> :none_apply
          true -> nil
        end
      )

    ~H"""
    <fieldset id="tag-picker" phx-hook="TagFilter" data-tag-filter>
      <legend class="mb-1 block text-sm font-medium text-base-content">{gettext("Tags")}</legend>
      <input
        :for={id <- if(@locked, do: Enum.sort(@selected), else: [])}
        type="hidden"
        name={@name}
        value={id}
      />
      <p :if={@empty_reason == :no_tags} class="text-xs text-base-content/70">
        {if @can_create?,
          do: gettext("No tags yet. Type a name below to add one."),
          else: gettext("No tags yet.")}
      </p>
      <%!-- Says only what is observable. `tag_sections/5` drops an *applicable*
            group that happens to be empty exactly as it drops a non-applicable
            one, so "every group is scoped to other types" would be wrong about
            as often as it was right — and would send the editor hunting for a
            scope to widen when the fix is a tag to create. The link goes where
            both fixes live; same shape as the media picker's empty state. --%>
      <p :if={@empty_reason == :none_apply} class="text-xs text-base-content/70">
        {gettext("No tags are available on this content type — set them up under")} <.link
          navigate={~p"/editor/taxonomy"}
          class="underline"
        >{gettext("taxonomy")}</.link>.
        <span :if={@can_create?}>{gettext("Or type a name below to add one.")}</span>
      </p>

      <div :if={@sections != [] or @filtering? or @can_create?} class="space-y-2">
        <%!-- Unnamed so it never serializes into the changeset, and wrapped in
              phx-update="ignore" so a re-render can't clobber what's typed.
              The TagFilter hook stops form propagation and pushes `filter_tags`
              (#1149) — the vocabulary is capped at mount, so the box has to
              round-trip to search beyond the window. --%>
        <div phx-update="ignore" id="tag-picker-filter">
          <input
            type="search"
            data-tag-filter-input
            placeholder={
              if @can_create?, do: gettext("Find or add a tag…"), else: gettext("Filter tags…")
            }
            aria-label={gettext("Filter tags")}
            autocomplete="off"
            class="field-input w-full"
          />
        </div>

        <p :if={@tags_capped? and not @filtering?} class="text-xs text-base-content/70">
          {gettext(
            "Showing the first %{limit} tags. Filter to find others.",
            limit: @tag_limit
          )}
        </p>

        <%!-- `open` comes from a set judged once per section, never from the
              live tick count — see `refresh_tag_index/1`. While filtering, every
              section that still has tags is force-opened so hits are visible;
              clearing the query restores `@open_sections` (plus any section
              that gained a tick while open — see `filter_tags`). --%>
        <%!-- The id is load-bearing, not a handle: without one morphdom pairs
              these positionally, so a section appearing mid-list (a group that
              was empty at mount gaining an attached tag) shifts every section
              below it onto its neighbour's node — carrying that node's `open`,
              its `data-server-open` baseline and its filter-hook bookkeeping
              onto the wrong group. --%>
        <details
          :for={section <- @sections}
          id={tag_section_id(section.key)}
          data-tag-section
          open={@filtering? or MapSet.member?(@open_sections, section.key)}
          class="rounded border border-base-content/15"
        >
          <summary class="cursor-pointer px-2 py-1.5 text-sm font-medium">
            {section.label}
            <span class="font-normal text-base-content/70">
              ({gettext("%{selected} of %{total}",
                selected: section.selected_count,
                total: length(section.tags)
              )})
            </span>
          </summary>
          <p :if={section.note} class="px-2 pb-1 text-xs text-base-content/70">{section.note}</p>
          <div class="flex flex-wrap gap-2 p-2 pt-1">
            <label
              :for={tag <- section.tags}
              data-tag-item={tag.filter}
              class="inline-flex cursor-pointer items-center gap-1.5 rounded border border-base-content/20 px-2 py-1 text-sm hover:bg-base-200"
            >
              <input
                type="checkbox"
                name={@name}
                value={tag.id}
                checked={MapSet.member?(@selected, tag.id)}
                disabled={@locked}
                class="size-4 rounded border border-base-content/30 accent-primary disabled:opacity-60"
              />
              {tag.name}
            </label>
          </div>
        </details>

        <p
          :if={@empty_reason == :no_match and not @offer_create?}
          class="text-xs text-base-content/70"
        >
          {gettext("No tags match that filter.")}
        </p>

        <%!-- Inline create (#1805). Enter in the filter box does the same
              (the TagFilter hook). Only the tag is created here; it is ticked
              like any other, and reaches the entry on Save. --%>
        <button
          :if={@offer_create?}
          type="button"
          id="tag-picker-create"
          phx-click="create_tag"
          phx-value-name={@tag_query}
          class="btn btn-ghost btn-sm"
        >
          <.icon name="hero-plus" class="size-4" />
          {gettext("Create tag “%{name}”", name: @tag_query)}
        </button>
      </div>
    </fieldset>
    """
  end

  defp offer_create?(%{can_create?: false}, _sections, _filtering?), do: false
  defp offer_create?(%{locked: true}, _sections, _filtering?), do: false

  defp offer_create?(assigns, sections, filtering?),
    do: filtering? and not exact_tag?(sections, assigns.tag_query)

  defp exact_tag?(sections, query) do
    wanted = query |> String.trim() |> String.downcase()
    Enum.any?(sections, fn section -> Enum.any?(section.tags, &(&1.filter == wanted)) end)
  end

  @doc """
  Where this document sits in the content tree (#1597, D21).

  A plain select with its own `phx-change`, never a field on the editor's form:
  `parent_id` is not in `default_accept`, because a move is its own action
  (`:move`). So choosing here **writes immediately** rather than waiting for
  Save — which is why the hint says so, and why the options are only ever ones
  the write would accept (`KilnCMS.CMS.ContentTree.candidate_parents/3` does the
  same arithmetic the validation does).

  Hidden entirely for an unsaved draft: there is no record to move yet.
  """
  attr :options, :list, required: true
  attr :current_id, :string, default: nil
  # Ancestors, root first — where the document sits now.
  attr :path, :list, default: []
  attr :persisted?, :boolean, default: true

  def parent_field(assigns) do
    {under_trash, options} = Enum.split_with(assigns.options, &Map.get(&1, :under_trash?, false))

    assigns =
      assigns
      |> assign(:tree_options, options)
      |> assign(:under_trash, under_trash)
      # The direct parent is in the trash or unreadable (#3378): no option is
      # it, and without this one the select would show "No parent" — the
      # opposite of where the document sits.
      |> assign(
        :unavailable?,
        not is_nil(assigns.current_id) and match?(%{id: nil}, List.last(assigns.path))
      )

    ~H"""
    <div :if={@persisted?} id="parent-field" class="space-y-2">
      <label for="parent-select" class="field-label">{gettext("Parent")}</label>

      <select
        id="parent-select"
        name="parent_id"
        phx-change="move_parent"
        data-writes-at-once
        class="field-select py-1"
      >
        <option value="" selected={is_nil(@current_id)}>
          {gettext("— No parent (top level) —")}
        </option>
        <option :if={@unavailable?} value={@current_id} disabled selected>
          {gettext("Parent unavailable")}
        </option>
        <option
          :for={option <- @tree_options}
          value={option.id}
          selected={@current_id == option.id}
        >
          {String.duplicate("— ", option.depth - 1)}{option.title}
        </option>
        <optgroup :if={@under_trash != []} label={gettext("Parent in the trash")}>
          <option
            :for={option <- @under_trash}
            value={option.id}
            selected={@current_id == option.id}
          >
            {String.duplicate("— ", option.depth - 1)}{option.title}
          </option>
        </optgroup>
      </select>

      <p :if={@path != []} class="text-xs text-base-content/70">
        {gettext("In:")} {Enum.map_join(@path, " / ", &crumb/1)}
      </p>

      <p class="text-xs text-base-content/70">
        {gettext("Moving a document saves straight away, without waiting for Save.")}
      </p>
    </div>
    """
  end

  # A breadcrumb segment. `id: nil` is the neutral one `ContentTree.ancestors/3`
  # puts where an ancestor is in the trash or not readable (#3378): it says
  # there is more above without naming it.
  defp crumb(%{id: nil}), do: gettext("Parent unavailable")
  defp crumb(%{title: title}), do: title

  # The Category select, plus "New category" (#1805): a small inline name field
  # that creates the category and selects it. Plain inputs with their own
  # `phx-change`/`phx-click`, never a nested `<form>` — this renders inside the
  # editor's form (see `InspectorSettingsComponent`). The name field is named
  # outside `form[...]`, so it never reaches the changeset.
  attr :form, :any, required: true
  attr :categories, :list, required: true
  attr :can_create?, :boolean, default: false
  # `nil` while the inline field is closed; the typed name while it is open.
  attr :draft, :string, default: nil
  attr :error, :string, default: nil
  # A category the type shares across locales, on a translation (#1327,
  # #1860): shown, not editable. A select has no `readonly`, so it is disabled
  # and a hidden input carries the stored value, which re-sends it unchanged.
  attr :locked, :boolean, default: false

  def category_field(assigns) do
    ~H"""
    <div id="category-field" class="space-y-2">
      <input
        :if={@locked}
        type="hidden"
        name={@form[:category_id].name}
        value={@form[:category_id].value}
      />
      <.input
        field={@form[:category_id]}
        type="select"
        label={gettext("Category")}
        prompt={gettext("— None —")}
        options={Enum.map(@categories, &{&1.name, &1.id})}
        disabled={@locked}
      />

      <button
        :if={@can_create? and is_nil(@draft) and not @locked}
        type="button"
        id="category-new"
        phx-click="category_new_open"
        class="btn btn-ghost btn-sm"
      >
        <.icon name="hero-plus" class="size-4" />
        {gettext("New category")}
      </button>

      <div
        :if={@can_create? and is_binary(@draft)}
        id="category-new-field"
        phx-hook="InlineCreate"
        class="space-y-1"
      >
        <label for="category-new-name" class="block text-xs font-medium text-base-content/80">
          {gettext("New category name")}
        </label>
        <div class="flex items-center gap-2">
          <input
            type="text"
            id="category-new-name"
            name="new_category_name"
            value={@draft}
            phx-change="category_new_draft"
            phx-mounted={JS.focus()}
            data-inline-create-input
            autocomplete="off"
            aria-invalid={@error && "true"}
            aria-describedby={@error && "category-new-error"}
            class="field-input min-w-0 flex-1"
          />
          <button
            type="button"
            id="category-new-add"
            phx-click="create_category"
            class="btn btn-primary btn-sm"
          >
            {gettext("Add")}
          </button>
          <button
            type="button"
            id="category-new-cancel"
            phx-click="category_new_cancel"
            data-inline-create-cancel
            class="btn btn-ghost btn-sm"
          >
            {gettext("Cancel")}
          </button>
        </div>
        <p :if={@error} id="category-new-error" class="text-xs text-error">{@error}</p>
      </div>
    </div>
    """
  end

  defp tag_section_id({:group, id}), do: "tag-section-group-#{id}"
  defp tag_section_id(key) when is_atom(key), do: "tag-section-#{key}"
  # Featured-image chooser (#154): a thumbnail of the current selection plus a
  # button that opens the searchable media picker, replacing a <select> that
  # loaded every asset. The id is carried in a hidden input so it still submits.
  # One input for an admin-defined custom field (KilnCMS.CMS.FieldDefinition).
  # Inputs are named into the content form's `custom_fields` map
  # (`form[custom_fields][<name>]`); the write change coerces/validates them.
  attr :definition, :map, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :errors, :list, default: []
  attr :options, :list, default: []
  # What an empty `:fallback` field inherits (#1327), on the inputs that can
  # show it: the scalar `<input>` and the plain textarea.
  attr :placeholder, :string, default: nil
  # How a slider in a row or an item names its cell (`group_cell_input/1`).
  attr :slider_target, :map, default: nil

  # Set on a cell in a row or an item, whose `definition` is named after its
  # place on the page: the sub-field's own definition, which a field type's
  # callbacks are handed, and the address its client hook names it by.
  attr :cell, :map, default: nil

  # A gallery media field (`multiple: true`): the picked images as an ordered
  # strip of thumbnails, each carried by a hidden `name[]` input so the order on
  # screen is the order submitted. Images are added through the library drawer's
  # multi-select (`open_field_gallery_picker`), and moved or removed with the
  # buttons on each tile — all server-side edits of the form params, so the
  # strip never holds state the form doesn't.
  #
  # The leading blank `name[]` input is what makes an emptied gallery submit at
  # all: with no tiles there'd be no input, the key would be absent, and an
  # absent key keeps its stored value. `ApplyCustomFields` drops the blank.
  def custom_field_input(%{definition: %{field_type: :media, multiple: true}} = assigns) do
    items = gallery_items(assigns.value, assigns.options)

    assigns =
      assigns
      |> assign(:items, items)
      |> assign(:last, length(items) - 1)

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <span id={"#{cf_id(@definition)}-label"} class="text-sm font-medium">
          {@definition.label}
        </span>
        <span :if={@items != []} class="text-xs text-base-content/70">
          {ngettext("%{count} image", "%{count} images", length(@items))}
        </span>
      </div>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <ol
        :if={@items != []}
        id={"#{cf_id(@definition)}-items"}
        class="grid grid-cols-3 gap-2 sm:grid-cols-4 lg:grid-cols-6"
      >
        <li
          :for={{item, index} <- Enum.with_index(@items)}
          id={"cf-gallery-#{@definition.name}-#{item.id}"}
          class="group relative aspect-square overflow-hidden rounded-md border border-base-content/10 bg-base-200"
        >
          <input type="hidden" name={"#{@name}[]"} value={item.id} />
          <img
            :if={item.url}
            src={item.url}
            alt={item.alt || ""}
            loading="lazy"
            class="size-full object-cover transition-transform duration-200 group-hover:scale-[1.03]"
          />
          <span
            :if={!item.url}
            class="flex size-full items-center justify-center text-base-content/70"
          >
            <.icon name="hero-photo" class="size-6" />
          </span>
          <span class="absolute left-1 top-1 flex size-5 items-center justify-center rounded-full bg-base-100/90 text-[10px] font-semibold tabular-nums text-base-content shadow-sm">
            {index + 1}
          </span>
          <div class="absolute inset-x-0 bottom-0 flex items-center justify-between gap-0.5 bg-gradient-to-t from-black/60 to-transparent p-1 opacity-0 transition-opacity duration-150 group-hover:opacity-100 group-focus-within:opacity-100 pointer-coarse:opacity-100">
            <div class="flex gap-0.5">
              <button
                type="button"
                phx-click="field_gallery_move"
                phx-value-field={@definition.name}
                phx-value-id={item.id}
                phx-value-dir="up"
                disabled={index == 0}
                aria-label={gettext("Move image %{position} earlier", position: index + 1)}
                class="rounded p-0.5 text-white hover:bg-white/20 disabled:opacity-30"
              >
                <.icon name="hero-chevron-left" class="size-4" />
              </button>
              <button
                type="button"
                phx-click="field_gallery_move"
                phx-value-field={@definition.name}
                phx-value-id={item.id}
                phx-value-dir="down"
                disabled={index == @last}
                aria-label={gettext("Move image %{position} later", position: index + 1)}
                class="rounded p-0.5 text-white hover:bg-white/20 disabled:opacity-30"
              >
                <.icon name="hero-chevron-right" class="size-4" />
              </button>
            </div>
            <button
              type="button"
              phx-click="field_gallery_remove"
              phx-value-field={@definition.name}
              phx-value-id={item.id}
              aria-label={gettext("Remove image %{position}", position: index + 1)}
              class="rounded p-0.5 text-white hover:bg-error/80"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
        </li>
      </ol>
      <p :if={@items == []} class="text-sm text-base-content/70">
        {gettext("No images yet.")}
      </p>
      <button
        type="button"
        id={"#{cf_id(@definition)}-add"}
        phx-click="open_field_gallery_picker"
        phx-value-field={@definition.name}
        class="btn btn-sm btn-default mt-2"
      >
        <.icon name="hero-plus" class="size-4" />
        {gettext("Add images")}
      </button>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A single media field (#2054): a thumbnail of the current pick, and the
  # library drawer to change it — the featured image's shape, replacing a
  # `<select>` of filenames that listed only the editor's recent window. The id
  # rides in a hidden input, so the form posts what it always posted; picking
  # and removing are server-side edits of the form params
  # (`open_field_media_picker`, `clear_field_media`).
  #
  # Rendered from the stored snapshot, so an item older than the drawer's
  # window still shows; a raw id (a failed validate's params) borrows its url
  # from the window. A list (stored while the field was a gallery) shows its
  # first item — what saving it keeps.
  def custom_field_input(%{definition: %{field_type: :media}} = assigns) do
    assigns =
      assign(assigns, :item, assigns.value |> gallery_items(assigns.options) |> List.first())

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <span id={"#{cf_id(@definition)}-label"} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </span>
      <input type="hidden" name={@name} value={(@item && @item.id) || ""} />
      <div class="flex flex-wrap items-center gap-3">
        <span class="flex size-16 shrink-0 items-center justify-center overflow-hidden rounded-md border border-base-content/10 bg-base-200 text-base-content/70">
          <img
            :if={@item && @item.url}
            src={@item.url}
            alt={@item.alt || ""}
            loading="lazy"
            class="size-full object-cover"
          />
          <.icon :if={!(@item && @item.url)} name="hero-photo" class="size-6" />
        </span>
        <span :if={!@item} class="text-sm text-base-content/70">{gettext("None selected")}</span>
        <button
          type="button"
          id={"#{cf_id(@definition)}-choose"}
          phx-click="open_field_media_picker"
          phx-value-field={@definition.name}
          class="btn btn-sm btn-default"
        >
          {if @item, do: gettext("Replace"), else: gettext("Choose from library")}
        </button>
        <button
          :if={@item}
          type="button"
          id={"#{cf_id(@definition)}-remove"}
          phx-click="clear_field_media"
          phx-value-field={@definition.name}
          class="text-sm text-base-content/70 hover:text-error"
        >
          {gettext("Remove")}
        </button>
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  def custom_field_input(%{definition: %{field_type: :boolean}} = assigns) do
    assigns = assign(assigns, :checked, assigns.value in [true, "true", "1", "on"])

    ~H"""
    <div>
      <label class="flex items-center gap-2 text-sm">
        <%!-- hidden "false" first so an unchecked box still submits a value (last wins) --%>
        <input type="hidden" name={@name} value="false" />
        <input
          type="checkbox"
          name={@name}
          value="true"
          checked={@checked}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && cf_errors_id(@definition)}
        />
        <span class="font-medium">{@definition.label}</span>
        <span :if={@definition.help_text} class="text-base-content/70">— {@definition.help_text}</span>
      </label>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A scalar list (`multiple` on a `:string` — symptoms, synonyms — or on a
  # typed scalar: numbers, dates, times, links, addresses, phone numbers,
  # colours, slugs; #2289): one input per item, each editable in place,
  # removable and dragged by its handle, plus an "add" box (`TermPicker`).
  # Each item's input is the one the single field of that type renders
  # (`input_kind/1`: a date picker for a date, `step="any"` for a float),
  # less `required` — the list's bounds are `min_items`/`max_items`.
  #
  # Text-like boxes (phrases, numbers, links, addresses, phone numbers,
  # slugs) add on Enter and split a pasted block into one item per line
  # (lines mode). A date, date-time, time or colour box holds one value and
  # adds it on Enter or its Add button (`data-split="none"`), never on input
  # or change: a picker fires those while the value is half chosen.
  #
  # No vocabulary and no suggestions — a multiple `:select` keeps its tag
  # picker below. A plugin type that takes lists (#2680) renders here too, each
  # item input of its `input_type/0` with its `input_attrs/1`, and without its
  # `input_hook/1`: a hook is written for the type's single input. The inputs
  # post `name[]` in screen order behind the same blank sentinel as the tag
  # picker. An item emptied in place keeps its row
  # while the form holds it (`list_items/1`) — dropping it on the next patch
  # would take the input out from under the author retyping it — and is
  # dropped on save.
  def custom_field_input(%{definition: %{field_type: type, multiple: true}} = assigns)
      when type in @list_input_types do
    items = list_items(assigns.value)
    {input_type, extra} = input_kind(assigns.definition)
    item_attrs = Map.drop(extra, [:placeholder, :required])

    assigns =
      assigns
      |> assign(:items, items)
      |> assign(:full?, full?(assigns.definition, length(items)))
      |> assign(:input_type, input_type)
      |> assign(:item_attrs, item_attrs)
      |> assign(:whole?, type in @whole_value_types or input_type in @whole_value_inputs)
      |> assign(:entry_placeholder, Map.get(extra, :placeholder))

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <span id={"#{cf_id(@definition)}-label"} class="text-sm font-medium">
          {@definition.label}
        </span>
        <span :if={@items != []} class="text-xs tabular-nums text-base-content/70">
          {ngettext("%{count} item", "%{count} items", length(@items))}
        </span>
      </div>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <ol
        :if={@items != []}
        id={"#{cf_id(@definition)}-items"}
        phx-hook="Sortable"
        data-sort-event="list_item_reorder"
        data-sort-field={@definition.name}
        class="mb-1.5 space-y-1"
      >
        <li
          :for={{item, index} <- Enum.with_index(@items)}
          id={"cf-item-#{@definition.name}-#{index}"}
          data-sort-id={index}
          class="group flex items-center gap-1"
        >
          <span
            data-drag-handle
            title={gettext("Drag to reorder")}
            class="cursor-grab rounded p-1 text-base-content/70 transition-colors group-hover:text-base-content active:cursor-grabbing"
          >
            <.icon name="hero-bars-2" class="size-3.5" />
          </span>
          <.number_unit
            definition={@definition}
            side="prefix"
            id={"#{cf_id(@definition)}-#{index}-prefix"}
          />
          <input
            type={@input_type}
            id={"#{cf_id(@definition)}-#{index}"}
            name={"#{@name}[]"}
            value={item}
            aria-label={
              gettext("%{field}, item %{position}", field: @definition.label, position: index + 1)
            }
            class="field-input min-w-0 flex-1 py-1 text-sm"
            {@item_attrs}
          />
          <.number_unit
            definition={@definition}
            side="suffix"
            id={"#{cf_id(@definition)}-#{index}-suffix"}
          />
          <button
            type="button"
            phx-click="list_item_remove"
            phx-value-field={@definition.name}
            phx-value-index={index}
            aria-label={gettext("Remove item %{position}", position: index + 1)}
            class="rounded p-1 text-base-content/70 transition hover:bg-error/10 hover:text-error"
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </li>
      </ol>
      <div :if={!@full?} class="flex items-center gap-1">
        <span class="p-1 text-base-content/70"><.icon name="hero-plus" class="size-3.5" /></span>
        <input
          type={@input_type}
          id={"#{cf_id(@definition)}-entry"}
          phx-hook="TermPicker"
          data-field={@definition.name}
          data-count={length(@items)}
          data-split={if @whole?, do: "none", else: "lines"}
          autocomplete="off"
          enterkeyhint="enter"
          placeholder={@entry_placeholder || gettext("Add an item…")}
          aria-label={gettext("Add an item to %{field}", field: @definition.label)}
          class="field-input min-w-0 flex-1 border-dashed py-1 text-sm"
          {@item_attrs}
        />
        <button
          :if={@whole?}
          type="button"
          id={"#{cf_id(@definition)}-add"}
          data-list-add
          aria-label={gettext("Add to %{field}", field: @definition.label)}
          class="btn btn-ghost btn-sm shrink-0"
        >
          {gettext("Add")}
        </button>
      </div>
      <p class="mt-1 text-xs text-base-content/70">
        <span :if={@definition.help_text}>{@definition.help_text}</span>
        <span :if={!@full? and !@whole?}>
          {gettext("Press Enter to add. Paste several lines to add one item per line.")}
        </span>
        <span :if={!@full? and @whole?}>
          {gettext("Press Enter to add.")}
        </span>
        <span :if={@full?}>
          {ngettext(
            "At the limit of %{count} item.",
            "At the limit of %{count} items.",
            @definition.max_items
          )}
        </span>
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A multiple select (several terms) renders as its widget says (#2284):
  # tags, the default, or a box per option. A field listing more options than
  # `FieldWidgets.option_cap/0` keeps the tags whatever is stored.
  def custom_field_input(%{definition: %{field_type: :select, multiple: true}} = assigns) do
    case FieldWidgets.effective(assigns.definition) do
      "checkboxes" -> select_checkboxes_input(assigns)
      _tags -> select_tags_input(assigns)
    end
  end

  # A single select likewise: the dropdown, the default, or one radio per
  # option, drawn as a list (`radios`) or a segmented row (`buttons`).
  def custom_field_input(%{definition: %{field_type: :select}} = assigns) do
    case FieldWidgets.effective(assigns.definition) do
      widget when widget in ["radios", "buttons"] ->
        select_choice_input(assign(assigns, :widget, widget))

      _dropdown ->
        select_dropdown_input(assigns)
    end
  end

  # Several console accounts (#2681, `KilnCMS.CMS.PeopleLists`): one row per
  # person, in order, each posting its id as `name[]` behind the blank
  # sentinel, with the shared drag handle and × (`list_item_reorder`,
  # `list_item_remove`). Picking someone in the "Add a person" select posts
  # their id as one more `name[]`, so the form's own change adds them; its id
  # carries the count, so the re-rendered select is a new element and starts
  # blank again. Someone no longer on the site is kept, shown as
  # "Unavailable", until the writer removes them.
  def custom_field_input(%{definition: %{field_type: :user, multiple: true}} = assigns) do
    ids = KilnCMS.CMS.PeopleLists.ids(assigns.value)

    assigns =
      assigns
      |> assign(:people, Enum.map(ids, &{&1, KilnCMS.CMS.PeopleLists.label(&1, assigns.options)}))
      |> assign(:addable, Enum.reject(assigns.options, fn {_label, id} -> id in ids end))
      |> assign(:full?, full?(assigns.definition, length(ids)))

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <span id={"#{cf_id(@definition)}-label"} class="flex items-center gap-1.5 text-sm font-medium">
          {@definition.label}
          <span
            title={gettext("Only editors and admins see this")}
            class="inline-flex items-center gap-1 text-xs font-normal text-base-content/70"
          >
            <.icon name="hero-lock-closed" class="size-3" />{gettext("private")}
          </span>
        </span>
        <span :if={@people != []} class="text-xs tabular-nums text-base-content/70">
          {ngettext("%{count} person", "%{count} people", length(@people))}
        </span>
      </div>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <ol
        :if={@people != []}
        id={"#{cf_id(@definition)}-items"}
        phx-hook="Sortable"
        data-sort-event="list_item_reorder"
        data-sort-field={@definition.name}
        class="mb-1.5 space-y-1"
      >
        <li
          :for={{{id, label}, index} <- Enum.with_index(@people)}
          id={"cf-item-#{@definition.name}-#{index}"}
          data-sort-id={index}
          class="group flex items-center gap-1 rounded-md px-1 py-0.5 transition-colors hover:bg-base-200/60"
        >
          <span data-drag-handle title={gettext("Drag to reorder")} class={people_handle_class()}>
            <.icon name="hero-bars-2" class="size-3.5" />
          </span>
          <input type="hidden" name={"#{@name}[]"} value={id} />
          <%!-- contrast-ok: a decorative person glyph beside the name --%>
          <.icon name="hero-user-circle" class="size-4 shrink-0 text-base-content/50" />
          <span
            class={[
              "min-w-0 flex-1 truncate text-sm",
              label == KilnCMS.CMS.PeopleLists.unavailable() && "italic text-base-content/70"
            ]}
            title={
              label == KilnCMS.CMS.PeopleLists.unavailable() &&
                gettext("No longer on this site. Remove them, or leave them here.")
            }
          >
            {label}
          </span>
          <button
            type="button"
            phx-click="list_item_remove"
            phx-value-field={@definition.name}
            phx-value-index={index}
            aria-label={gettext("Remove %{person}", person: label)}
            class={people_remove_class()}
          >
            <.icon name="hero-x-mark" class="size-4" />
          </button>
        </li>
      </ol>
      <div :if={!@full? and @addable != []} class="flex items-center gap-1">
        <%!-- contrast-ok: a decorative plus glyph before the select --%>
        <span class="p-1 text-base-content/30"><.icon name="hero-plus" class="size-3.5" /></span>
        <select
          id={"#{cf_id(@definition)}-add-#{length(@people)}"}
          name={"#{@name}[]"}
          aria-label={gettext("Add a person to %{field}", field: @definition.label)}
          class="field-select min-w-0 flex-1 border-dashed py-1 text-sm"
        >
          <option value="">{gettext("Add a person…")}</option>
          <option :for={{label, id} <- @addable} value={id}>{label}</option>
        </select>
      </div>
      <p class="mt-1 text-xs text-base-content/70">
        <span :if={@definition.help_text}>{@definition.help_text}</span>
        <span :if={@full?}>
          {ngettext(
            "At the limit of %{count} item.",
            "At the limit of %{count} items.",
            @definition.max_items
          )}
        </span>
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A console account (#2044): one of the site's people, by id. The field is
  # always private, which the label says, so a writer knows the choice stays
  # in the console. An id that is no longer on the roster (someone who left
  # the site) is still shown, as itself, so saving without touching the
  # field is what tells the writer.
  def custom_field_input(%{definition: %{field_type: :user}} = assigns) do
    assigns =
      assign(
        assigns,
        :stray,
        is_binary(assigns.value) and assigns.value != "" and
          not Enum.any?(assigns.options, fn {_label, id} -> id == assigns.value end)
      )

    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 flex items-center gap-1.5 text-sm font-medium">
        {@definition.label}
        <span
          title={gettext("Only editors and admins see this")}
          class="inline-flex items-center gap-1 text-xs font-normal text-base-content/70"
        >
          <.icon name="hero-lock-closed" class="size-3" />{gettext("private")}
        </span>
      </label>
      <select
        id={cf_id(@definition)}
        name={@name}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-select"
      >
        <option value="">{gettext("— None —")}</option>
        <option :if={@stray} value={@value} selected>{@value}</option>
        <option :for={{label, id} <- @options} value={id} selected={to_string(@value) == id}>
          {label}
        </option>
      </select>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A rich `:text` field (the default `format`): the TipTap field editor over
  # a hidden input holding the HTML (`RichTextField` hook, `mountField` in
  # rich_text.js). The editor and its toolbar are the hook's, behind
  # `phx-update="ignore"`; the hidden input stays outside it, so a patch from
  # the server (a restore, a lock) still reaches it and the hook follows.
  #
  # A value that is JSON data (a list stored as text, awaiting
  # `mix kiln.fields.convert`) keeps the plain textarea — TipTap would wrap it
  # in a paragraph — as does a `:plain` field, and one of a format this
  # release does not know (#3890), whose markup is shown as text.
  def custom_field_input(%{definition: %{field_type: :text} = definition} = assigns) do
    cond do
      not FieldDefinition.rich_text?(definition) -> bare_text_input(assigns)
      KilnCMS.CMS.TextFormat.json_data?(assigns.value) -> plain_text_input(assigns)
      true -> rich_text_input(assigns)
    end
  end

  # A `:group` field (structured rows): its sub-fields' own inputs, one set
  # for a single group and one per row for a repeating one. The wire shape —
  # rows keyed by position, the blank `_` / `_row` markers — is
  # `KilnCMSWeb.ContentEditor.GroupRows`'s, which folds it back into the list
  # `ApplyCustomFields` coerces. Add, remove and move are server-side edits of
  # the form params (`group_row_*`), as a gallery's are, so the rows never
  # hold state the form doesn't; dragging a row by its handle sends the same
  # reorder through the shared `Sortable` hook.
  #
  # `value` must be what was posted while the form holds it — not the cleaned
  # value, which drops a blank row the moment it is added.
  def custom_field_input(%{definition: %{field_type: :group}} = assigns) do
    definition = assigns.definition

    assigns =
      assigns
      |> assign(:subs, FieldDefinition.group_fields(definition))
      |> assign(:problems, GroupRows.errors(assigns.errors, definition.name))

    if definition.multiple,
      do: group_rows_input(assign(assigns, :rows, GroupRows.rows(assigns.value))),
      else: group_input(assign(assigns, :row, GroupRows.row(assigns.value)))
  end

  # A `:key_value` field (#2278): one `key=value` per line. The stored pairs
  # are shown as lines; after a failed save, the text that was posted.
  def custom_field_input(%{definition: %{field_type: :key_value}} = assigns) do
    assigns = assign(assigns, :kv_text, key_value_text(assigns.value))

    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <textarea
        id={cf_id(@definition)}
        name={@name}
        rows="5"
        spellcheck="false"
        placeholder={@placeholder || gettext("key=value, one per line")}
        required={@definition.required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-input font-mono text-xs"
      >{@kv_text}</textarea>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A `:color` field restricted to a palette (#2434): one swatch per allowed
  # color, as radios (the server refuses anything else regardless). A
  # not-required field also offers "None", so a value can be cleared. A color
  # the palette no longer holds (stored before it narrowed) is shown as the
  # current value and kept until changed.
  def custom_field_input(%{definition: %{field_type: :color, multiple: multiple}} = assigns)
      when multiple != true do
    case KilnCMS.CMS.FieldTypes.Color.palette(assigns.definition) do
      [] ->
        default_custom_field_input(assigns)

      palette ->
        current = current_color(assigns.value)
        stale = if current != "" and current not in palette, do: current

        assigns =
          assigns
          |> assign(:palette, palette)
          |> assign(:current, current)
          |> assign(:stale, stale)

        ~H"""
        <fieldset
          id={cf_id(@definition)}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && cf_errors_id(@definition)}
        >
          <legend class="mb-1 block text-sm font-medium">{@definition.label}</legend>
          <div class="flex flex-wrap items-center gap-2">
            <label
              :if={not @definition.required}
              class="inline-flex cursor-pointer items-center gap-1 rounded-full border border-base-content/20 px-2 py-1 text-xs has-[:checked]:border-primary has-[:checked]:ring-2 has-[:checked]:ring-primary/40"
            >
              <input
                type="radio"
                name={@name}
                value=""
                checked={@current == ""}
                class="sr-only"
              />
              {gettext("None")}
            </label>
            <label
              :for={color <- Enum.reject([@stale | @palette], &is_nil/1)}
              class="cursor-pointer"
              title={color}
            >
              <input
                type="radio"
                name={@name}
                value={color}
                checked={@current == color}
                required={@definition.required}
                class="peer sr-only"
              />
              <span
                class="block size-8 rounded-full border border-base-content/20 transition peer-checked:ring-2 peer-checked:ring-primary peer-checked:ring-offset-2 peer-focus-visible:ring-2 peer-focus-visible:ring-primary"
                style={"background-color: #{color}"}
              >
                <span class="sr-only">{color}</span>
              </span>
            </label>
          </div>
          <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
            {@definition.help_text}
          </p>
          <.custom_field_errors_list definition={@definition} errors={@errors} />
        </fieldset>
        """
    end
  end

  # A `:json` field (#2278): a monospace textarea, with the stored structure
  # pretty-printed. After a failed save the value is what was posted, so the
  # editor sees their own text (and the parse error beside it), not a
  # normalised copy.
  def custom_field_input(%{definition: %{field_type: :json}} = assigns) do
    assigns = assign(assigns, :json_text, json_text(assigns.value))

    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <textarea
        id={cf_id(@definition)}
        name={@name}
        rows="8"
        spellcheck="false"
        placeholder={@placeholder}
        required={@definition.required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-input font-mono text-xs"
      >{@json_text}</textarea>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # Business hours: a row per day, with the day and what its times amount to
  # ("Closed", "Closes the next day") before them, rather than a grid of
  # time inputs. Monday's times can be copied, and a day cleared, in one step.
  # The first break has its inputs from the start; a second and a third are
  # added to the day that needs them.
  # The columns follow the width the field has, which a row of a group and the
  # record's own panel do not share.
  def custom_field_input(%{definition: %{field_type: :business_hours}} = assigns) do
    parts = Map.new(field_type_parts(assigns, assigns.value), &{&1.key, &1})

    assigns =
      assigns
      |> assign(:parts, parts)
      |> assign(:summary, BusinessHours.Summary.line(assigns.value))
      |> assign(
        :days,
        for(
          day <- BusinessHours.days(),
          do: hours_day(day, assigns.value, parts, assigns.name, assigns.definition)
        )
      )
      |> assign(
        :target,
        assigns[:slider_target] || %{"phx-value-field" => assigns.definition.name}
      )

    ~H"""
    <fieldset
      id={cf_id(@definition)}
      aria-required={@definition.required && "true"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
      class={["@container min-w-0", @cell && "sm:col-span-2"]}
    >
      <legend class="mb-1 block text-sm font-medium">{@definition.label}</legend>
      <p
        :if={@summary}
        id={"#{cf_id(@definition)}-summary"}
        class="mb-1.5 text-sm text-base-content/70"
      >
        {@summary}
      </p>
      <.live_component
        module={HoursOpenNow}
        id={HoursOpenNow.id(cf_id(@definition))}
        value={@value}
      />
      <.live_component
        module={HoursPaste}
        id={HoursPaste.id(cf_id(@definition))}
        value={@value}
        target={Map.new(@target, fn {"phx-value-" <> key, value} -> {key, to_string(value)} end)}
      />
      <div class="divide-y divide-base-content/10 rounded-lg border border-base-content/10">
        <div
          :for={day <- @days}
          id={"#{cf_id(@definition)}-#{day.key}"}
          role="group"
          aria-labelledby={"#{cf_id(@definition)}-#{day.key}-name"}
          class="p-2.5"
        >
          <div class="mb-1 flex min-h-7 items-center gap-2">
            <span id={"#{cf_id(@definition)}-#{day.key}-name"} class="text-sm font-medium">
              {day.name}
            </span>
            <span class={[
              "ml-auto text-xs",
              if(day.state in [:overnight, :incomplete],
                do: "font-medium text-base-content",
                else: "text-base-content/70"
              )
            ]}>
              {hours_state(day.state)}
            </span>
            <button
              :if={day.state != :closed}
              type="button"
              id={"#{cf_id(@definition)}-#{day.key}-clear"}
              phx-click="hours_clear"
              phx-value-day={day.key}
              {@target}
              aria-label={gettext("Clear the times of %{day}", day: day.name)}
              title={gettext("Clear")}
              class="-my-1.5 -mr-1 rounded p-1.5 text-base-content/70 transition-colors hover:bg-base-200 hover:text-error"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <div class="grid grid-cols-2 gap-2 @lg:grid-cols-4">
            <div :for={{part, column} <- day.times}>
              <label
                for={cf_part_id(@definition, part)}
                class="mb-0.5 block text-xs text-base-content/70"
              >
                {column}
              </label>
              <input
                id={cf_part_id(@definition, part)}
                type="time"
                name={"#{@name}[#{part.key}]"}
                value={composite_part_value(@value, part.key)}
                aria-label={part.label}
                aria-invalid={@errors != [] && "true"}
                class="field-input px-2!"
              />
            </div>
          </div>
          <.hours_breaks
            id={"#{cf_id(@definition)}-#{day.key}"}
            name={day.name}
            breaks={day.breaks}
            next={day.next_break}
            target={Map.put(@target, "phx-value-day", day.key)}
            errors={@errors}
          />
        </div>
      </div>
      <div class="mt-2 flex flex-wrap gap-2">
        <button
          :for={{to, text} <- hours_copies()}
          type="button"
          id={"#{cf_id(@definition)}-copy-#{to}"}
          phx-click="hours_copy"
          phx-value-to={to}
          {@target}
          disabled={hd(@days).state == :closed}
          class="btn btn-sm btn-default"
        >
          {text}
        </button>
      </div>
      <.hours_special
        definition={@definition}
        name={@name}
        entries={BusinessHours.special(@value)}
        errors={@errors}
        target={@target}
      />
      <div class="mt-2 space-y-2">
        <div>
          <.hours_special_input
            id={"#{cf_id(@definition)}-time-zone"}
            type="text"
            name={"#{@name}[time_zone]"}
            label={gettext("Time zone")}
            value={composite_part_value(@value, "time_zone")}
            errors={@errors}
            list={hours_time_zones_id()}
            autocomplete="off"
            spellcheck="false"
            aria-describedby={"#{cf_id(@definition)}-time-zone-help"}
          />
          <p
            id={"#{cf_id(@definition)}-time-zone-help"}
            class="mt-1 text-xs text-base-content/70"
          >
            {gettext(
              "The place's own, such as Europe/London. Pick one from the list or type its name. Without it, nobody can be told whether the place is open now."
            )}
          </p>
        </div>
        <.composite_part
          :for={key <- ["by_appointment", "note"]}
          definition={@definition}
          part={@parts[key]}
          name={@name}
          value={@value}
          errors={@errors}
        />
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </fieldset>
    """
  end

  # Everything else is registry-driven. A composite field type
  # (`Kiln.FieldType` declaring `input_parts/1`, e.g. `:geolocation`) renders a
  # labelled input per part; anything else renders a single `<input>`.
  #
  # A type declaring `input_hook/1` (#1918) gets its widget wrapped in the
  # hook's element, so the hook sees every part of a composite field.
  def custom_field_input(assigns), do: default_custom_field_input(assigns)

  # The people list's glyph controls (#2681): icons, not text — each row's
  # name is the text, and the × carries an aria-label.
  defp people_handle_class do
    "cursor-grab rounded p-1 text-base-content/70 transition-colors group-hover:text-base-content active:cursor-grabbing"
  end

  defp people_remove_class do
    "rounded p-1 text-base-content/70 transition hover:bg-error/10 hover:text-error"
  end

  # A day's second and third break, each with its inputs and a way to take it
  # out, and the button that adds one. Shared by a weekday and a special date.
  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "what the day is called"
  attr :breaks, :list, required: true
  attr :next, :integer, required: true, doc: "the number the next break gets, or nil"
  attr :target, :map, required: true
  attr :errors, :list, required: true

  defp hours_breaks(assigns) do
    ~H"""
    <div
      :for={break <- @breaks}
      id={"#{@id}-break-#{break.number}"}
      class="mt-2 grid grid-cols-2 gap-2 @lg:grid-cols-4"
    >
      <div class="col-span-2 flex items-center gap-2 @lg:self-end @lg:pb-1.5">
        <span class="text-xs text-base-content/70">
          {gettext("Break %{number}", number: break.number)}
        </span>
        <button
          type="button"
          id={"#{@id}-break-#{break.number}-remove"}
          phx-click="hours_break_remove"
          phx-value-break={break.number}
          {@target}
          aria-label={gettext("Remove break %{number} of %{day}", number: break.number, day: @name)}
          title={gettext("Remove")}
          class="-my-1.5 rounded p-1.5 text-base-content/70 transition-colors hover:bg-base-200 hover:text-error"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
      <div :for={input <- break.inputs}>
        <label for={input.id} class="mb-0.5 block text-xs text-base-content/70">
          {input.column}
        </label>
        <input
          id={input.id}
          type="time"
          name={input.name}
          value={input.value}
          aria-label={input.label}
          aria-invalid={@errors != [] && "true"}
          class="field-input px-2!"
        />
      </div>
    </div>
    <button
      :if={@next}
      type="button"
      id={"#{@id}-break-add"}
      phx-click="hours_break_add"
      phx-value-break={@next}
      {@target}
      aria-label={gettext("Add a break: %{day}", day: @name)}
      class="btn btn-sm btn-ghost mt-2"
    >
      <.icon name="hero-plus" class="size-4" /> {gettext("Add a break")}
    </button>
    """
  end

  # The dates with hours of their own, under the week. An entry's inputs are
  # named by its place in the list, `…[special][0][date]`, and its times are not
  # drawn while it is closed all day (`CompositeParams` takes them off).
  attr :definition, :map, required: true
  attr :name, :string, required: true
  attr :entries, :list, required: true
  attr :errors, :list, required: true
  attr :target, :map, required: true

  defp hours_special(assigns) do
    assigns =
      assigns
      |> assign(:id, "#{cf_id(assigns.definition)}-special")
      |> assign(:full?, length(assigns.entries) >= BusinessHours.special_max())

    ~H"""
    <div id={@id} role="group" aria-labelledby={"#{@id}-title"} class="mt-4">
      <p id={"#{@id}-title"} class="text-sm font-medium">{gettext("Special dates")}</p>
      <p class="mb-1 text-xs text-base-content/70">
        {gettext(
          "Days with other hours, such as a public holiday or a summer closure. They replace the weekday's hours."
        )}
      </p>
      <div
        :if={@entries != []}
        class="divide-y divide-base-content/10 rounded-lg border border-base-content/10"
      >
        <div
          :for={{entry, index} <- Enum.with_index(@entries)}
          id={"#{@id}-#{index}"}
          role="group"
          aria-labelledby={"#{@id}-#{index}-name"}
          class="space-y-2 p-2.5"
        >
          <div class="flex min-h-7 items-center gap-2">
            <span id={"#{@id}-#{index}-name"} class="text-sm font-medium">
              {gettext("Special date %{position}", position: index + 1)}
            </span>
            <span class="ml-auto text-xs text-base-content/70">
              {hours_state(BusinessHours.special_state(entry))}
            </span>
            <button
              type="button"
              id={"#{@id}-#{index}-remove"}
              phx-click="hours_special_remove"
              phx-value-entry={index}
              {@target}
              aria-label={gettext("Remove special date %{position}", position: index + 1)}
              title={gettext("Remove")}
              class="-my-1.5 -mr-1 rounded p-1.5 text-base-content/70 transition-colors hover:bg-base-200 hover:text-error"
            >
              <.icon name="hero-trash" class="size-4" />
            </button>
          </div>
          <div class="grid grid-cols-1 items-end gap-2 @sm:grid-cols-2">
            <.hours_special_input
              id={"#{@id}-#{index}-date"}
              type="date"
              name={"#{@name}[special][#{index}][date]"}
              label={if is_map_key(entry, "through"), do: gettext("First day"), else: gettext("Date")}
              value={composite_part_value(entry, "date")}
              errors={@errors}
            />
            <%!-- Only a range has it. Not drawn, a save would make it one day. --%>
            <div :if={is_map_key(entry, "through")} class="flex items-end gap-1">
              <div class="min-w-0 grow">
                <.hours_special_input
                  id={"#{@id}-#{index}-through"}
                  type="date"
                  name={"#{@name}[special][#{index}][through]"}
                  label={gettext("Last day")}
                  value={composite_part_value(entry, "through")}
                  errors={@errors}
                />
              </div>
              <button
                type="button"
                id={"#{@id}-#{index}-through-remove"}
                phx-click="hours_through_remove"
                phx-value-entry={index}
                {@target}
                aria-label={
                  gettext("Remove the last day of special date %{position}", position: index + 1)
                }
                title={gettext("Remove")}
                class="mb-1 rounded p-1.5 text-base-content/70 transition-colors hover:bg-base-200 hover:text-error"
              >
                <.icon name="hero-x-mark" class="size-4" />
              </button>
            </div>
            <button
              :if={not is_map_key(entry, "through")}
              type="button"
              id={"#{@id}-#{index}-through-add"}
              phx-click="hours_through_add"
              phx-value-entry={index}
              {@target}
              aria-label={gettext("Add a last day: special date %{position}", position: index + 1)}
              class="btn btn-sm btn-ghost justify-self-start"
            >
              <.icon name="hero-plus" class="size-4" /> {gettext("Add a last day")}
            </button>
            <label class="flex min-h-9 items-center gap-2 text-xs text-base-content/70">
              <input
                id={"#{@id}-#{index}-closed"}
                type="checkbox"
                name={"#{@name}[special][#{index}][closed]"}
                value="true"
                checked={composite_part_checked?(entry, "closed")}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Closed all day")}
            </label>
          </div>
          <div :if={not composite_part_checked?(entry, "closed")}>
            <div class="grid grid-cols-2 gap-2 @lg:grid-cols-4">
              <.hours_special_input
                :for={{part, column} <- hours_columns()}
                id={"#{@id}-#{index}-#{part}"}
                type="time"
                name={"#{@name}[special][#{index}][#{part}]"}
                label={column}
                value={composite_part_value(entry, part)}
                errors={@errors}
              />
            </div>
            <.hours_breaks
              id={"#{@id}-#{index}"}
              name={gettext("Special date %{position}", position: index + 1)}
              breaks={special_breaks(entry, "#{@id}-#{index}", "#{@name}[special][#{index}]")}
              next={next_break(entry, nil)}
              target={Map.put(@target, "phx-value-entry", index)}
              errors={@errors}
            />
          </div>
          <.hours_special_input
            id={"#{@id}-#{index}-note"}
            type="text"
            name={"#{@name}[special][#{index}][note]"}
            label={gettext("Note")}
            value={composite_part_value(entry, "note")}
            errors={@errors}
            maxlength={BusinessHours.note_max()}
          />
        </div>
      </div>
      <button
        type="button"
        id={"#{@id}-add"}
        phx-click="hours_special_add"
        phx-value-entry={length(@entries)}
        {@target}
        disabled={@full?}
        class="btn btn-sm btn-default mt-2"
      >
        <.icon name="hero-plus" class="size-4" /> {gettext("Add a date")}
      </button>
      <p :if={@full?} class="mt-1 text-xs text-base-content/70">
        {gettext("That's the most this field holds: %{max} dates.", max: BusinessHours.special_max())}
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :type, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, required: true
  attr :errors, :list, required: true
  attr :maxlength, :integer, default: nil
  attr :rest, :global, include: ~w(list autocomplete spellcheck)

  defp hours_special_input(assigns) do
    ~H"""
    <div>
      <label for={@id} class="mb-0.5 block text-xs text-base-content/70">{@label}</label>
      <input
        id={@id}
        type={@type}
        name={@name}
        value={@value}
        maxlength={@maxlength}
        aria-invalid={@errors != [] && "true"}
        class="field-input px-2!"
        {@rest}
      />
    </div>
    """
  end

  @doc """
  The time zones every business hours input on the page suggests, drawn once:
  a record can hold many locations. The input takes any zone there is.
  """
  def hours_time_zones(assigns) do
    ~H"""
    <datalist id={hours_time_zones_id()}>
      <option :for={zone <- KilnCMSWeb.BackupComponents.time_zone_suggestions()} value={zone} />
    </datalist>
    """
  end

  defp hours_time_zones_id, do: "hours-time-zones"

  defp hours_day(day, value, parts, input_name, definition) do
    [1 | further] = BusinessHours.break_numbers(value, day)

    %{
      key: day,
      name: BusinessHours.day_name(day),
      state: BusinessHours.day_state(value, day),
      times: for({part, column} <- hours_columns(), do: {parts["#{day}_#{part}"], column}),
      breaks:
        for number <- further do
          %{
            number: number,
            inputs:
              for {suffix, column} <- break_columns(number) do
                part = Map.fetch!(parts, "#{day}_#{suffix}")

                %{
                  id: cf_part_id(definition, part),
                  name: "#{input_name}[#{part.key}]",
                  value: composite_part_value(value, part.key),
                  label: part.label,
                  column: column
                }
              end
          }
        end,
      next_break: next_break(value, day)
    }
  end

  defp special_breaks(entry, id, input_name) do
    [1 | further] = BusinessHours.break_numbers(entry, nil)

    for number <- further do
      %{
        number: number,
        inputs:
          for {part, column} <- break_columns(number) do
            %{
              id: "#{id}-#{part}",
              name: "#{input_name}[#{part}]",
              value: composite_part_value(entry, part),
              label: break_label(part, number),
              column: column
            }
          end
      }
    end
  end

  # A closed day has no break to add to; a day has three at most.
  defp next_break(value, day) do
    count = length(BusinessHours.break_numbers(value, day))
    if BusinessHours.day_state(value, day) != :closed and count < 3, do: count + 1
  end

  defp hours_columns do
    [
      {"opens", gettext("Opens")},
      {"closes", gettext("Closes")},
      {"break_from", gettext("Break starts")},
      {"break_to", gettext("Break ends")}
    ]
  end

  # Their columns say "Break starts" as the first break's do.
  defp break_label(part, number) do
    if String.ends_with?(part, "_from"),
      do: gettext("Break %{number} starts", number: number),
      else: gettext("Break %{number} ends", number: number)
  end

  defp break_columns(number) do
    [
      {"break_#{number}_from", gettext("Break starts")},
      {"break_#{number}_to", gettext("Break ends")}
    ]
  end

  # A context of their own: elsewhere "Open" is a verb and "Closed" a list of
  # things, which other languages word differently.
  defp hours_state(:blank), do: nil
  defp hours_state(:closed), do: pgettext("business hours", "Closed")
  defp hours_state(:open), do: pgettext("business hours", "Open")
  defp hours_state(:overnight), do: gettext("Closes the next day")
  defp hours_state(:all_day), do: gettext("Open all day")
  defp hours_state(:incomplete), do: gettext("Check the times")

  defp hours_copies do
    [
      {"weekdays", gettext("Copy Monday to Tuesday–Friday")},
      {"week", gettext("Copy Monday to every day")}
    ]
  end

  defp default_custom_field_input(assigns) do
    case field_type_hook(assigns) do
      nil ->
        bare_custom_field_input(assigns)

      %{} = hook ->
        assigns = assign(assigns, :hook, hook)

        ~H"""
        <div
          id={cf_hook_id(@definition)}
          phx-hook={@hook.hook}
          data-field={(@cell && @cell.address) || @definition.name}
          data-config={@hook.config}
          class={@cell && composite_cell?(@cell.definition) && "sm:col-span-2"}
        >
          {bare_custom_field_input(assigns)}
        </div>
        """
    end
  end

  # A multiple select (several terms): the chosen terms as removable chips,
  # each carried by a hidden `name[]` input so the order on screen is the
  # order submitted, and a text box that adds one. The box suggests the
  # field's options plus — on an open vocabulary (`allow_custom`) — the terms
  # already in use on the type (`options`, from `KilnCMS.CMS.SelectTerms`),
  # less the ones already chosen. Enter, a comma or picking a suggestion adds
  # the term (the `TermPicker` hook); the chips' × and a drag by the handle
  # remove and reorder. All of it is server-side edits of the form params, as
  # a gallery's are, so the chips never hold state the form doesn't. A term
  # outside a fixed vocabulary is still added and then refused by the field's
  # validation, which says which term and why.
  #
  # The leading blank `name[]` input makes an emptied field submit at all (see
  # the gallery above); `ApplyCustomFields` drops it. The text box has no
  # `name`, so what is half-typed in it is never submitted.
  defp select_tags_input(assigns) do
    terms = select_terms(assigns.value)

    assigns =
      assigns
      |> assign(:terms, terms)
      |> assign(:suggestions, Enum.reject(assigns.options, &(&1 in terms)))
      |> assign(:full?, full?(assigns.definition, length(terms)))

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <span id={"#{cf_id(@definition)}-label"} class="text-sm font-medium">
          {@definition.label}
        </span>
        <span :if={@terms != []} class="text-xs tabular-nums text-base-content/70">
          {ngettext("%{count} term", "%{count} terms", length(@terms))}
        </span>
      </div>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <div class={[
        "field-input flex min-h-10 flex-wrap items-center gap-1.5 py-1.5 transition-shadow focus-within:ring-2 focus-within:ring-primary/30",
        @errors != [] && "border-error"
      ]}>
        <ul
          :if={@terms != []}
          id={"#{cf_id(@definition)}-terms"}
          phx-hook="Sortable"
          data-sort-event="list_item_reorder"
          data-sort-field={@definition.name}
          aria-label={gettext("Chosen terms")}
          class="contents"
        >
          <li
            :for={{term, index} <- Enum.with_index(@terms)}
            id={"cf-term-#{@definition.name}-#{index}"}
            data-sort-id={index}
            class="group inline-flex max-w-full items-center gap-0.5 rounded-full border border-primary/20 bg-primary/10 py-0.5 pl-1 pr-0.5 text-sm text-base-content transition-colors hover:border-primary/40"
          >
            <input type="hidden" name={"#{@name}[]"} value={term} />
            <span
              data-drag-handle
              title={gettext("Drag to reorder")}
              class="cursor-grab text-base-content/70 transition-colors group-hover:text-base-content active:cursor-grabbing"
            >
              <.icon name="hero-bars-2" class="size-3" />
            </span>
            <span
              class="truncate px-0.5"
              title={if(FieldDefinition.option_label(@definition, term) != term, do: term)}
            >
              {FieldDefinition.option_label(@definition, term)}
            </span>
            <button
              type="button"
              phx-click="list_item_remove"
              phx-value-field={@definition.name}
              phx-value-index={index}
              aria-label={
                gettext("Remove %{term}", term: FieldDefinition.option_label(@definition, term))
              }
              class="rounded-full p-0.5 text-base-content/70 transition-colors hover:bg-error/15 hover:text-error focus-visible:bg-error/15 focus-visible:text-error"
            >
              <.icon name="hero-x-mark" class="size-3.5" />
            </button>
          </li>
        </ul>
        <input
          :if={!@full?}
          type="text"
          id={"#{cf_id(@definition)}-entry"}
          phx-hook="TermPicker"
          data-field={@definition.name}
          data-count={length(@terms)}
          list={"#{cf_id(@definition)}-suggestions"}
          autocomplete="off"
          enterkeyhint="enter"
          placeholder={
            if(@definition.allow_custom,
              do: gettext("Add a term…"),
              else: gettext("Choose a term…")
            )
          }
          aria-label={gettext("Add a term to %{field}", field: @definition.label)}
          class="min-w-32 flex-1 border-0 bg-transparent p-0.5 text-sm outline-none placeholder:text-base-content/70 focus:ring-0"
        />
        <datalist id={"#{cf_id(@definition)}-suggestions"}>
          <%!-- The label is what an editor types and reads; `list_item_add`
                maps it back to the stored value. --%>
          <option
            :for={suggestion <- @suggestions}
            value={FieldDefinition.option_label(@definition, suggestion)}
          />
        </datalist>
      </div>
      <p class="mt-1 text-xs text-base-content/70">
        <span :if={@definition.help_text}>{@definition.help_text}</span>
        <span :if={!@full?}>
          {if(@definition.allow_custom,
            do: gettext("Press Enter or comma to add. New terms are welcome."),
            else: gettext("Press Enter or comma to add one of the options.")
          )}
        </span>
        <span :if={@full?}>
          {ngettext(
            "At the limit of %{count} term.",
            "At the limit of %{count} terms.",
            @definition.max_items
          )}
        </span>
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  defp select_dropdown_input(assigns) do
    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <select
        id={cf_id(@definition)}
        name={@name}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-select"
      >
        <option value="">{gettext("— None —")}</option>
        <option :for={opt <- @definition.options} value={opt} selected={to_string(@value) == opt}>
          {FieldDefinition.option_label(@definition, opt)}
        </option>
      </select>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A single select as one radio per option (#2284): a list (`radios`) or a
  # segmented row (`buttons`), the same inputs either way. A fieldset, since
  # the legend is what names every radio in it.
  #
  # The hidden blank input comes first, so a group with nothing checked still
  # posts the field (an absent key would keep the stored value). "— None —"
  # is offered while the field is optional; a required one carries `required`
  # on its first radio, which is how a browser requires a radio group. A
  # stored value that is no longer among the options is shown as its own
  # radio, checked, so saving without touching the field keeps it.
  defp select_choice_input(assigns) do
    current = if is_nil(assigns.value), do: "", else: to_string(assigns.value)
    options = assigns.definition.options || []
    stray? = current != "" and current not in options

    assigns =
      assigns
      |> assign(:current, current)
      |> assign(:choices, if(stray?, do: options ++ [current], else: options))
      |> assign(:required?, assigns.definition.required == true)

    ~H"""
    <fieldset
      id={cf_id(@definition)}
      role="radiogroup"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-required={@required? && "true"}
      aria-invalid={@errors != [] && "true"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
      data-widget={@widget}
    >
      <legend id={"#{cf_id(@definition)}-label"} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </legend>
      <input type="hidden" name={@name} value="" />
      <div class={choice_group_class(@widget)}>
        <label
          :if={!@required?}
          for={"#{cf_id(@definition)}-opt-none"}
          class={choice_class(@widget)}
        >
          <input
            type="radio"
            id={"#{cf_id(@definition)}-opt-none"}
            name={@name}
            value=""
            checked={@current == ""}
            class={choice_input_class(@widget)}
          />
          <span>{gettext("— None —")}</span>
        </label>
        <label
          :for={{option, index} <- Enum.with_index(@choices)}
          for={"#{cf_id(@definition)}-opt-#{index}"}
          class={choice_class(@widget)}
        >
          <input
            type="radio"
            id={"#{cf_id(@definition)}-opt-#{index}"}
            name={@name}
            value={option}
            checked={@current == option}
            required={@required? and index == 0}
            class={choice_input_class(@widget)}
          />
          <span>{FieldDefinition.option_label(@definition, option)}</span>
        </label>
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </fieldset>
    """
  end

  @doc false
  # Shared with a connection's row (`ReferencePicker.link_inputs/1`), as are
  # the two below.
  def choice_group_class("buttons"),
    do: "inline-flex max-w-full flex-wrap gap-0.5 rounded-md bg-base-200 p-0.5"

  def choice_group_class(_radios), do: "space-y-1"

  @doc false
  # The buttons are labels over visually hidden radios: the checked one is
  # the raised segment, and keyboard focus rings the label it sits in.
  def choice_class("buttons"),
    do:
      "cursor-pointer select-none rounded px-3 py-1 text-sm font-medium text-base-content/70 transition-colors hover:text-base-content has-[:checked]:bg-base-100 has-[:checked]:text-base-content has-[:checked]:shadow-sm has-[:focus-visible]:outline has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-primary"

  def choice_class(_radios), do: "flex cursor-pointer items-center gap-2 text-sm"

  @doc false
  def choice_input_class("buttons"), do: "sr-only"
  def choice_input_class(_radios), do: "size-4 accent-primary"

  # A multiple select as one checkbox per option (#2284). The boxes post
  # `name[]` behind the same blank sentinel as the tag picker, so an emptied
  # field still submits; they post in the order they are drawn, so the saved
  # list is in option order whatever order they were ticked in. Stored terms
  # no longer among the options (`options`: the field's options and the
  # record's strays) keep a box of their own, checked, after the options.
  defp select_checkboxes_input(assigns) do
    terms = select_terms(assigns.value)

    assigns =
      assigns
      |> assign(:terms, terms)
      |> assign(
        :choices,
        Enum.uniq((assigns.definition.options || []) ++ assigns.options ++ terms)
      )
      |> assign(:full?, full?(assigns.definition, length(terms)))

    ~H"""
    <fieldset
      id={cf_id(@definition)}
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
      data-widget="checkboxes"
    >
      <legend
        id={"#{cf_id(@definition)}-label"}
        class="mb-1 flex w-full items-baseline justify-between gap-2"
      >
        <span class="text-sm font-medium">{@definition.label}</span>
        <span :if={@terms != []} class="text-xs font-normal tabular-nums text-base-content/70">
          {ngettext("%{count} term", "%{count} terms", length(@terms))}
        </span>
      </legend>
      <input type="hidden" name={"#{@name}[]"} value="" />
      <div class="grid gap-x-4 gap-y-1 sm:grid-cols-2">
        <label
          :for={{term, index} <- Enum.with_index(@choices)}
          for={"#{cf_id(@definition)}-opt-#{index}"}
          class="flex cursor-pointer items-center gap-2 text-sm"
        >
          <input
            type="checkbox"
            id={"#{cf_id(@definition)}-opt-#{index}"}
            name={"#{@name}[]"}
            value={term}
            checked={term in @terms}
            aria-invalid={@errors != [] && "true"}
            class="field-checkbox"
          />
          <span>{FieldDefinition.option_label(@definition, term)}</span>
        </label>
      </div>
      <p class="mt-1 text-xs text-base-content/70">
        <span :if={@definition.help_text}>{@definition.help_text}</span>
        <span :if={@full?}>
          {ngettext(
            "At the limit of %{count} term.",
            "At the limit of %{count} terms.",
            @definition.max_items
          )}
        </span>
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </fieldset>
    """
  end

  # A plain `:text` field on one line (#2284): the textarea's label,
  # placeholder, `required` and error wiring on an `<input type="text">`.
  defp single_line_input(assigns) do
    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <input
        type="text"
        id={cf_id(@definition)}
        name={@name}
        value={@value}
        placeholder={@placeholder}
        required={@definition.required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-input"
      />
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  @doc false
  # Text a one-line input would lose the line breaks of.
  def multi_line?(value) when is_binary(value), do: String.contains?(value, ["\n", "\r"])
  def multi_line?(_value), do: false

  defp rich_text_input(assigns) do
    ~H"""
    <div
      id={"cf-rich-#{@definition.name}"}
      phx-hook="RichTextField"
      data-label-id={"#{cf_id(@definition)}-label"}
      aria-describedby={@errors != [] && cf_errors_id(@definition)}
    >
      <span id={"#{cf_id(@definition)}-label"} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </span>
      <input type="hidden" id={cf_id(@definition)} name={@name} value={@value} data-field-value />
      <div
        id={"cf-rich-#{@definition.name}-editor"}
        phx-update="ignore"
        class={["rt-field", @errors != [] && "rt-field-invalid"]}
      >
        <div
          data-toolbar
          role="toolbar"
          aria-label={gettext("Formatting for %{field}", field: @definition.label)}
          class="rt-field-toolbar"
        >
        </div>
        <div data-field-editor></div>
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A `:text` field that is not rich: the textarea, or one line when its
  # widget says so (#2284). A value already holding a line break keeps the
  # textarea — a one-line input would drop the breaks on the next save.
  defp bare_text_input(assigns) do
    if FieldWidgets.effective(assigns.definition) == "single_line" and
         not multi_line?(assigns.value),
       do: single_line_input(assigns),
       else: plain_text_input(assigns)
  end

  defp plain_text_input(assigns) do
    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <textarea
        id={cf_id(@definition)}
        name={@name}
        placeholder={@placeholder}
        required={@definition.required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-input"
      >{@value}</textarea>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A single group: one fieldset of its sub-fields' inputs.
  defp group_input(assigns) do
    ~H"""
    <fieldset
      id={cf_id(@definition)}
      aria-describedby={@problems.field != [] && cf_errors_id(@definition)}
    >
      <legend class="mb-1 block text-sm font-medium">{@definition.label}</legend>
      <%= if @subs == [] do %>
        <.group_empty_note />
      <% else %>
        <input type="hidden" name={"#{@name}[_]"} value="" />
        <div class="grid gap-3 rounded-lg border border-base-content/10 bg-base-200/30 p-3 sm:grid-cols-2">
          <.group_cell
            :for={sub <- @subs}
            group={@definition}
            sub={sub}
            subs={@subs}
            row={@row}
            index={nil}
            name={"#{@name}[#{sub.name}]"}
            value={Map.get(@row, sub.name)}
            errors={Map.get(@problems.cells, {nil, sub.name}, [])}
          />
        </div>
      <% end %>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@problems.field} />
    </fieldset>
    """
  end

  # A repeating group: an ordered list of rows, each with a drag handle, move
  # buttons and a remove button, then "Add row". `min_items`/`max_items` only
  # disable the buttons here; the save is what enforces them.
  defp group_rows_input(assigns) do
    assigns =
      assigns
      |> assign(:last, length(assigns.rows) - 1)
      |> assign(:full?, GroupRows.full?(assigns.rows, assigns.definition))
      |> assign(:at_minimum?, GroupRows.at_minimum?(assigns.rows, assigns.definition))

    ~H"""
    <div
      id={cf_id(@definition)}
      role="group"
      aria-labelledby={"#{cf_id(@definition)}-label"}
      aria-describedby={@problems.field != [] && cf_errors_id(@definition)}
    >
      <div class="mb-1 flex items-baseline justify-between gap-2">
        <span id={"#{cf_id(@definition)}-label"} class="text-sm font-medium">
          {@definition.label}
        </span>
        <span :if={@rows != []} class="text-xs text-base-content/70">
          {rows_count(@rows, @definition)}
        </span>
      </div>
      <%= if @subs == [] do %>
        <.group_empty_note />
      <% else %>
        <input type="hidden" name={"#{@name}[_]"} value="" />
        <ol
          :if={@rows != []}
          id={"#{cf_id(@definition)}-rows"}
          phx-hook="Sortable"
          data-sort-event="group_row_reorder"
          data-sort-field={@definition.name}
          class="space-y-2"
        >
          <li
            :for={{row, index} <- Enum.with_index(@rows)}
            id={"cf-group-#{@definition.name}-row-#{index}"}
            data-sort-id={index}
            class={[
              "rounded-lg border bg-base-200/30 p-3 transition-colors",
              if(group_row_errors?(@problems, index),
                do: "border-error/50",
                else: "border-base-content/10 hover:border-base-content/20"
              )
            ]}
          >
            <input type="hidden" name={"#{@name}[#{index}][_row]"} value="" />
            <div class="mb-2 flex items-center justify-between gap-2">
              <div class="flex min-w-0 items-center gap-1">
                <button
                  type="button"
                  data-drag-handle
                  aria-label={gettext("Drag to reorder row %{position}", position: index + 1)}
                  title={gettext("Drag to reorder")}
                  class="-ml-1 cursor-grab rounded p-1 text-base-content/70 hover:bg-base-200 hover:text-base-content active:cursor-grabbing"
                >
                  <.icon name="hero-bars-2" class="size-4" />
                </button>
                <span class="text-xs font-medium tabular-nums text-base-content/70">
                  {gettext("Row %{position}", position: index + 1)}
                </span>
              </div>
              <div class="flex shrink-0 items-center gap-0.5">
                <button
                  type="button"
                  phx-click="group_row_move"
                  phx-value-field={@definition.name}
                  phx-value-index={index}
                  phx-value-dir="up"
                  disabled={index == 0}
                  aria-label={gettext("Move row %{position} up", position: index + 1)}
                  class="btn btn-sm btn-ghost px-1.5"
                >
                  <.icon name="hero-chevron-up" class="size-4" />
                </button>
                <button
                  type="button"
                  phx-click="group_row_move"
                  phx-value-field={@definition.name}
                  phx-value-index={index}
                  phx-value-dir="down"
                  disabled={index == @last}
                  aria-label={gettext("Move row %{position} down", position: index + 1)}
                  class="btn btn-sm btn-ghost px-1.5"
                >
                  <.icon name="hero-chevron-down" class="size-4" />
                </button>
                <button
                  type="button"
                  phx-click="group_row_remove"
                  phx-value-field={@definition.name}
                  phx-value-index={index}
                  disabled={@at_minimum?}
                  aria-label={gettext("Remove row %{position}", position: index + 1)}
                  title={
                    @at_minimum? &&
                      ngettext(
                        "This field needs at least one row.",
                        "This field needs at least %{count} rows.",
                        @definition.min_items
                      )
                  }
                  class="rounded px-1.5 py-1 text-base-content/70 transition-colors hover:bg-base-200 hover:text-error disabled:pointer-events-none disabled:opacity-40"
                >
                  <.icon name="hero-trash" class="size-4" />
                </button>
              </div>
            </div>
            <div class="grid gap-3 sm:grid-cols-2">
              <.group_cell
                :for={sub <- @subs}
                group={@definition}
                sub={sub}
                subs={@subs}
                row={row}
                index={index}
                name={"#{@name}[#{index}][#{sub.name}]"}
                value={Map.get(row, sub.name)}
                errors={Map.get(@problems.cells, {index, sub.name}, [])}
              />
            </div>
            <p
              :for={message <- Map.get(@problems.rows, index, [])}
              class="mt-2 flex items-center gap-1 text-xs text-error"
            >
              <.icon name="hero-exclamation-circle" class="size-4" /> {message}
            </p>
          </li>
        </ol>
        <p :if={@rows == []} class="text-sm text-base-content/70">
          {gettext("No rows yet.")}
        </p>
        <button
          type="button"
          id={"#{cf_id(@definition)}-add"}
          phx-click="group_row_add"
          phx-value-field={@definition.name}
          disabled={@full?}
          class="btn btn-sm btn-default mt-2"
        >
          <.icon name="hero-plus" class="size-4" />
          {gettext("Add row")}
        </button>
        <p :if={@full?} class="mt-1 text-xs text-base-content/70">
          {ngettext(
            "That's the most this field holds — one row.",
            "That's the most this field holds — %{count} rows.",
            @definition.max_items
          )}
        </p>
      <% end %>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@problems.field} />
    </div>
    """
  end

  defp group_empty_note(assigns) do
    ~H"""
    <p class="text-sm text-base-content/70">
      {gettext("This group has no fields yet. An admin adds them under Custom fields.")}
    </p>
    """
  end

  attr :group, :map, required: true
  attr :sub, :map, required: true
  # The group's sub-fields and this row's values, for `visible_when` (#2277).
  attr :subs, :list, required: true
  attr :row, :map, required: true
  attr :index, :any, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :errors, :list, required: true

  # A sub-field with a `visible_when` rule sits in the conditional wrapper
  # (its rule reads same-row siblings); `required_when` is left to the save,
  # as `required` is.
  defp group_cell(assigns) do
    state = Conditional.effective(assigns.subs, &Map.get(assigns.row, &1))[assigns.sub.name]

    assigns =
      assigns
      |> assign(:state, state)
      |> assign(:cond_id, "cf-cond-" <> group_cell_key(assigns.group, assigns.index, assigns.sub))
      |> assign(:prefix, String.replace_suffix(assigns.name, "[#{assigns.sub.name}]", ""))

    ~H"""
    <Conditional.conditional
      id={@cond_id}
      definition={@sub}
      prefix={@prefix}
      state={@state}
      required={false}
    >
      <.group_cell_input
        group={@group}
        sub={@sub}
        index={@index}
        name={@name}
        value={@value}
        errors={@errors}
      />
    </Conditional.conditional>
    """
  end

  # One sub-field of one row, through the same inputs a top-level field gets,
  # under an id of its own (`custom-field-<group>-<row>-<sub>`). The browser's
  # `required` is left off: a blank row is dropped on save, so it must never
  # block one, and the save names a missing value next to its input.
  #
  # A checkbox posts nothing when cleared — no hidden `"false"` — because a
  # posted `"false"` is not blank, and would turn every untouched row into a
  # filled-in one that its other required sub-fields then refuse.
  #
  # A flexible item's cell (`FlexibleComponents`, #2282) passes `key`, the id
  # chain of its item, so the cell's id follows the item, not its position.
  attr :group, :map, default: nil
  attr :sub, :map, required: true
  attr :index, :any, default: nil
  attr :key, :string, default: nil
  # That item's `_id` address, which a slider's buttons name (#3944). A group's
  # cell is named by the group, the row's index and the sub-field instead.
  attr :at, :string, default: nil
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :errors, :list, required: true

  def group_cell_input(%{sub: %{field_type: :boolean}} = assigns) do
    assigns = assign(assigns, :id, "custom-field-" <> cell_key(assigns))

    ~H"""
    <div class="self-end">
      <label class="flex items-center gap-2 text-sm">
        <input
          id={@id}
          type="checkbox"
          name={@name}
          value="true"
          checked={@value in [true, "true", "1", "on"]}
          aria-invalid={@errors != [] && "true"}
          class="size-4 rounded border border-base-content/30 accent-primary"
        />
        <span class="font-medium">{@sub.label}</span>
      </label>
      <p :for={message <- @errors} class="mt-1 flex items-center gap-1 text-xs text-error">
        <.icon name="hero-exclamation-circle" class="size-4" /> {message}
      </p>
    </div>
    """
  end

  def group_cell_input(assigns) do
    sub = %{
      assigns.sub
      | required: false,
        # Said once, on the first row, rather than on every one.
        help_text: if(assigns.index in [nil, 0], do: assigns.sub.help_text)
    }

    definition = %{sub | name: cell_key(assigns)}

    assigns =
      assigns
      |> assign(:definition, definition)
      |> assign(:cell, %{definition: sub, address: cell_address(assigns)})
      |> assign(:target, slider_target(assigns))
      |> assign(:value, StringParams.input_value(definition, assigns.value))

    ~H"""
    <.custom_field_input
      definition={@definition}
      cell={@cell}
      name={@name}
      value={@value}
      errors={@errors}
      slider_target={@target}
    />
    """
  end

  @doc """
  Whether a sub-field's input is several inputs, which get a row or an item's
  whole width.
  """
  @spec composite_cell?(map()) :: boolean()
  def composite_cell?(sub), do: field_type_parts(%{definition: sub}, nil) != []

  # What a cell's client hook names it by (`ContentEditor.FieldEvents`).
  defp cell_address(%{at: at, sub: sub}) when is_binary(at), do: "#{at}/#{sub.name}"
  defp cell_address(%{group: group, index: nil, sub: sub}), do: "#{group.name}/#{sub.name}"

  defp cell_address(%{group: group, index: index, sub: sub}),
    do: "#{group.name}/#{index}/#{sub.name}"

  # The definition a field type's callbacks are handed: a cell's own, not the
  # one renamed after its place on the page.
  defp type_definition(%{cell: %{definition: definition}}), do: definition
  defp type_definition(%{definition: definition}), do: definition

  # How a cell's "Set a value" and "Clear" name it to the editor
  # (`ContentEditorLive`, `number_field_set`): never by its input's name, which
  # is a position on the wire.
  defp slider_target(%{at: at, sub: sub}) when is_binary(at),
    do: %{"phx-value-at" => at, "phx-value-field" => sub.name}

  defp slider_target(%{group: group, index: nil, sub: sub}),
    do: %{"phx-value-field" => group.name, "phx-value-sub" => sub.name}

  defp slider_target(%{group: group, index: index, sub: sub}),
    do: %{
      "phx-value-field" => group.name,
      "phx-value-sub" => sub.name,
      "phx-value-index" => index
    }

  defp cell_key(%{key: key}) when is_binary(key), do: key
  defp cell_key(assigns), do: group_cell_key(assigns.group, assigns.index, assigns.sub)

  defp group_cell_key(group, nil, sub), do: "#{group.name}-#{sub.name}"
  defp group_cell_key(group, index, sub), do: "#{group.name}-#{index}-#{sub.name}"

  defp group_row_errors?(problems, index) do
    Map.has_key?(problems.rows, index) or
      Enum.any?(problems.cells, fn {{row, _sub}, _messages} -> row == index end)
  end

  defp rows_count(rows, %{max_items: max}) when is_integer(max),
    do: gettext("%{count} of %{max} rows", count: length(rows), max: max)

  defp rows_count(rows, _definition),
    do: ngettext("%{count} row", "%{count} rows", length(rows))

  defp bare_custom_field_input(assigns) do
    case field_type_parts(assigns, assigns[:value]) do
      [] -> scalar_custom_field_input(assigns)
      parts -> composite_custom_field_input(assign(assigns, :parts, parts))
    end
  end

  # `%{hook: name, config: json}` for a field type declaring a client hook, or
  # nil. Probed like `input_parts/1` (optional on the contract, and the module
  # may not be loaded yet). A raise or a malformed return renders the field
  # without its hook rather than taking the editor down: the plain inputs still
  # edit the value, only the convenience is lost.
  defp field_type_hook(assigns) do
    definition = type_definition(assigns)

    with module when not is_nil(module) <- KilnCMS.CMS.FieldTypes.get(definition.field_type),
         true <- Code.ensure_loaded?(module),
         true <- function_exported?(module, :input_hook, 1) do
      case module.input_hook(definition) do
        %{hook: hook} = spec when is_binary(hook) and hook != "" ->
          %{hook: hook, config: Jason.encode!(Map.get(spec, :data, %{}))}

        nil ->
          nil

        other ->
          Logger.warning(
            "#{inspect(module)}.input_hook/1 returned #{inspect(other)}; " <>
              "expected %{hook: name, data: map} or nil"
          )

          nil
      end
    else
      _no_hook -> nil
    end
  rescue
    exception ->
      Logger.warning(
        "input_hook/1 for field #{inspect(assigns.definition.name)} raised: " <>
          KilnCMS.FetchError.message(exception)
      )

      nil
  end

  # The composite parts a field type declares, or `[]` for core/scalar types.
  # `input_parts/1` is optional on `Kiln.FieldType` (a hand-rolled `@behaviour`
  # module from an out-of-tree plugin may predate it), so fall back to a scalar
  # input rather than crashing on an undefined function.
  #
  # `Code.ensure_loaded?/1` is not optional here: `function_exported?/3` answers
  # false for a module that is compiled but not yet *loaded*, and nothing loads
  # a field-type module at runtime — the registry is built at compile time and
  # only carries the atom. Without it, the first editor render after boot
  # silently degrades a composite field to a single text input, and submitting
  # that input wipes the stored value.
  #
  # A type that also exports `input_parts/2` (a built-in extension, not part of
  # the plugin contract: `:address` follows its country) is handed the value
  # in the form, so its parts can change as the editor edits it.
  defp field_type_parts(assigns, value) do
    definition = type_definition(assigns)

    with module when not is_nil(module) <- KilnCMS.CMS.FieldTypes.get(definition.field_type),
         true <- Code.ensure_loaded?(module),
         true <- function_exported?(module, :input_parts, 1) do
      if function_exported?(module, :input_parts, 2),
        do: module.input_parts(definition, value),
        else: module.input_parts(definition)
    else
      _no_parts -> []
    end
  end

  # Each part is named into the field's own map —
  # `…[custom_fields][<field>][<part>]` — so the whole map arrives at `cast/2`
  # as a unit. A fieldset rather than a label, because the group has several
  # controls and only the legend names them all.
  defp composite_custom_field_input(assigns) do
    ~H"""
    <fieldset
      aria-required={@definition.required && "true"}
      class={assigns[:cell] && "sm:col-span-2"}
    >
      <legend class="mb-1 block text-sm font-medium">{@definition.label}</legend>
      <div class="grid grid-cols-2 gap-2">
        <div :for={part <- @parts}>
          <.composite_part
            definition={@definition}
            part={part}
            name={@name}
            value={@value}
            errors={@errors}
          />
        </div>
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </fieldset>
    """
  end

  # A boolean part (`type: "checkbox"`) is not a text input with a different
  # `type=`. On a checkbox `value=` is what gets *submitted*, not what is
  # *checked* — binding the stored value there means a saved `all_day: true`
  # reopens unchecked, and a stored `false` renders `value="false"`, so ticking
  # the box submits the string "false" and the flag can never be turned on.
  #
  # So: a fixed `value="true"` and `checked` from the stored value.
  #
  # And deliberately **no** hidden `false` companion, which is the usual Phoenix
  # pairing. `ApplyCustomFields.blank_for?/2` calls a composite field empty when
  # every part is blank, and `"false"` is not blank — so the companion made an
  # untouched widget look filled-in, and an *optional* `datetime_range` field
  # made every document of its type unsaveable with "start is required". An
  # absent key already means false to `cast/2`, so unticking needs nothing.
  defp composite_part(%{part: %{type: "checkbox"}} = assigns) do
    ~H"""
    <label class="mt-5 flex items-center gap-2 text-xs text-base-content/70">
      <input
        id={cf_part_id(@definition, @part)}
        type="checkbox"
        name={"#{@name}[#{@part.key}]"}
        value="true"
        checked={composite_part_checked?(@value, @part.key)}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="size-4 rounded border border-base-content/30 accent-primary"
        {Map.get(@part, :attrs, %{})}
      />
      {@part.label}
    </label>
    """
  end

  # A select part (`type: "select"`, `options: [{value, label}]`, #2278): the
  # first option should be the blank one, so an untouched widget submits a
  # blank part and the field reads as empty.
  defp composite_part(%{part: %{type: "select"}} = assigns) do
    current = to_string(composite_part_value(assigns.value, assigns.part.key) || "")
    assigns = assign(assigns, :current, current)

    ~H"""
    <label for={cf_part_id(@definition, @part)} class="mb-0.5 block text-xs text-base-content/70">
      {@part.label}
    </label>
    <select
      id={cf_part_id(@definition, @part)}
      name={"#{@name}[#{@part.key}]"}
      aria-invalid={@errors != [] && "true"}
      aria-describedby={composite_part_describedby(@definition, @part, @errors)}
      class="field-input"
    >
      <option :for={{value, text} <- @part.options} value={value} selected={value == @current}>
        {text}
      </option>
    </select>
    <.composite_part_help definition={@definition} part={@part} />
    """
  end

  defp composite_part(assigns) do
    ~H"""
    <label for={cf_part_id(@definition, @part)} class="mb-0.5 block text-xs text-base-content/70">
      {@part.label}
    </label>
    <input
      id={cf_part_id(@definition, @part)}
      type={Map.get(@part, :type, "text")}
      name={"#{@name}[#{@part.key}]"}
      value={composite_part_value(@value, @part.key)}
      required={@definition.required && Map.get(@part, :required?, true)}
      aria-invalid={@errors != [] && "true"}
      aria-describedby={composite_part_describedby(@definition, @part, @errors)}
      class="field-input"
      {Map.get(@part, :attrs, %{})}
    />
    <.composite_part_help definition={@definition} part={@part} />
    """
  end

  # A part's optional `:help` line (translatable, unlike a placeholder),
  # linked to its control by `aria-describedby`.
  attr :definition, :map, required: true
  attr :part, :map, required: true

  defp composite_part_help(assigns) do
    ~H"""
    <p
      :if={Map.get(@part, :help)}
      id={cf_part_help_id(@definition, @part)}
      class="mt-0.5 text-xs text-base-content/70"
    >
      {@part.help}
    </p>
    """
  end

  defp composite_part_describedby(definition, part, errors) do
    ids =
      [
        Map.get(part, :help) && cf_part_help_id(definition, part),
        errors != [] && cf_errors_id(definition)
      ]
      |> Enum.filter(& &1)

    if ids == [], do: nil, else: Enum.join(ids, " ")
  end

  # The same spellings `Kiln.FieldType` implementations accept, because a value
  # arrives here either fresh from the form (a string) or round-tripped out of
  # jsonb (a boolean).
  defp composite_part_checked?(value, key) do
    case composite_part_value(value, key) do
      true -> true
      binary when is_binary(binary) -> String.downcase(binary) in ~w(true 1 on yes)
      _other -> false
    end
  end

  # A plain `<input>`. Plugin and built-in field types (`Kiln.FieldType`) pick
  # their HTML input kind + extra attributes (min/max/step/readonly/…) via the
  # registry; core types map below. A core number may draw as a range slider
  # (#2432, `FieldWidgets`) and carries its `prefix`/`suffix` beside the input.
  defp scalar_custom_field_input(assigns) do
    {input_type, extra} = input_kind(type_definition(assigns))
    assigns = assigns |> assign(:input_type, input_type) |> assign(:extra, extra)

    case slider_state(assigns.definition, assigns.value) do
      :off ->
        number_or_plain_input(assigns)

      :blank ->
        slider_custom_field_input(assign(assigns, slider: :blank, number: nil))

      {:value, number, min, max} ->
        slider_custom_field_input(
          assign(assigns, slider: :value, number: number, min: min, max: max)
        )
    end
  end

  defp number_or_plain_input(assigns) do
    ~H"""
    <div>
      <label for={cf_id(@definition)} class="mb-1 block text-sm font-medium">
        {@definition.label}
      </label>
      <div :if={number_adornments?(@definition)} class="flex items-center gap-1.5">
        <.number_unit definition={@definition} side="prefix" />
        <input
          id={cf_id(@definition)}
          type={@input_type}
          name={@name}
          value={@value}
          placeholder={@placeholder}
          required={@definition.required}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={number_describedby(@definition, @errors)}
          class="field-input min-w-0 flex-1"
          {@extra}
        />
        <.number_unit definition={@definition} side="suffix" />
      </div>
      <input
        :if={!number_adornments?(@definition)}
        id={cf_id(@definition)}
        type={@input_type}
        name={@name}
        value={@value}
        placeholder={@placeholder}
        required={@definition.required}
        aria-invalid={@errors != [] && "true"}
        aria-describedby={@errors != [] && cf_errors_id(@definition)}
        class="field-input"
        {@extra}
      />
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  # A range slider (#2432). The browser's range input always holds a value, so
  # a blank field must not draw one: it would submit its `min` on the first
  # unrelated edit and quietly fill a field nobody set. A blank field shows a
  # "Set a value" button instead (the server stores the field's minimum), and
  # a set one a "Clear" button unless the field is required. A stored value
  # outside the bounds never reaches here (`slider_state/2`): it draws as the
  # plain number input, so nothing is clamped and re-submitted.
  attr :definition, :map, required: true
  attr :name, :string, required: true
  attr :value, :any, required: true
  attr :errors, :list, default: []
  attr :slider, :atom, required: true
  # The `phx-value-*` that name a cell to the two buttons' events; nil on a
  # field of the record, which its name is enough for.
  attr :slider_target, :map, default: nil
  attr :number, :any, default: nil
  attr :min, :any, default: nil
  attr :max, :any, default: nil

  defp slider_custom_field_input(assigns) do
    assigns =
      assign(
        assigns,
        :target,
        assigns[:slider_target] || %{"phx-value-field" => assigns.definition.name}
      )

    ~H"""
    <div>
      <label
        for={cf_id(@definition)}
        id={"#{cf_id(@definition)}-label"}
        class="mb-1 block text-sm font-medium"
      >
        {@definition.label}
      </label>
      <div :if={@slider == :blank} class="flex items-center gap-2">
        <%!-- A present blank key is what clears a stored value on save; without
        it a cleared field would simply not submit and keep the old one. --%>
        <input type="hidden" name={@name} value="" />
        <button
          type="button"
          id={cf_id(@definition)}
          phx-click="number_field_set"
          {@target}
          aria-describedby={@errors != [] && cf_errors_id(@definition)}
          class="btn btn-ghost btn-sm"
        >
          {gettext("Set a value")}
        </button>
        <span class="text-xs text-base-content/70">{gettext("No value yet.")}</span>
      </div>
      <div :if={@slider == :value} class="flex items-center gap-3">
        <input
          id={cf_id(@definition)}
          type="range"
          name={@name}
          value={@number}
          min={@min}
          max={@max}
          step={slider_step(@definition)}
          aria-invalid={@errors != [] && "true"}
          aria-describedby={@errors != [] && cf_errors_id(@definition)}
          aria-valuetext={number_text(@definition, @number)}
          class="min-w-0 flex-1 accent-primary"
        />
        <output
          id={"#{cf_id(@definition)}-readout"}
          for={cf_id(@definition)}
          class="min-w-12 text-right text-sm tabular-nums"
        >
          {number_text(@definition, @number)}
        </output>
        <button
          :if={!@definition.required}
          type="button"
          id={"#{cf_id(@definition)}-clear"}
          phx-click="number_field_clear"
          {@target}
          aria-label={gettext("Clear %{field}", field: @definition.label)}
          class="btn btn-ghost btn-sm"
        >
          {gettext("Clear")}
        </button>
      </div>
      <p :if={@definition.help_text} class="mt-1 text-xs text-base-content/70">
        {@definition.help_text}
      </p>
      <.custom_field_errors_list definition={@definition} errors={@errors} />
    </div>
    """
  end

  attr :definition, :map, required: true
  attr :side, :string, values: ~w(prefix suffix), required: true
  # A list repeats the unit on every item, so each needs an id of its own.
  attr :id, :string, default: nil

  # A number's `prefix` or `suffix` (#2432) drawn beside its input.
  defp number_unit(assigns) do
    assigns = assign(assigns, :text, unit_text(assigns.definition, assigns.side))

    ~H"""
    <span
      :if={@text}
      id={@id || "#{cf_id(@definition)}-#{@side}"}
      class="shrink-0 text-sm text-base-content/70"
    >
      {@text}
    </span>
    """
  end

  defp unit_text(definition, "prefix"), do: blank_to_nil(Map.get(definition, :prefix))
  defp unit_text(definition, "suffix"), do: blank_to_nil(Map.get(definition, :suffix))

  defp number_adornments?(definition),
    do:
      core_number?(definition) and
        (Map.get(definition, :prefix) not in [nil, ""] or
           Map.get(definition, :suffix) not in [nil, ""])

  defp core_number?(definition), do: Map.get(definition, :field_type) in [:integer, :float]

  # The unit spans' ids ride on the input's description, with any errors.
  defp number_describedby(definition, errors) do
    ids =
      [
        Map.get(definition, :prefix) not in [nil, ""] && "#{cf_id(definition)}-prefix",
        Map.get(definition, :suffix) not in [nil, ""] && "#{cf_id(definition)}-suffix",
        errors != [] && cf_errors_id(definition)
      ]
      |> Enum.filter(& &1)

    if ids == [], do: nil, else: Enum.join(ids, " ")
  end

  # "$ 40 kg": the value with the field's own prefix and suffix.
  defp number_text(definition, number) do
    [Map.get(definition, :prefix), to_string(number), Map.get(definition, :suffix)]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" ")
  end

  # `:off` — draw the number input; `:blank` — a slider field with no value;
  # `{:value, number, min, max}` — a value inside its bounds.
  defp slider_state(definition, value) do
    with true <- core_number?(definition),
         "slider" <- FieldWidgets.effective(definition),
         %{"min" => min, "max" => max} when is_number(min) and is_number(max) <-
           FieldConstraints.normalize(Map.get(definition, :validation)) do
      case slider_number(value) do
        :blank -> :blank
        {:ok, number} when number >= min and number <= max -> {:value, number, min, max}
        _outside_or_invalid -> :off
      end
    else
      _not_a_slider -> :off
    end
  end

  defp slider_number(value) when is_number(value), do: {:ok, value}
  defp slider_number(nil), do: :blank

  defp slider_number(value) when is_binary(value) do
    text = String.trim(value)

    case {text, Integer.parse(text), Float.parse(text)} do
      {"", _int, _float} -> :blank
      {_text, {int, ""}, _float} -> {:ok, int}
      {_text, _int, {float, ""}} -> {:ok, float}
      _other -> :invalid
    end
  end

  defp slider_number(_value), do: :invalid

  defp slider_step(definition) do
    case step_attr(definition) do
      nil -> if definition.field_type == :integer, do: "1", else: "any"
      step -> step
    end
  end

  # The HTML `step` of a core number's `step` setting; nil leaves the type's
  # own (a whole number for an integer, any value for a float).
  defp step_attr(definition) do
    case Map.get(definition, :step) do
      step when is_number(step) and step == trunc(step) -> Integer.to_string(trunc(step))
      step when is_number(step) -> to_string(step)
      _none -> nil
    end
  end

  # The `<input>` a scalar field renders — its HTML type and extra attributes
  # (min/max/step/pattern/placeholder/…) — whether it is the single field's
  # one input or an item of its list.
  defp input_kind(definition) do
    {input_type, extra} =
      case KilnCMS.CMS.FieldTypes.get(definition.field_type) do
        nil -> {custom_input_type(definition.field_type), %{}}
        module -> {module.input_type(), module.input_attrs(definition)}
      end

    cond do
      # Only the core numbers read the field's `step` (#2432); a plugin type
      # keeps the attributes it declares.
      input_type == "number" and core_number?(definition) and step_attr(definition) ->
        {input_type, Map.put(extra, :step, step_attr(definition))}

      input_type == "number" and definition.field_type == :float ->
        {input_type, Map.put_new(extra, :step, "any")}

      true ->
        {input_type, extra}
    end
  end

  attr :definition, :map, required: true
  attr :errors, :list, required: true

  defp custom_field_errors_list(assigns) do
    ~H"""
    <div :if={@errors != []} id={cf_errors_id(@definition)}>
      <p :for={message <- @errors} class="mt-1 flex items-center gap-1 text-xs text-error">
        <.icon name="hero-exclamation-circle" class="size-4" /> {message}
      </p>
    </div>
    """
  end

  # The items of a list field (a multiple select's terms, a multiple string's
  # phrases), from the stored list or the posted one (blank sentinel
  # included); a single string stored while the field was single is its one
  # item.
  defp select_terms(value) when is_list(value),
    do: value |> Enum.map(&to_string/1) |> Enum.reject(&(String.trim(&1) == ""))

  defp select_terms(value) when is_binary(value) and value != "", do: [value]
  defp select_terms(_value), do: []

  # A scalar list as the form holds it: the posted list less its leading
  # blank sentinel, blank items kept (see the input above); a stored list
  # never holds a blank, and a stored single value is its one item. A stored
  # item that is no scalar at all (a snapshot left by a retype from a media or
  # reference list) has no input to show it in, so it is left out — the same
  # rule `ContentEditorLive` reads the items by, so indexes agree.
  defp list_items(["" | items]), do: scalar_items(items)
  defp list_items(items) when is_list(items), do: scalar_items(items)
  defp list_items(value) when is_number(value), do: [to_string(value)]
  defp list_items(value), do: select_terms(value)

  defp scalar_items(items),
    do: for(item <- items, is_binary(item) or is_number(item), do: to_string(item))

  defp key_value_text(value) when is_binary(value), do: value

  defp key_value_text(pairs) when is_list(pairs) do
    Enum.map_join(pairs, "\n", fn
      %{"key" => key, "value" => value} -> "#{key}=#{value}"
      _other -> ""
    end)
  end

  defp key_value_text(_value), do: ""

  defp current_color(value) when is_binary(value) do
    case KilnCMS.CMS.FieldTypes.Color.normalize(value) do
      {:ok, hex} -> hex
      :error -> ""
    end
  end

  defp current_color(_value), do: ""

  defp json_text(value) when is_binary(value), do: value

  defp json_text(value) when is_map(value) or is_list(value),
    do: Jason.encode!(value, pretty: true)

  defp json_text(_value), do: ""

  defp full?(%{max_items: max}, count) when is_integer(max), do: count >= max
  defp full?(_definition, _count), do: false

  defp cf_id(definition), do: "custom-field-#{definition.name}"
  # Its own prefix: `custom-field-<name>-<x>` is already the part-id space.
  defp cf_hook_id(definition), do: "cf-hook-#{definition.name}"
  defp cf_errors_id(definition), do: "custom-field-#{definition.name}-errors"
  defp cf_part_id(definition, part), do: "custom-field-#{definition.name}-#{part.key}"
  defp cf_part_help_id(definition, part), do: "#{cf_part_id(definition, part)}-help"

  # One part of a composite value: the stored/mid-edit map's entry for that key.
  # The value may still be the raw param map during a validate round-trip, so
  # accept string keys only (jsonb and form params both give strings).
  # A part that is itself a map or a list (stored outside a save, or a forged
  # post) draws as empty: no input can show it.
  defp composite_part_value(value, key) when is_map(value) do
    case Map.get(value, key) do
      part when is_map(part) or is_list(part) -> nil
      part -> part
    end
  end

  defp composite_part_value(_value, _key), do: nil

  # The current selection for a pick-list field: the stored snapshot's id, or
  # the raw id while a change is mid-validate.
  # A gallery's entries, whichever shape the value is in: the stored snapshots
  # (or the ones the last validate resolved), the raw ids a failed validate
  # left in the params, or a lone snapshot from before the field became a
  # gallery. A raw id borrows its url from the library window when it can.
  defp gallery_items(value, media) do
    by_id = Map.new(media, &{to_string(&1.id), &1})

    value
    |> List.wrap()
    |> Enum.flat_map(fn
      %{"id" => id} = snapshot when is_binary(id) and id != "" ->
        [%{id: id, url: snapshot["url"], alt: snapshot["alt"]}]

      id when is_binary(id) and id != "" ->
        row = Map.get(by_id, id, %{})
        [%{id: id, url: Map.get(row, :url), alt: Map.get(row, :alt)}]

      _blank ->
        []
    end)
    |> Enum.uniq_by(& &1.id)
  end

  defp custom_input_type(:integer), do: "number"
  defp custom_input_type(:float), do: "number"
  defp custom_input_type(:date), do: "date"
  defp custom_input_type(:datetime), do: "datetime-local"
  defp custom_input_type(:url), do: "url"
  defp custom_input_type(_), do: "text"
  attr :tasks, :list, required: true
  attr :open?, :boolean, required: true
  attr :draft, :map, required: true
  attr :assignable_users, :list, required: true
  attr :auto_complete_default, :boolean, required: true
  attr :can_assign?, :boolean, default: true

  # Editorial tasks (#501): the whole record's open tasks (usually zero or
  # one — v1 doesn't cap it), plus an inline "+ Assign" form — left out when
  # the actor may not assign a task on this type (`can_assign?`: their
  # editorial read scope leaves it out, so the write would be refused). Document-level,
  # not block-level (unlike `comment_panel/1` below) — a task is "who owns
  # getting this whole piece of content done," not feedback on one block.
  #
  # No `<form>` here, same reason `comment_panel/1` avoids one (see its own
  # moduledoc note): this whole section lives inside the page's own
  # `id="page-editor"` form, and HTML doesn't allow nested forms — a nested
  # `<form phx-submit=…>` silently gets dropped by the parser (its child
  # inputs survive, the tag itself vanishes), so `phx-submit` never fires.
  # Each field tracks its own `phx-change` into `@draft`; the submit button
  # is a plain `phx-click` reading that assign server-side.
  def task_list(assigns) do
    ~H"""
    <div class="space-y-2">
      <p :if={@tasks == []} class="text-xs text-base-content/70">
        {gettext("No open tasks.")}
      </p>

      <ul :if={@tasks != []} class="space-y-2">
        <li :for={task <- @tasks} class="rounded border border-base-content/15 p-2 text-xs">
          <div class="flex items-center justify-between gap-2">
            <span class="font-medium">{user_label(task.assignee)}</span>
            <button
              type="button"
              phx-click="task_complete"
              phx-value-id={task.id}
              class="btn-link text-primary-ink hover:underline"
            >
              {gettext("Mark done")}
            </button>
          </div>
          <p :if={task.due_on} class="text-base-content/70">
            {gettext("Due %{date}", date: Date.to_iso8601(task.due_on))}
          </p>
          <%!-- Shown only when this task DISAGREES with the site default
                (#818). An earlier version keyed on the raw field, which was
                silent in the case that most needs saying — a site set to
                "leave open" and a task inheriting it — while labelling a
                `false` task that merely agreed with the site. Asked through
                `TaskSettings` so the precedence rule lives in one module. --%>
          <p
            :if={task_overrides_site?(task, @auto_complete_default)}
            class="text-base-content/70"
          >
            {if task.auto_complete_on_publish,
              do: gettext("Completes when this publishes"),
              else: gettext("Stays open when this publishes")}
          </p>
          <p :if={task.note} class="mt-1 text-base-content/70">{task.note}</p>
        </li>
      </ul>

      <button
        :if={@can_assign? and !@open?}
        type="button"
        phx-click="task_assign_open"
        class="btn btn-sm btn-default"
      >
        {gettext("+ Assign")}
      </button>

      <div
        :if={@can_assign? and @open?}
        class="space-y-2 rounded border border-base-content/15 p-2"
      >
        <select name="task_assignee_id" phx-change="task_draft_change" class="field-select py-1">
          <option value="">{gettext("Assign to…")}</option>
          <option
            :for={{label, id} <- @assignable_users}
            value={id}
            selected={@draft["assignee_id"] == id}
          >
            {label}
          </option>
        </select>
        <input
          type="date"
          name="task_due_on"
          phx-change="task_draft_change"
          value={@draft["due_on"]}
          class="field-input"
        />
        <textarea
          name="task_note"
          phx-change="task_draft_change"
          phx-debounce="blur"
          placeholder={gettext("Note (optional)")}
          class="field-input min-h-16"
        >{@draft["note"]}</textarea>
        <%!-- Three values, not a checkbox (#818): the blank option means "use
              whatever the site is set to", which is different from an explicit
              yes and from an explicit no. A checkbox could only say two of
              those, and would have to pick one to mean "inherit". --%>
        <select
          name="task_auto_complete"
          phx-change="task_draft_change"
          class="field-select py-1"
        >
          <option value="" selected={@draft["auto_complete"] in [nil, ""]}>
            {if @auto_complete_default,
              do: gettext("On publish: complete it (site default)"),
              else: gettext("On publish: leave it open (site default)")}
          </option>
          <option value="true" selected={@draft["auto_complete"] == "true"}>
            {gettext("On publish: always complete it")}
          </option>
          <option value="false" selected={@draft["auto_complete"] == "false"}>
            {gettext("On publish: always leave it open")}
          </option>
        </select>
        <div class="flex justify-end gap-2">
          <button type="button" phx-click="task_assign_close" class="btn btn-sm btn-default">
            {gettext("Cancel")}
          </button>
          <button type="button" phx-click="task_assign_submit" class="btn btn-sm btn-primary">
            {gettext("Assign")}
          </button>
        </div>
      </div>
    </div>
    """
  end

  # An editor who may not publish can still queue an unpublish item (#2474
  # item 2): `ReleaseItem`'s `:add` is open to every org editor, and only an
  # admin takes a release live, so the item is a takedown *request* the admin
  # carries out, not a takedown the editor performs. The option is kept, so a
  # non-publisher has a way to ask for content to come down, and the copy says
  # who acts on it rather than reading like a control that is refused later.
  defp release_item_note(:unpublish, _live?, true),
    do: gettext("Will be unpublished when the release goes live.")

  defp release_item_note(:unpublish, _live?, _may_publish?),
    do: gettext("Takedown requested. An admin unpublishes this when they take the release live.")

  defp release_item_note(_publish, true, _may_publish?),
    do: gettext("Live now. Changes you save go live with the release.")

  defp release_item_note(_publish, _live?, _may_publish?),
    do: gettext("Will be published when the release goes live.")

  attr :item, :map, default: nil
  attr :release, :map, default: nil
  attr :releases, :list, required: true
  attr :draft, :map, required: true
  # A live record's Save holds its changes for the release to publish (#1815).
  attr :live?, :boolean, default: false
  # Whether the viewer may publish and take content down themselves (admin, or
  # editor with Team → Publishing on). Only changes the unpublish copy; see
  # `release_item_note/3`.
  attr :may_publish?, :boolean, default: false

  # Content releases (#500 / #836): which release this record is queued in, or a
  # picker to put it in one — the editor-side half of "add to release", which
  # until now existed only as a bulk action on the content list.
  #
  # No `<form>`, for the reason `task_list/1` and `comment_panel/1` spell out:
  # this renders inside the page's own `id="page-editor"` form, HTML forbids
  # nested forms, and the parser silently drops the tag (keeping its inputs), so
  # `phx-submit` would never fire and the button would appear to do nothing.
  def release_panel(assigns) do
    ~H"""
    <div class="space-y-2">
      <%= if @item do %>
        <div class="rounded border border-base-content/15 p-2 text-xs">
          <p class="font-medium">
            <.link :if={@release} navigate={~p"/editor/releases/#{@release.id}"} class="link">
              {@release.name}
            </.link>
            <span :if={!@release}>{gettext("In a release")}</span>
          </p>
          <p class="mt-1 text-base-content/70">
            {release_item_note(@item.action, @live?, @may_publish?)}
          </p>
          <button
            type="button"
            phx-click="release_remove"
            class="btn-link mt-2 text-primary-ink hover:underline"
          >
            {gettext("Remove from release")}
          </button>
        </div>
      <% else %>
        <p :if={@releases == []} class="text-xs text-base-content/70">
          {gettext("No open releases.")}
          <.link navigate={~p"/editor/releases"} class="link">{gettext("Create one")}</.link>
        </p>

        <div :if={@releases != []} class="space-y-2">
          <select
            name="release_target"
            phx-change="release_draft_change"
            aria-label={gettext("Release")}
            class="field-select py-1"
          >
            <option
              :for={release <- @releases}
              value={release.id}
              selected={@draft["release_id"] == release.id}
            >
              {release.name}
            </option>
          </select>
          <select
            name="release_action"
            phx-change="release_draft_change"
            aria-label={gettext("On go-live")}
            class="field-select py-1"
          >
            <option value="publish" selected={@draft["action"] != "unpublish"}>
              {gettext("Publish on go-live")}
            </option>
            <option value="unpublish" selected={@draft["action"] == "unpublish"}>
              {if @may_publish?,
                do: gettext("Unpublish on go-live"),
                else: gettext("Ask an admin to unpublish on go-live")}
            </option>
          </select>
          <button type="button" phx-click="release_add" class="btn btn-sm btn-default w-full">
            {gettext("Add to release")}
          </button>
        </div>
      <% end %>
    </div>
    """
  end

  attr :comments, :list, required: true

  # Document-level comment threads (#946): findings from an editorial-
  # intelligence reaction with no single block to anchor to
  # (`flag_duplicates`, `suggest_metadata`) land here — `block_id: nil`,
  # grouped by `RouteToBlockThread` the same way a block's comments are.
  # Read-only from a human's side today: automation is the only writer of a
  # `block_id: nil` comment, so there is no compose form, only
  # resolve/unresolve on each thread's root (shared with
  # `KilnCMSWeb.BlockDiscussionComponents.block_discussion/1`'s
  # `comment_resolve`/`comment_unresolve` events, which key on comment id and
  # so work here unchanged).
  #
  # Grouped by thread, not rendered as one flat list: a resolved document-
  # level root starts a fresh thread rather than being reopened
  # (`RouteToBlockThread`'s moduledoc), so a document can carry more than one
  # of these at once, and without grouping a reply to one thread would render
  # indistinguishably next to another thread's root (#1252 review).
  def document_comment_panel(assigns) do
    threads = document_threads(assigns.comments)
    assigns = assign(assigns, :threads, threads)

    ~H"""
    <div class="space-y-4">
      <p :if={@threads == []} class="text-xs text-base-content/70">
        {gettext("No document-level comments.")}
      </p>

      <div :for={thread <- @threads} class="space-y-2">
        <div :for={comment <- thread} class="rounded border border-base-content/15 p-2 text-xs">
          <.comment_card comment={comment} />
        </div>
      </div>
    </div>
    """
  end

  # `comments` arrives sorted oldest-first (`CMS.list_comments_for!`'s
  # `:for_content` action), so each thread's own comment list is already root-
  # first and `List.first/1` is that thread's root — grouping by `thread_id ||
  # id` (a reply's `thread_id` is its root's id; a root's own is nil) sorts
  # threads themselves oldest-root-first too.
  defp document_threads(comments) do
    comments
    |> Enum.filter(&is_nil(&1.block_id))
    |> Enum.group_by(&(&1.thread_id || &1.id))
    |> Map.values()
    |> Enum.sort_by(&hd(&1).inserted_at, DateTime)
  end

  attr :form, :any, required: true
  attr :media, :list, required: true
  attr :current_org, :any, required: true

  # How a shared link to this page will look (#476).
  #
  # The fallbacks here mirror `KilnCMSWeb.ContentController.render_content_body/6`
  # exactly — title falls back to `title`, description and image do **not** fall
  # back at all. A preview that flattered the record by inventing fallbacks
  # delivery doesn't have would be worse than no preview.
  def social_card(assigns) do
    image = AshPhoenix.Form.value(assigns.form, :seo_image)
    title = AshPhoenix.Form.value(assigns.form, :seo_title)
    fallback_title = AshPhoenix.Form.value(assigns.form, :title)

    assigns =
      assigns
      |> assign(:card_image, blank_to_nil(image))
      |> assign(:card_title, blank_to_nil(title) || blank_to_nil(fallback_title))
      |> assign(
        :card_description,
        blank_to_nil(AshPhoenix.Form.value(assigns.form, :seo_description))
      )
      |> assign(:card_host, public_host(assigns.current_org))

    ~H"""
    <div>
      <span class="mb-1 block text-sm font-medium text-base-content">
        {gettext("Social preview")}
      </span>
      <div class="overflow-hidden rounded border border-base-content/15">
        <img
          :if={@card_image}
          src={@card_image}
          alt=""
          class="aspect-[1.91/1] w-full bg-base-200 object-cover"
        />
        <div
          :if={!@card_image}
          class="flex aspect-[1.91/1] w-full items-center justify-center bg-base-200 text-xs text-base-content/70"
        >
          {gettext("No social image")}
        </div>
        <div class="space-y-0.5 border-t border-base-content/10 p-2">
          <p class="text-xs uppercase text-base-content/70">{@card_host}</p>
          <p class="truncate text-sm font-medium">
            {@card_title || gettext("Untitled")}
          </p>
          <p class="line-clamp-2 text-xs text-base-content/70">
            {@card_description || gettext("No description — search engines will write their own.")}
          </p>
        </div>
      </div>
    </div>
    """
  end

  def task_overrides_site?(task, site_default) do
    case KilnCMS.CMS.TaskSettings.describe(task, site_default) do
      {^site_default, _source} -> false
      {_effective, :task} -> true
      {_effective, :site} -> false
    end
  end

  defp public_host(org) do
    case URI.parse(KilnCMSWeb.Tenant.base_url(org)) do
      %URI{host: host} when is_binary(host) -> host
      _ -> ""
    end
  end

  attr :form, :any, required: true
  attr :media, :list, required: true
  # The featured image's row as the LiveView resolved it (`refresh_featured_media`
  # in `ContentEditorLive`), which reaches past the `@media` window to the
  # database. Used only while it still matches the form's value.
  attr :featured_media, :map, default: nil
  # A featured image the type shares across locales, on a translation (#1327,
  # #1860): shown, with no way to pick or remove one here.
  attr :locked, :boolean, default: false

  def featured_image_field(assigns) do
    id = AshPhoenix.Form.value(assigns.form, :featured_image_id)

    assigns =
      assigns
      |> assign(:field, assigns.form[:featured_image_id])
      |> assign(:selected, featured_selected(id, assigns.media, assigns.featured_media))

    ~H"""
    <div>
      <span class="mb-1 block text-sm font-medium text-base-content">
        {gettext("Featured image")}
      </span>
      <input type="hidden" name={@field.name} value={@field.value} />
      <div class="mt-1 flex flex-wrap items-center gap-3">
        <img
          :if={@selected}
          src={@selected.url}
          alt=""
          class="h-16 w-16 rounded border border-base-content/10 object-cover"
        />
        <span class="text-sm text-base-content/70">
          {(@selected && @selected.filename) || gettext("None selected")}
        </span>
        <button
          :if={not @locked}
          type="button"
          phx-click="open_featured_picker"
          class="btn btn-sm btn-default"
        >
          {gettext("Choose from library")}
        </button>
        <button
          :if={@selected && not @locked}
          type="button"
          phx-click="clear_featured"
          class="text-sm text-base-content/70 hover:text-error"
        >
          {gettext("Remove")}
        </button>
      </div>
    </div>
    """
  end

  defp featured_selected(id, _media, _resolved) when id in [nil, ""], do: nil

  defp featured_selected(id, media, resolved) do
    id = to_string(id)

    Enum.find(media, &(to_string(&1.id) == id)) ||
      if(resolved && to_string(resolved.id) == id, do: resolved)
  end

  # Pick-for-comparison toggle on a version-history row.
  #
  # A `<button>` with checkbox semantics rather than an `<input type="checkbox">`:
  # this sits inside the main `<.form>`, where even an unnamed input's change
  # event bubbles up and fires the form's `phx-change` (see the tag filter's note
  # above), which would run validation and mark the draft dirty on every pick.
  attr :pick, :string, required: true
  attr :picked, :boolean, required: true
  attr :label, :string, required: true

  def compare_toggle(assigns) do
    ~H"""
    <button
      type="button"
      role="checkbox"
      aria-checked={to_string(@picked)}
      aria-label={gettext("Compare %{version}", version: @label)}
      phx-click="toggle_compare"
      phx-value-version_id={@pick}
      class={[
        "flex size-4 shrink-0 items-center justify-center rounded border",
        (@picked && "border-primary bg-primary text-primary-content") ||
          "border-base-content/30 hover:border-base-content/60"
      ]}
    >
      <.icon :if={@picked} name="hero-check" class="size-3" />
    </button>
    """
  end

  # Tab strip for the right inspector rail (Theme A). Switching is pure view
  # state; the panels themselves stay mounted (toggled by CSS in render/1).
  # `settings_alert` raises a dot on the Settings tab so validation errors in a
  # hidden panel still get noticed.
  #
  # The kit `.tabs` segmented control with the WAI-ARIA tabs pattern (#1679,
  # the same shape as the Form Builder's, #1680): each tab names the panel it
  # controls (all three stay mounted, so every `aria-controls` resolves), only
  # the selected tab sits in the Tab order, and the shared `TabKeys` hook
  # (assets/js/tab_keys.js) adds Left/Right/Home/End. The panels carry the
  # matching `role="tabpanel"` + `aria-labelledby` (`inspector_panel_attrs/1`).
  attr :tab, :atom, required: true
  attr :settings_alert, :boolean, default: false

  def inspector_tabs(assigns) do
    ~H"""
    <div
      id="inspector-tabs"
      role="tablist"
      aria-label={gettext("Inspector")}
      phx-hook="TabKeys"
      class="tabs flex w-full flex-wrap"
    >
      <button
        :for={
          {id, label, icon, alert} <- [
            {:preview, gettext("Preview"), "hero-eye", false},
            {:settings, gettext("Settings"), "hero-adjustments-horizontal", @settings_alert},
            {:history, gettext("History"), "hero-clock", false}
          ]
        }
        id={"inspector-tab-#{id}"}
        type="button"
        role="tab"
        class="tab flex-1 justify-center"
        aria-selected={to_string(@tab == id)}
        aria-controls={"inspector-panel-#{id}"}
        tabindex={if @tab == id, do: "0", else: "-1"}
        phx-click="switch_inspector_tab"
        phx-value-tab={id}
      >
        <.icon name={icon} class="size-4" />
        <span>{label}</span>
        <span
          :if={alert}
          class="size-1.5 rounded-full bg-error"
          title={gettext("This panel has validation errors")}
        ></span>
      </button>
    </div>
    """
  end

  @doc """
  The ARIA attributes of inspector panel `tab`, as rendered on the root of
  each inspector panel component: `role="tabpanel"`, the `id` its tab's
  `aria-controls` names, `aria-labelledby` back to that tab, and
  `tabindex="0"` so the panel itself is reachable by Tab.
  """
  def inspector_panel_attrs(tab) when tab in [:preview, :settings, :history] do
    [
      id: "inspector-panel-#{tab}",
      role: "tabpanel",
      "aria-labelledby": "inspector-tab-#{tab}",
      # A panel whose first content is not focusable (an empty preview, a
      # one-version history) is still a Tab stop after its tab (APG tabs).
      tabindex: "0"
    ]
  end

  # A titled card inside an inspector panel (Theme A). Replaces the old buried
  # `<details>` accordions with an always-expanded, clearly-labelled section —
  # the panel's tab already gates visibility, so no per-section collapsing.
  attr :title, :string, required: true
  attr :id, :string, default: nil
  # Optional trailing content on the heading row — a status pill or counter that
  # belongs with the title rather than in the body.
  slot :aside
  slot :inner_block, required: true

  def inspector_section(assigns) do
    ~H"""
    <section id={@id} class="rounded-lg border border-base-content/10 p-4">
      <div class="mb-3 flex items-center justify-between gap-2">
        <h3 class="text-xs font-semibold uppercase tracking-wide text-base-content/70">
          {@title}
        </h3>
        <span :if={@aside != []}>{render_slot(@aside)}</span>
      </div>
      <div class="space-y-3">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  # The live preview article (title + rendered blocks). The previewed title is an
  # h2 so the editor keeps a single logical h1 (#174). Each block is a `{id, html}`
  # pair: it renders inside a `.kiln-block` (so it picks up the delivered typography)
  # wrapped in a hover target that reveals an "Edit" jump into the in-context editor
  # focused on that block (Theme C — the preview is a launch point for visual
  # editing). `@html` blocks with a nil id (legacy) render without the jump.
  # The jump is faded out, not `hidden` (#1679): a `display: none` link is out
  # of the Tab order, so the hover-only version was unreachable by keyboard.
  # Now that every block's jump is a Tab stop, each is named by the block's
  # position — a list of identical "Edit" links says nothing about where
  # each one goes.
  attr :form, :any, required: true
  attr :html, :any, required: true
  attr :kind, :atom, required: true
  attr :slug, :string, required: true

  # Part of the record's identity with the slug (#1104): without it the
  # in-context editor has to guess, and refuses to when there are several (#2758).
  attr :locale, :string, required: true

  def preview_article(assigns) do
    ~H"""
    <article class="prose max-w-none space-y-3 rounded border border-base-content/15 p-5">
      <h2 class="text-2xl font-bold break-words">{@form[:title].value}</h2>
      <div
        :for={{{id, html}, i} <- Enum.with_index(@html, 1)}
        class="group relative -mx-2 rounded px-2 transition hover:bg-base-200/40"
      >
        <div class="kiln-block">{html}</div>
        <.link
          :if={id}
          navigate={~p"/editor/site/#{@kind}/#{@slug}?#{[locale: @locale, focus: id]}"}
          class="absolute right-1 top-1 z-10 inline-flex items-center gap-1 rounded bg-base-100/95 px-1.5 py-0.5 text-xs font-medium text-base-content no-underline opacity-0 shadow ring-1 ring-base-content/10 transition-opacity group-hover:opacity-100 focus-visible:opacity-100 focus-visible:outline-2 focus-visible:outline-primary pointer-coarse:px-2.5 pointer-coarse:py-1.5 pointer-coarse:opacity-100"
          title={gettext("Edit this block on the page")}
          aria-label={gettext("Edit block %{n} on the page", n: i)}
        >
          <.icon name="hero-pencil-square" class="size-3" />{gettext("Edit")}
        </.link>
      </div>
    </article>
    """
  end
end
