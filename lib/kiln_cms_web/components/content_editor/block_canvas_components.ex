defmodule KilnCMSWeb.ContentEditor.BlockCanvasComponents do
  @moduledoc """
  Per-block editor bodies for the content editor's block canvas (#1311): the
  slash-command block inserter, the DSL-metadata-driven generic field editor,
  the repeating-row editor (faq/how_to/accordion), and the video, audio,
  gallery and columns editors. Moved verbatim from
  `KilnCMSWeb.ContentEditorLive`; events stay untargeted, so they keep
  landing on the enclosing LiveView.
  """

  use KilnCMSWeb, :html

  import KilnCMSWeb.ContentEditor.BlockParams,
    only: [
      block_member: 1,
      block_type_string: 1,
      item_row_maps: 1,
      nested_field_value: 2,
      nested_fields_for: 1
    ]

  import KilnCMSWeb.ContentEditor.Shared

  alias KilnCMSWeb.ContentEditor.BlockParams
  alias KilnCMSWeb.ContentEditor.Localization

  attr :block_types, :list, required: true
  attr :id, :string, default: "block-inserter"

  attr :anchor, :string,
    default: nil,
    doc: "insert anchor: a block id, \"start\", or nil (append)"

  attr :compact, :boolean, default: false, doc: "slim inline \"+\" trigger vs the full button"
  attr :global_key, :boolean, default: false, doc: "this instance owns the global \"/\" shortcut"

  # Notion-style slash-command block inserter (#29). The trigger button (or the
  # `/` shortcut, handled by the `BlockInserter` JS hook) opens a filterable,
  # keyboard-navigable menu listing every registered block type. Each option is a
  # real `add_block` button, so it works without JS and is directly testable;
  # the hook layers on filtering, arrow-key navigation, and ARIA wiring.
  #
  # Rendered once as the main "Add block" trigger (append) and again inline in
  # each block card as a compact "+" (B2 inline insertion). `after` rides along on
  # every option so the same menu can append or insert at a gap; only the main
  # instance owns the global "/" shortcut (`global_key`) so inline copies don't
  # all fire at once.
  #
  # The hook owns every attribute it toggles: the menu's and each filtered
  # option's `hidden`, `aria-expanded`, `aria-selected` and
  # `aria-activedescendant`. The `phx-mounted` `JS.ignore_attributes/1` on
  # each one tells LiveView to leave them be. Without it, a patch put back the
  # server's closed menu (#2133): the inline copies sit inside each block card,
  # which the autosave's form rebuild re-renders, so an autosave landing while
  # the author typed in the filter hid the menu under them. The hidden input
  # lost focus, the patch then reset its value, and the rest of the word went
  # to <body>.
  def block_inserter(assigns) do
    assigns =
      assigns
      |> assign(:keep_hidden, JS.ignore_attributes(["hidden"]))
      |> assign(:keep_expanded, JS.ignore_attributes(["aria-expanded"]))

    ~H"""
    <div
      id={@id}
      phx-hook="BlockInserter"
      data-inserter-global={@global_key && "true"}
      class="relative"
    >
      <button
        :if={!@compact}
        type="button"
        data-inserter-trigger
        aria-haspopup="listbox"
        aria-expanded="false"
        phx-mounted={@keep_expanded}
        aria-controls={"#{@id}-list"}
        class="btn btn-sm btn-default"
      >
        <.icon name="hero-plus" class="size-4" />
        {gettext("Add block")}
        <kbd class="kbd">/</kbd>
      </button>
      <button
        :if={@compact}
        type="button"
        data-inserter-trigger
        aria-haspopup="listbox"
        aria-expanded="false"
        phx-mounted={@keep_expanded}
        aria-controls={"#{@id}-list"}
        aria-label={gettext("Insert block here")}
        class="group/ins flex w-full items-center gap-2 py-1 text-base-content/70 hover:text-base-content"
      >
        <span class="h-px flex-1 bg-current opacity-30 transition group-hover/ins:opacity-60"></span>
        <span class="inline-flex items-center gap-1 text-xs">
          <.icon name="hero-plus-circle" class="size-4" />{gettext("Insert")}
        </span>
        <span class="h-px flex-1 bg-current opacity-30 transition group-hover/ins:opacity-60"></span>
      </button>

      <div
        data-inserter-menu
        hidden
        phx-mounted={@keep_hidden}
        class="absolute left-0 z-20 mt-1 w-72 rounded-lg border border-base-content/15 bg-base-100 p-1 shadow-lg"
      >
        <div class="p-1">
          <input
            type="text"
            data-inserter-search
            role="combobox"
            aria-autocomplete="list"
            aria-expanded="true"
            aria-controls={"#{@id}-list"}
            phx-mounted={JS.ignore_attributes(["aria-activedescendant"])}
            placeholder={gettext("Filter blocks…")}
            class="field-input px-2 py-1 text-sm"
          />
        </div>

        <ul
          id={"#{@id}-list"}
          data-inserter-list
          role="listbox"
          aria-label={gettext("Insert block")}
          class="max-h-72 overflow-y-auto"
        >
          <li
            :for={bt <- @block_types}
            role="presentation"
            data-inserter-option
            data-label={bt.label}
            phx-mounted={@keep_hidden}
          >
            <button
              type="button"
              id={"#{@id}-item-#{bt.type}"}
              role="option"
              aria-selected="false"
              phx-mounted={JS.ignore_attributes(["aria-selected"])}
              tabindex="-1"
              phx-click="add_block"
              phx-value-type={bt.type}
              phx-value-after={@anchor}
              data-inserter-item
              class="flex w-full items-start gap-2 rounded px-2 py-1.5 text-left text-sm hover:bg-base-200 aria-selected:bg-base-200"
            >
              <.icon name={bt.icon} class="mt-0.5 size-5 shrink-0 opacity-70" />
              <span class="min-w-0">
                <span class="block font-medium">{bt.label}</span>
                <span class="block truncate text-xs opacity-70">{bt.description}</span>
              </span>
            </button>
          </li>
        </ul>

        <p data-inserter-empty hidden phx-mounted={@keep_hidden} class="px-3 py-2 text-sm opacity-70">
          {gettext("No blocks match.")}
        </p>
      </div>
    </div>
    """
  end

  # The first string/rich_text field — the block's primary text field.
  defp primary_field_name(nil), do: nil

  defp primary_field_name(module) do
    module
    |> Kiln.Block.Info.fields()
    |> Enum.find_value(fn f -> f.type in [:string, :rich_text] && f.name end)
  end

  # The scalar DSL fields a role may edit (field-level policy, Phase J), excluding
  # types with bespoke UIs (rich_text/map/reference/array).
  # Fields resolved by the server, not typed by a person. They are ordinary
  # block scalars — so without this the generic editor offers each of them as a
  # free-text box, which is how `thumbnail_url` (an `<img src>` on the public
  # page) and `resolved_at` (a machine timestamp) became editable in the first
  # draft of #489. The write path filters them anyway; this stops the editor
  # inviting the attempt.
  @server_resolved_fields [
    :title,
    :author_name,
    :provider_name,
    :thumbnail_url,
    :resolved_url,
    :resolved_at
  ]

  defp editable_scalar_fields(module, role) do
    server_resolved = if module == KilnCMS.Blocks.Embed, do: @server_resolved_fields, else: []

    module
    |> Kiln.Block.Info.fields()
    |> Enum.reject(fn field ->
      field.type in [:rich_text, :map, :reference] or match?({:array, _}, field.type) or
        field.name in server_resolved
    end)
    |> Enum.filter(&Kiln.Block.Policy.can_edit_field?(module, &1.name, role))
  end

  defp locked_checkbox?(localization, module, field),
    do:
      dsl_input_type(field.type) == "checkbox" and
        Localization.locked?(localization, {:block, module, field.name})

  defp dsl_input_type(:integer), do: "number"
  defp dsl_input_type(:boolean), do: "checkbox"
  defp dsl_input_type(_type), do: "text"

  # Per-block editor body for non-rich-text/non-image blocks: labeled inputs bound
  # directly to the union member's typed attributes (Kiln v2 native-union editor).
  # The primary text field is a textarea; the rest render by their declared type.
  # Every text and number input carries its own collab field-lock (#4025), keyed
  # by its form name; a checkbox has none. Role-filtered by field-level policy.
  attr :bf, :any, required: true
  attr :role, :atom, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true

  # Field-level localization (#1327): a `localized: :shared` field is
  # read-only on a translation, and an empty `localized: :fallback` field
  # shows what it inherits. Inactive by default, which renders as before.
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def dsl_block_fields(assigns) do
    module = block_member(assigns.bf)

    assigns =
      assigns
      |> assign(:module, module)
      |> assign(:block_id, assigns.bf[:id].value)
      |> assign(:localization, assigns.localization || Localization.inactive())
      |> assign(:primary, primary_field_name(module))
      |> assign(:fields, editable_scalar_fields(module, assigns.role))

    ~H"""
    <div class="space-y-2">
      <p :if={@fields == []} class="text-sm text-base-content/70">
        {gettext("Section break — no editable fields.")}
      </p>

      <div :for={field <- @fields}>
        <.lockable_field
          :if={dsl_input_type(field.type) != "checkbox"}
          name={@bf[field.name].name}
          locked_fields={@locked_fields}
          cursors={@cursors}
        >
          <.input
            field={@bf[field.name]}
            type={if field.name == @primary, do: "textarea", else: dsl_input_type(field.type)}
            label={dsl_label(field.name)}
            hint={field.description}
            readonly={
              field_locked?(@locked_fields, @bf[field.name].name) or
                Localization.locked?(@localization, {:block, @module, field.name})
            }
            placeholder={
              Localization.placeholder(@localization, {:block, @module, field.name, @block_id})
            }
            {field_attrs(@bf[field.name].name)}
          />
        </.lockable_field>

        <.input
          :if={
            dsl_input_type(field.type) == "checkbox" and
              not locked_checkbox?(@localization, @module, field)
          }
          field={@bf[field.name]}
          type="checkbox"
          label={dsl_label(field.name)}
          hint={field.description}
        />
        <%!-- A checkbox ignores `readonly`, so a shared boolean on a
              translation (#1860) is disabled instead. A disabled control is
              not submitted, so the stored value rides in a hidden input. --%>
        <div :if={locked_checkbox?(@localization, @module, field)}>
          <input
            type="hidden"
            name={@bf[field.name].name}
            value={to_string(Phoenix.HTML.Form.normalize_value("checkbox", @bf[field.name].value))}
          />
          <.input
            field={@bf[field.name]}
            type="checkbox"
            label={dsl_label(field.name)}
            hint={field.description}
            disabled
          />
        </div>
        <Localization.localization_note
          localization={@localization}
          field={{:block, @module, field.name}}
          kind={@kind}
          inherited={Localization.inherited(@localization, {:block, @module, field.name, @block_id})}
        />
      </div>
    </div>
    """
  end

  # ── Field-level localization for the media blocks (#2270) ───────────────────

  # `image`, `video` and `audio` have bespoke editors rather than going through
  # `dsl_block_fields/1`, so they ask the same `Localization` helpers it does:
  # a `:shared` field is read-only on a translation (its pickers disabled), an
  # empty `:fallback` one shows what it inherits. A core block declares nothing
  # itself; a site opts in with `config :kiln_cms, :i18n, block_fields: ...`.
  defp assign_block_localization(assigns) do
    assigns
    |> assign(:module, block_member(assigns.bf))
    |> assign(:block_id, assigns.bf[:id].value)
    |> assign(:localization, assigns.localization || Localization.inactive())
  end

  defp block_locked?(localization, module, name),
    do: Localization.locked?(localization, {:block, module, name})

  defp block_any_locked?(localization, module, names),
    do: Enum.any?(names, &block_locked?(localization, module, &1))

  # One note for a group of picker-written fields: the first one that is not
  # per-locale, so a block that shares all of them says so once.
  defp picker_note_field(localization, module, names),
    do:
      Enum.find(names, fn name ->
        Localization.mode(localization, {:block, module, name}) != :localized
      end)

  attr :localization, :map, required: true
  attr :module, :atom, required: true
  attr :name, :atom, default: nil
  attr :block_id, :any, required: true
  attr :kind, :any, default: nil

  defp block_field_note(assigns) do
    ~H"""
    <Localization.localization_note
      :if={@name}
      localization={@localization}
      field={{:block, @module, @name}}
      kind={@kind}
      inherited={Localization.inherited(@localization, {:block, @module, @name, @block_id})}
    />
    """
  end

  # A text input of a media block, with its field lock, its localization
  # read-only state, inherited placeholder and note.
  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true
  attr :name, :atom, required: true
  attr :label, :string, required: true
  attr :placeholder, :string, default: nil
  attr :localization, :map, required: true
  attr :module, :atom, required: true
  attr :block_id, :any, required: true
  attr :kind, :any, default: nil

  defp block_input(assigns) do
    ~H"""
    <.lockable_field name={@bf[@name].name} locked_fields={@locked_fields} cursors={@cursors}>
      <.input
        field={@bf[@name]}
        label={@label}
        readonly={
          field_locked?(@locked_fields, @bf[@name].name) or
            block_locked?(@localization, @module, @name)
        }
        placeholder={
          Localization.placeholder(@localization, {:block, @module, @name, @block_id}) ||
            @placeholder
        }
        {field_attrs(@bf[@name].name)}
      />
    </.lockable_field>
    <.block_field_note
      localization={@localization}
      module={@module}
      name={@name}
      block_id={@block_id}
      kind={@kind}
    />
    """
  end

  # A checkbox ignores `readonly`, so a shared boolean on a translation is
  # disabled instead (#1860); a disabled control is not submitted, so the
  # stored value rides in a hidden input, as in `dsl_block_fields/1`.
  attr :bf, :any, required: true
  attr :name, :atom, required: true
  attr :label, :string, required: true
  attr :localization, :map, required: true
  attr :module, :atom, required: true
  attr :block_id, :any, required: true
  attr :kind, :any, default: nil

  defp block_checkbox(assigns) do
    ~H"""
    <div :if={not block_locked?(@localization, @module, @name)}>
      <.input field={@bf[@name]} type="checkbox" label={@label} />
      <.block_field_note
        localization={@localization}
        module={@module}
        name={@name}
        block_id={@block_id}
        kind={@kind}
      />
    </div>
    <div :if={block_locked?(@localization, @module, @name)}>
      <input
        type="hidden"
        name={@bf[@name].name}
        value={to_string(Phoenix.HTML.Form.normalize_value("checkbox", @bf[@name].value))}
      />
      <.input field={@bf[@name]} type="checkbox" label={@label} disabled />
      <.block_field_note
        localization={@localization}
        module={@module}
        name={@name}
        block_id={@block_id}
        kind={@kind}
      />
    </div>
    """
  end

  # The image block's editor: a preview, the library picker, the URL, alt text
  # and caption.
  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def image_editor(assigns) do
    assigns = assign_block_localization(assigns)

    ~H"""
    <div class="space-y-2">
      <img
        :if={safe_preview_src(@bf[:url].value)}
        src={safe_preview_src(@bf[:url].value)}
        alt=""
        class="max-h-40 rounded border border-base-content/10"
      />
      <input type="hidden" name={@bf[:media_id].name} value={@bf[:media_id].value} />
      <div class="flex items-center gap-2">
        <button
          type="button"
          phx-click="open_picker"
          phx-value-bid={@bf[:id].value}
          disabled={block_any_locked?(@localization, @module, [:media_id, :url])}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-photo" class="size-4" />{gettext("Choose from library")}
        </button>
      </div>
      <.block_field_note
        localization={@localization}
        module={@module}
        name={picker_note_field(@localization, @module, [:media_id, :url])}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:url}
        label={gettext("Image URL")}
        placeholder={gettext("…or paste a URL")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:alt}
        label={gettext("Alt text")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:caption}
        label={gettext("Caption")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
    </div>
    """
  end

  # ── Repeating two-field row editor (faq / how_to / accordion) ───────────────

  # Repeatable two-field rows bound straight into the union member's
  # `{:array, :map}` param (`…[items][0][question]`); `normalize_block_items`
  # turns the indexed maps back into lists on validate/save. The hidden
  # sentinel keeps the param present when every row is removed, so deleting
  # the last row actually clears the stored list.
  #
  # Written for the GEO blocks (#357) and generalized when the accordion arrived
  # (#482) — three blocks, one shape: a label and a body per row. The `case`
  # below has no fallback on purpose: a block wired into `@row_editor_types`
  # without a spec here should fail loudly at render rather than draw an empty
  # box the editor cannot use.
  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true

  def item_rows_editor(assigns) do
    {field, key_a, key_b, label_a, label_b, add_label} =
      case block_type_string(assigns.bf) do
        "faq" ->
          {:items, "question", "answer", gettext("Question"), gettext("Answer"),
           gettext("Add question")}

        "how_to" ->
          {:steps, "name", "text", gettext("Step label (optional)"), gettext("Instruction"),
           gettext("Add step")}

        "accordion" ->
          {:panels, "title", "content", gettext("Panel title"), gettext("Panel content"),
           gettext("Add panel")}
      end

    assigns =
      assigns
      |> assign(:field, field)
      |> assign(:name, assigns.bf[field].name)
      |> assign(:items, item_row_maps(assigns.bf[field].value))
      |> assign(:key_a, key_a)
      |> assign(:key_b, key_b)
      |> assign(:label_a, label_a)
      |> assign(:label_b, label_b)
      |> assign(:add_label, add_label)

    ~H"""
    <div class="mt-2 space-y-2">
      <input type="hidden" name={"#{@name}[_sentinel]"} value="" />

      <div
        :for={{item, i} <- Enum.with_index(@items)}
        class="flex items-start gap-2 rounded border border-base-content/10 p-2"
      >
        <div class="grow space-y-2">
          <%!-- Each control is wrapped in its visible label, so the label names
                it (and a click on it focuses it) without an id to keep unique
                across rows. --%>
          <.lockable_field
            name={"#{@name}[#{i}][#{@key_a}]"}
            locked_fields={@locked_fields}
            cursors={@cursors}
          >
            <label class="block space-y-1">
              <span class="text-xs font-medium text-base-content/70">{@label_a}</span>
              <input
                type="text"
                name={"#{@name}[#{i}][#{@key_a}]"}
                value={item[@key_a]}
                placeholder={@label_a}
                aria-label={@label_a}
                readonly={field_locked?(@locked_fields, "#{@name}[#{i}][#{@key_a}]")}
                {field_attrs("#{@name}[#{i}][#{@key_a}]")}
                class="field-input w-full text-sm"
              />
            </label>
          </.lockable_field>
          <.lockable_field
            name={"#{@name}[#{i}][#{@key_b}]"}
            locked_fields={@locked_fields}
            cursors={@cursors}
          >
            <label class="block space-y-1">
              <span class="text-xs font-medium text-base-content/70">{@label_b}</span>
              <textarea
                name={"#{@name}[#{i}][#{@key_b}]"}
                placeholder={@label_b}
                aria-label={@label_b}
                rows="2"
                readonly={field_locked?(@locked_fields, "#{@name}[#{i}][#{@key_b}]")}
                {field_attrs("#{@name}[#{i}][#{@key_b}]")}
                class="field-input w-full text-sm"
              >{item[@key_b]}</textarea>
            </label>
          </.lockable_field>
        </div>
        <button
          type="button"
          phx-click="item_row_remove"
          phx-value-index={@bf.index}
          phx-value-field={@field}
          phx-value-item={i}
          aria-label={gettext("Remove row")}
          class="btn btn-ghost btn-sm mt-1 p-0.5 hover:text-error"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>

      <button
        type="button"
        phx-click="item_row_add"
        phx-value-index={@bf.index}
        phx-value-field={@field}
        class="btn btn-sm btn-default"
      >
        <.icon name="hero-plus" class="size-4" />{@add_label}
      </button>
    </div>
    """
  end

  # ── Declared row editor (`item_keys:`) ──────────────────────────────────────

  # The generic form of `item_rows_editor/1`, for any block whose
  # `{:array, :map}` field declares `item_keys:` (`Kiln.Block.Info.item_keys/1`)
  # — which is how a plugin block's table-like field gets an editor without a
  # core edit. One row per item, one text input per key in declared order,
  # bound into `…[field][i][key]` exactly as the core rows are, so
  # `normalize_item_rows/1` and the `item_row_add`/`item_row_remove` events
  # serve both (`BlockParams.row_field?/2` gates the events per block type).
  # Renders nothing for a block with no declared row fields.
  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true

  def declared_rows_editor(assigns) do
    assigns =
      assign(
        assigns,
        :specs,
        for {field, keys} <- BlockParams.declared_row_fields(block_type_string(assigns.bf)) do
          form_field = assigns.bf[String.to_existing_atom(field)]

          %{
            field: field,
            keys: keys,
            name: form_field.name,
            items: item_row_maps(form_field.value)
          }
        end
      )

    ~H"""
    <fieldset :for={spec <- @specs} class="mt-2 space-y-2" data-row-field={spec.field}>
      <legend class="text-xs font-semibold text-base-content/70">{dsl_label(spec.field)}</legend>
      <input type="hidden" name={"#{spec.name}[_sentinel]"} value="" />

      <div
        :for={{item, i} <- Enum.with_index(spec.items)}
        class="flex items-start gap-2 rounded border border-base-content/10 p-2"
      >
        <div class="grid grow gap-2 sm:grid-cols-2">
          <.lockable_field
            :for={{key, name} <- Enum.map(spec.keys, &{&1, "#{spec.name}[#{i}][#{&1}]"})}
            name={name}
            locked_fields={@locked_fields}
            cursors={@cursors}
          >
            <label class="block space-y-1">
              <span class="text-xs font-medium text-base-content/70">{dsl_label(key)}</span>
              <input
                type="text"
                name={name}
                value={item[key]}
                aria-label={dsl_label(key)}
                readonly={field_locked?(@locked_fields, name)}
                {field_attrs(name)}
                class="field-input w-full text-sm"
              />
            </label>
          </.lockable_field>
        </div>
        <button
          type="button"
          phx-click="item_row_remove"
          phx-value-index={@bf.index}
          phx-value-field={spec.field}
          phx-value-item={i}
          aria-label={gettext("Remove row")}
          class="btn btn-ghost btn-sm mt-1 p-0.5 hover:text-error"
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>

      <button
        type="button"
        phx-click="item_row_add"
        phx-value-index={@bf.index}
        phx-value-field={spec.field}
        class="btn btn-sm btn-default"
      >
        <.icon name="hero-plus" class="size-4" />{gettext("Add row")}
      </button>
    </fieldset>
    """
  end

  # ── gallery editor (#482) ───────────────────────────────────────────────────

  # One row per image: thumbnail, alt, caption, reorder, remove. Rows bind into
  # the `images` `{:array, :map}` param exactly as the row editor above binds
  # `items`/`steps`/`panels`, so `normalize_item_rows/1` flattens them the same
  # way and there is no parallel socket state to keep in sync.
  #
  # Reordering is offered twice on purpose. Dragging is the fast path; the
  # up/down buttons are the one that works from a keyboard, on a touch screen,
  # and with a screen reader — the same pairing `move_block/2` gives the
  # top-level list, and the reason it is not a "nice to have" is that a gallery
  # is *only* an ordering: an editor who cannot reorder it cannot use it.
  # The video block's editor (#494). Three library picks (the media, a poster,
  # a caption track), each writing a hidden `media_id`-shaped field, plus the
  # display metadata and the two playback flags.
  #
  # Every picked id is carried in a hidden input rather than re-derived on
  # save: the block's params round-trip through `AshPhoenix.Form`, and a field
  # with no input in the DOM is a field the next `validate` drops.
  #
  # Field-level localization (#2270): a video field a site marks `:shared` is
  # read-only on a translation (and the pickers that write it are disabled),
  # an empty `:fallback` one shows what it inherits. Inactive by default.
  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def video_editor(assigns) do
    assigns = assign_block_localization(assigns)

    ~H"""
    <div class="space-y-2">
      <input type="hidden" name={@bf[:media_id].name} value={@bf[:media_id].value} />
      <input type="hidden" name={@bf[:poster_media_id].name} value={@bf[:poster_media_id].value} />
      <input
        type="hidden"
        name={@bf[:captions_media_id].name}
        value={@bf[:captions_media_id].value}
      />
      <input
        type="hidden"
        name={@bf[:duration_seconds].name}
        value={@bf[:duration_seconds].value}
      />
      <%!-- `poster_url` (an externally-hosted poster, the counterpart of the
            `url` field below) has no visible input: the picker is the only way
            to set a poster from this screen, and a second URL box next to it
            would be one more thing to explain than it is worth. It still needs
            a hidden input, because a field with no input in the DOM is a field
            the next `validate` DROPS — without this, opening any page whose
            video block was written through the headless API would silently
            erase its poster. The two captions text fields below are visible
            only when a track is picked, and carry hidden twins for exactly the
            same reason when they aren't. --%>
      <input type="hidden" name={@bf[:poster_url].name} value={@bf[:poster_url].value} />
      <input
        :if={@bf[:captions_media_id].value in [nil, ""]}
        type="hidden"
        name={@bf[:captions_label].name}
        value={@bf[:captions_label].value}
      />
      <input
        :if={@bf[:captions_media_id].value in [nil, ""]}
        type="hidden"
        name={@bf[:captions_lang].name}
        value={@bf[:captions_lang].value}
      />

      <%!-- The real player, not a still: the point of picking a video in the
            editor is confirming you picked the right one, and a filename does
            not tell you that. Streams through the authorized route, so a gated
            item previews here exactly as it will on the page. --%>
      <video
        :if={@bf[:media_id].value not in [nil, ""]}
        id={"video-preview-#{@bf[:id].value}"}
        src={~p"/media/#{@bf[:media_id].value}/stream"}
        controls
        playsinline
        preload="metadata"
        class="max-h-48 w-full rounded bg-black"
      />

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          phx-click="open_av_picker"
          phx-value-bid={@bf[:id].value}
          phx-value-field="media"
          disabled={block_any_locked?(@localization, @module, [:media_id, :url])}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-film" class="size-4" />{gettext("Choose video")}
        </button>
        <button
          type="button"
          phx-click="open_av_picker"
          phx-value-bid={@bf[:id].value}
          phx-value-field="poster"
          disabled={block_any_locked?(@localization, @module, [:poster_media_id, :poster_url])}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-photo" class="size-4" />{if @bf[:poster_media_id].value in [
                                                          nil,
                                                          ""
                                                        ],
                                                        do: gettext("Add poster"),
                                                        else: gettext("Change poster")}
        </button>
        <button
          type="button"
          phx-click="open_av_picker"
          phx-value-bid={@bf[:id].value}
          phx-value-field="captions"
          disabled={block_any_locked?(@localization, @module, [:captions_media_id])}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-language" class="size-4" />{if @bf[:captions_media_id].value in [
                                                             nil,
                                                             ""
                                                           ],
                                                           do: gettext("Add captions"),
                                                           else: gettext("Change captions")}
        </button>
      </div>

      <%!-- Not a validation error — a video with no captions still publishes.
            It is the one accessibility fact about this block an editor cannot
            see by looking at it, so it is stated where the decision is made
            rather than in a report nobody opens. --%>
      <p
        :if={@bf[:media_id].value not in [nil, ""] and @bf[:captions_media_id].value in [nil, ""]}
        class="flex items-start gap-1 text-xs text-warning"
      >
        <.icon name="hero-exclamation-triangle" class="mt-px size-3.5 shrink-0" />
        <span>
          {gettext("No captions — this video isn't available to deaf and hard-of-hearing readers.")}
        </span>
      </p>

      <.block_field_note
        localization={@localization}
        module={@module}
        name={
          picker_note_field(@localization, @module, [
            :media_id,
            :url,
            :poster_media_id,
            :poster_url,
            :captions_media_id
          ])
        }
        block_id={@block_id}
        kind={@kind}
      />

      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:url}
        label={gettext("Video URL")}
        placeholder={gettext("…or paste a URL to a video hosted elsewhere")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:title}
        label={gettext("Title")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:caption}
        label={gettext("Caption")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <div :if={@bf[:captions_media_id].value not in [nil, ""]} class="grid grid-cols-2 gap-2">
        <.block_input
          bf={@bf}
          locked_fields={@locked_fields}
          cursors={@cursors}
          name={:captions_label}
          label={gettext("Captions label")}
          localization={@localization}
          module={@module}
          block_id={@block_id}
          kind={@kind}
        />
        <.block_input
          bf={@bf}
          locked_fields={@locked_fields}
          cursors={@cursors}
          name={:captions_lang}
          label={gettext("Captions language")}
          placeholder="en"
          localization={@localization}
          module={@module}
          block_id={@block_id}
          kind={@kind}
        />
      </div>
      <div class="flex flex-wrap gap-4">
        <%!-- The label says "muted" because the rendered element always is:
              browsers refuse to autoplay a video with sound, so offering the
              two as separate choices would offer one that does nothing. --%>
        <.block_checkbox
          bf={@bf}
          name={:autoplay}
          label={gettext("Autoplay (muted)")}
          localization={@localization}
          module={@module}
          block_id={@block_id}
          kind={@kind}
        />
        <.block_checkbox
          bf={@bf}
          name={:loop}
          label={gettext("Loop")}
          localization={@localization}
          module={@module}
          block_id={@block_id}
          kind={@kind}
        />
      </div>
    </div>
    """
  end

  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def audio_editor(assigns) do
    assigns = assign_block_localization(assigns)

    ~H"""
    <div class="space-y-2">
      <input type="hidden" name={@bf[:media_id].name} value={@bf[:media_id].value} />
      <input
        type="hidden"
        name={@bf[:duration_seconds].name}
        value={@bf[:duration_seconds].value}
      />

      <audio
        :if={@bf[:media_id].value not in [nil, ""]}
        id={"audio-preview-#{@bf[:id].value}"}
        src={~p"/media/#{@bf[:media_id].value}/stream"}
        controls
        preload="metadata"
        class="w-full"
      />

      <div class="flex items-center gap-2">
        <button
          type="button"
          phx-click="open_av_picker"
          phx-value-bid={@bf[:id].value}
          phx-value-field="media"
          disabled={block_any_locked?(@localization, @module, [:media_id, :url])}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-musical-note" class="size-4" />{gettext("Choose audio")}
        </button>
      </div>

      <.block_field_note
        localization={@localization}
        module={@module}
        name={picker_note_field(@localization, @module, [:media_id, :url])}
        block_id={@block_id}
        kind={@kind}
      />

      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:url}
        label={gettext("Audio URL")}
        placeholder={gettext("…or paste a URL to audio hosted elsewhere")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:title}
        label={gettext("Title")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_input
        bf={@bf}
        locked_fields={@locked_fields}
        cursors={@cursors}
        name={:caption}
        label={gettext("Caption")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
      <.block_checkbox
        bf={@bf}
        name={:loop}
        label={gettext("Loop")}
        localization={@localization}
        module={@module}
        block_id={@block_id}
        kind={@kind}
      />
    </div>
    """
  end

  attr :bf, :any, required: true
  attr :locked_fields, :any, required: true
  attr :cursors, :any, required: true

  def gallery_editor(assigns) do
    assigns =
      assigns
      |> assign(:name, assigns.bf[:images].name)
      |> assign(:images, item_row_maps(assigns.bf[:images].value))
      |> assign(:bid, assigns.bf[:id].value)

    ~H"""
    <div class="mt-2 space-y-2">
      <%!-- Keeps the param present when the last image is removed, so clearing a
            gallery actually clears the stored list rather than leaving the old
            one untouched. Same trick as the row editor. --%>
      <input type="hidden" name={"#{@name}[_sentinel]"} value="" />

      <%!-- The gallery draws its own fields, so it is excluded from
            `dsl_block_fields/1` — which means anything not rendered here is
            unreachable from the editor entirely. `title` is one of them. --%>
      <.lockable_field name={@bf[:title].name} locked_fields={@locked_fields} cursors={@cursors}>
        <.input
          field={@bf[:title]}
          label={gettext("Heading (optional)")}
          readonly={field_locked?(@locked_fields, @bf[:title].name)}
          {field_attrs(@bf[:title].name)}
        />
      </.lockable_field>

      <.input
        field={@bf[:layout]}
        type="select"
        label={gettext("Layout")}
        options={gallery_layout_options()}
      />

      <div
        :if={@images != []}
        id={"gallery-#{@bid}"}
        phx-hook="GallerySortable"
        data-block-id={@bid}
        class="space-y-2"
      >
        <div
          :for={{image, i} <- Enum.with_index(@images)}
          data-image-row={i}
          class="flex items-start gap-2 rounded border border-base-content/10 p-2"
        >
          <button
            type="button"
            data-image-handle
            aria-hidden="true"
            tabindex="-1"
            class="mt-1 cursor-grab active:cursor-grabbing text-base-content/70"
          >
            <.icon name="hero-bars-2" class="size-4" />
          </button>

          <img
            :if={safe_preview_src(image["url"])}
            src={safe_preview_src(image["url"])}
            alt=""
            class="size-16 shrink-0 rounded border border-base-content/10 object-cover"
          />

          <div class="grow space-y-1">
            <input type="hidden" name={"#{@name}[#{i}][url]"} value={image["url"]} />
            <input type="hidden" name={"#{@name}[#{i}][media_id]"} value={image["media_id"]} />
            <.lockable_field
              name={"#{@name}[#{i}][alt]"}
              locked_fields={@locked_fields}
              cursors={@cursors}
            >
              <input
                type="text"
                name={"#{@name}[#{i}][alt]"}
                value={image["alt"]}
                placeholder={gettext("Alt text — leave blank only if decorative")}
                aria-label={gettext("Alt text")}
                readonly={field_locked?(@locked_fields, "#{@name}[#{i}][alt]")}
                {field_attrs("#{@name}[#{i}][alt]")}
                class="field-input px-2 py-1 text-sm"
              />
            </.lockable_field>
            <.lockable_field
              name={"#{@name}[#{i}][caption]"}
              locked_fields={@locked_fields}
              cursors={@cursors}
            >
              <input
                type="text"
                name={"#{@name}[#{i}][caption]"}
                value={image["caption"]}
                placeholder={gettext("Caption (optional)")}
                aria-label={gettext("Caption")}
                readonly={field_locked?(@locked_fields, "#{@name}[#{i}][caption]")}
                {field_attrs("#{@name}[#{i}][caption]")}
                class="field-input px-2 py-1 text-sm"
              />
            </.lockable_field>
          </div>

          <div class="flex flex-col">
            <button
              type="button"
              phx-click="gallery_move"
              phx-value-bid={@bid}
              phx-value-item={i}
              phx-value-dir="up"
              disabled={i == 0}
              aria-label={gettext("Move image up")}
              class="btn btn-ghost btn-sm p-0.5"
            >
              <.icon name="hero-chevron-up" class="size-4" />
            </button>
            <button
              type="button"
              phx-click="gallery_move"
              phx-value-bid={@bid}
              phx-value-item={i}
              phx-value-dir="down"
              disabled={i == length(@images) - 1}
              aria-label={gettext("Move image down")}
              class="btn btn-ghost btn-sm p-0.5"
            >
              <.icon name="hero-chevron-down" class="size-4" />
            </button>
            <button
              type="button"
              phx-click="gallery_remove"
              phx-value-bid={@bid}
              phx-value-item={i}
              aria-label={gettext("Remove image")}
              class="btn btn-ghost btn-sm mt-1 p-0.5 hover:text-error"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
        </div>
      </div>

      <p :if={@images == []} class="text-sm text-base-content/70">
        {gettext("No images yet.")}
      </p>

      <button
        type="button"
        phx-click="open_gallery_picker"
        phx-value-bid={@bid}
        class="btn btn-sm btn-default"
      >
        <.icon name="hero-photo" class="size-4" />{gettext("Add images")}
      </button>
    </div>
    """
  end

  # A blank first option, because a fresh gallery has `layout: nil` and a select
  # with no empty entry silently selects whichever option sorts first — the
  # editor would read "Carousel" while the preview rendered the default grid,
  # and the first save would post a layout nobody chose. (The columns editor
  # below prepends "Equal width" for the same reason.) It is also the only way
  # back to the default once a layout has been picked.
  defp gallery_layout_options do
    [{gettext("Grid (default)"), ""}] ++
      for layout <- KilnCMS.Blocks.Gallery.layouts(),
          layout != "grid",
          do: {gallery_layout_label(layout), layout}
  end

  defp gallery_layout_label("grid"), do: gettext("Grid")
  defp gallery_layout_label("masonry"), do: gettext("Masonry")
  defp gallery_layout_label("carousel"), do: gettext("Carousel")
  defp gallery_layout_label(other), do: other

  # ── columns (nested-layout) editor (#335) ───────────────────────────────────

  # The socket-managed children of the columns block behind sub-form `bf`, keyed
  # by the block's stable id. Falls back to the default two empty columns for a
  # block whose id isn't seeded yet (a just-inserted one before its first sync).
  def col_state(block_children, bf) do
    Map.get(block_children, col_block_id(bf)) || [%{"blocks" => []}, %{"blocks" => []}]
  end

  defp col_block_id(bf), do: bf[:id].value || AshPhoenix.Form.value(bf, :id)

  # Layout <select> options: "Equal" plus each width-ratio preset (labelled "1 : 2").
  defp layout_options do
    presets =
      KilnCMS.Blocks.Columns.presets()
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(&{String.replace(&1, "-", " : "), &1})

    [{gettext("Equal width"), ""} | presets]
  end

  # The full nested editor for one columns block: a layout picker, then a
  # drag-reorderable list per column (nested SortableJS via the `NestedBlockSortable`
  # hook — children move within and across this block's columns), each with an
  # "add block" palette. Children are edited by socket-side events, not bound form
  # inputs; the hidden id input lets the server match this block on save/validate.
  attr :bf, :any, required: true
  attr :columns, :list, required: true
  attr :child_types, :list, required: true
  # Field-level localization reaches nested children too (#1858): see
  # `nested_child_fields/1`.
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def columns_editor(assigns) do
    assigns = assign(assigns, :block_id, col_block_id(assigns.bf))

    ~H"""
    <div class="space-y-3">
      <%!-- Carries the block id into save/validate params so its socket-managed
            children can be matched and re-injected (see inject_children/2). --%>
      <input type="hidden" name={@bf[:id].name} value={@block_id} />

      <div class="flex flex-wrap items-end gap-3">
        <.input
          field={@bf[:layout]}
          type="select"
          label={gettext("Layout")}
          options={layout_options()}
        />
        <button
          type="button"
          phx-click="col_add_column"
          phx-value-id={@block_id}
          class="btn btn-sm btn-default"
        >
          <.icon name="hero-plus" class="size-4" />{gettext("Add column")}
        </button>
      </div>

      <div
        id={"cols-#{@block_id}"}
        phx-hook="NestedBlockSortable"
        data-block-id={@block_id}
        class="grid gap-3"
        style={"grid-template-columns:repeat(#{max(length(@columns), 1)}, minmax(0, 1fr))"}
      >
        <div
          :for={{col, ci} <- Enum.with_index(@columns)}
          class="rounded border border-dashed border-base-content/25 p-2"
        >
          <div class="mb-2 flex items-center justify-between">
            <span class="text-xs font-medium text-base-content/70">
              {gettext("Column %{n}", n: ci + 1)}
            </span>
            <button
              :if={length(@columns) > 1}
              type="button"
              phx-click="col_remove_column"
              phx-value-id={@block_id}
              phx-value-col={ci}
              data-confirm={gettext("Remove this column and its blocks?")}
              data-confirm-action={gettext("Remove column")}
              data-confirm-danger
              aria-label={gettext("Remove column")}
              class="btn btn-ghost btn-sm p-0.5 hover:text-error"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>

          <div data-col-list data-col-index={ci} class="min-h-8 space-y-2">
            <div
              :for={child <- col["blocks"] || []}
              id={"child-#{child["id"]}"}
              data-child-id={child["id"]}
              class="rounded border border-base-content/15 bg-base-100 p-2"
            >
              <div class="mb-1 flex items-center justify-between gap-2">
                <span
                  data-child-handle
                  class="flex cursor-grab active:cursor-grabbing items-center gap-1 text-xs text-base-content/70"
                >
                  <.icon name="hero-bars-3" class="size-4" />
                  {block_label(child["_type"])}
                </span>
                <div class="flex items-center gap-1">
                  <%!-- Back onto the canvas, right after this columns block —
                        offered for the types this editor nests, the only ones
                        it knows how to hand back. --%>
                  <button
                    :if={child["_type"] in @child_types}
                    type="button"
                    phx-click="promote_child"
                    phx-value-id={@block_id}
                    phx-value-child={child["id"]}
                    aria-label={gettext("Move to canvas")}
                    title={gettext("Move to canvas")}
                    class="btn btn-ghost btn-sm p-0.5"
                  >
                    <.icon name="hero-arrow-left-start-on-rectangle" class="size-4" />
                  </button>
                  <button
                    type="button"
                    phx-click="col_remove_child"
                    phx-value-id={@block_id}
                    phx-value-child={child["id"]}
                    aria-label={gettext("Remove block")}
                    class="btn btn-ghost btn-sm p-0.5 hover:text-error"
                  >
                    <.icon name="hero-trash" class="size-4" />
                  </button>
                </div>
              </div>
              <.nested_child_fields
                block_id={@block_id}
                child={child}
                localization={@localization}
                kind={@kind}
              />
            </div>
          </div>

          <div class="mt-2 flex flex-wrap gap-1">
            <button
              :for={type <- @child_types}
              type="button"
              phx-click="col_add_child"
              phx-value-id={@block_id}
              phx-value-col={ci}
              phx-value-type={type}
              class="btn btn-sm btn-default px-2 py-1 text-xs"
            >
              + {block_label(type)}
            </button>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # Simple per-type field editors for a nested child block. Inputs are named
  # outside the form's params (`nested_name/3`) and commit to socket state via
  # `col_update_child` on blur/change — see the columns handlers.
  #
  # A field the child's block declares `localized: :shared` is read-only on a
  # translation, and an empty `localized: :fallback` one shows what it
  # inherits, as on a top-level block (#1858). Inactive by default.
  attr :block_id, :any, required: true
  attr :child, :map, required: true
  attr :localization, :map, default: nil
  attr :kind, :any, default: nil

  def nested_child_fields(%{child: %{"_type" => "divider"}} = assigns) do
    ~H"""
    <hr class="border-base-300" />
    """
  end

  def nested_child_fields(assigns) do
    assigns =
      assigns
      |> assign(:localization, assigns.localization || Localization.inactive())
      |> assign(:module, KilnCMS.Blocks.module_for_tagged_map(assigns.child))

    ~H"""
    <div class="space-y-2">
      <%!-- Wrapped in its visible label, which names the input and focuses it
            on click — no id needed, so none to keep unique per child. --%>
      <div :for={{field, label} <- nested_fields_for(@child["_type"])}>
        <label class="block space-y-1">
          <span class="text-xs font-medium text-base-content/70">{label}</span>
          <input
            type="text"
            name={nested_name(@block_id, @child, field)}
            value={nested_field_value(@child, field)}
            placeholder={nested_placeholder(@localization, @module, field, @child, label)}
            readonly={nested_locked?(@localization, @module, field)}
            phx-blur="col_update_child"
            phx-value-id={@block_id}
            phx-value-child={@child["id"]}
            phx-value-field={field}
            class="field-input w-full text-sm"
          />
        </label>
        <Localization.localization_note
          :if={nested_mode_field(@module, field)}
          localization={@localization}
          field={{:block, @module, nested_mode_field(@module, field)}}
          kind={@kind}
          inherited={
            Localization.inherited(
              @localization,
              {:block, @module, nested_mode_field(@module, field), @child["id"]}
            )
          }
        />
      </div>
      <%!-- Here the name carries the identifiers to the server (#893).
      A `<select>` inside a form routes its own `phx-change` through LiveView's
      `pushInput`, which serializes the form filtered to the changed input's
      `name` and scrapes `phx-value-*` off the FORM, not the element — so a
      select without a name sends neither its value nor its ids, and the
      handler head could not match. The text inputs beside it work because
      `phx-blur` is not a form binding and goes through `pushEvent`, which does
      carry `phx-value-*`; that asymmetry is what hid this.

      Named outside the `form[...]` namespace on purpose, so it stays out of the
      content changeset: `validate` matches `%{"form" => params}` and never
      reads this key, and the nested tree is re-injected from socket state by
      `inject_children/2` regardless. The text inputs are named the same way so
      that typing not sent yet can be told apart from a peer's change to another
      child (`FormFocus`, #3877). --%>
      <label :if={@child["_type"] == "heading"} class="block space-y-1">
        <span class="text-xs font-medium text-base-content/70">{gettext("Heading level")}</span>
        <select
          name={nested_name(@block_id, @child, "level")}
          phx-change="col_update_child"
          class="field-select text-sm"
        >
          <%!-- Matched to what will actually publish. A child with no stored `level`
          (a legacy one, or an empty string) made `to_int/1` return 0, so no option
          was `selected` and the browser showed the first — H1 — while delivery
          renders `h2`, because `Blocks.Heading.clamp/1` falls back to its default.
          Harmless while the control was inert; a lie now that it works. --%>
          <option :for={n <- 1..6} value={n} selected={nested_field_value(@child, "level") == n}>
            H{n}
          </option>
        </select>
      </label>
    </div>
    """
  end

  defp nested_name(block_id, child, field), do: "col_child[#{block_id}][#{child["id"]}][#{field}]"

  # The declared block field behind a nested input, or `nil` for one that is
  # not a field of its own (rich text's `"html"` edits `body`).
  defp nested_mode_field(nil, _field), do: nil

  defp nested_mode_field(module, field) do
    Enum.find_value(Kiln.Block.Info.fields(module), &(to_string(&1.name) == field && &1.name))
  end

  defp nested_locked?(localization, module, field) do
    case nested_mode_field(module, field) do
      nil -> false
      name -> Localization.locked?(localization, {:block, module, name})
    end
  end

  defp nested_placeholder(localization, module, field, child, label) do
    with name when not is_nil(name) <- nested_mode_field(module, field),
         text when is_binary(text) <-
           Localization.placeholder(localization, {:block, module, name, child["id"]}) do
      text
    else
      _none -> label
    end
  end
end
