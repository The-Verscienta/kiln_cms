defmodule KilnCMSWeb.ContentEditor.Shared do
  @moduledoc """
  View helpers the content editor's LiveView and its extracted components
  share: the advisory collaborative field locks, per-collaborator colors and
  cursor badges, tag/custom-field/SEO-suggestion selection readers, and small
  label formatters.

  Extracted verbatim from `KilnCMSWeb.ContentEditorLive` (#1311).
  """

  use KilnCMSWeb, :html

  # The fields the SEO suggestion writes if the author accepts it.
  # `maybe_sync_slug/3` can also move `slug` off a `seo_keywords` accept, but
  # only while the slug is still auto-derived — a grant that withholds `slug`
  # from an editor who may edit the keywords is not a reason to withhold the
  # suggestion, so it is deliberately not required here.
  @seo_suggestion_fields ~w(seo_title seo_description seo_keywords)

  # Stable per-collaborator colors for live focus cursors. Static class strings
  # so Tailwind keeps them.
  @cursor_colors ~w(
    bg-rose-500 bg-amber-500 bg-emerald-500 bg-sky-500 bg-violet-500 bg-pink-500
  )

  # Re-exported so `may_write_fields?` checks and the suggestion panel read the
  # same canonical field list.
  def seo_suggestion_fields, do: @seo_suggestion_fields

  # The canonical URL previewed from the live form: a multi-segment path alias
  # (#485) when one is typed, else the flat prefix + slug. Shown twice — the
  # compact line under the title and the Settings → URL section.
  def live_public_path(form, content_type) do
    case form[:path_alias].value do
      alias_path when is_binary(alias_path) and alias_path != "" -> alias_path
      _blank -> KilnCMS.CMS.Slugs.public_path(content_type, form[:slug].value)
    end
  end

  # The first URL field (slug, then path alias) carrying an error the input
  # itself would show. Those inputs live in Settings → URL, which is usually
  # not the panel on screen, so the editor needs its own signal: the line under
  # the title, the Settings tab dot, and a save that jumps there. Gated on
  # `used_input?/1` exactly as `<.input>` gates its own error text, so the
  # signal never names an error the field is not displaying.
  def url_error_field(form) do
    Enum.find(["slug", "path_alias"], fn name ->
      field = form[String.to_existing_atom(name)]
      Phoenix.Component.used_input?(field) and field.errors != []
    end)
  end

  # Current ids for a (possibly unloaded) relationship list.
  def current_ids(records) when is_list(records), do: Enum.map(records, & &1.id)
  def current_ids(_), do: []

  # Selected values for a multi-select: the in-progress form value once the user
  # has touched it, otherwise the record's currently-linked ids. Without this
  # fallback an untouched submit would send an empty list and wipe the links.
  def selected_ids(form, field, fallback) do
    case form[field].value do
      nil -> fallback
      list when is_list(list) -> list
      other -> [other]
    end
  end

  # Which tags the picker should show ticked, as a MapSet of id strings.
  #
  # Two shapes reach it, which is why this is not just `selected_ids/3` (#638).
  # While editing, the form carries `tag_ids` — the raw checkbox state from the
  # last `validate`. But a **failed submit** leaves the form holding what Save
  # sent, and Save sends the merge verbs instead. Reading only `tag_ids` there
  # would fall through to the persisted tags and silently roll every unsaved
  # tick back, on the one screen where the editor is already being told to fix
  # something else.
  def selected_tag_ids(form, record) do
    attached = record.tags |> current_ids() |> MapSet.new(&to_string/1)

    case form[:tag_ids].value do
      nil -> apply_merge_verbs(form, attached)
      value -> value |> List.wrap() |> MapSet.new(&to_string/1)
    end
  end

  defp apply_merge_verbs(form, attached) do
    added = form |> merge_verb_ids(:add_tag_ids) |> MapSet.new()
    removed = form |> merge_verb_ids(:remove_tag_ids) |> MapSet.new()

    attached |> MapSet.union(added) |> MapSet.difference(removed)
  end

  defp merge_verb_ids(form, field) do
    form[field].value |> List.wrap() |> Enum.map(&to_string/1)
  end

  def version_label(version) do
    "#{version.version_action_name} · " <>
      Calendar.strftime(version.version_inserted_at, "%Y-%m-%d %H:%M")
  end

  def user_label(%{name: name}) when is_binary(name) and name != "", do: name
  def user_label(%{email: email}), do: to_string(email)

  @doc """
  This org's editors/admins as `{label, id}` options — the roster a task can
  be assigned to (viewers can't act on content, so they're excluded).

  By EFFECTIVE tier on the org the task will be written under (#419), not
  global `User.role`: that is what `AssigneeIsEditor` checks at the write, so
  a picker built from this offers exactly the people the submit accepts. The
  content editor's task picker and the automation form's assignee pickers
  both read it. `users_with_tier/2` is a system read — `User`'s and
  `OrgMembership`'s read policies are self-only.
  """
  def assignable_users(org) do
    org
    |> KilnCMS.Accounts.Scoping.users_with_tier([:editor, :admin])
    |> Enum.sort_by(&user_label/1)
    |> Enum.map(&{user_label(&1), &1.id})
  end

  @doc """
  `assignable_users/1` narrowed to the people who can open a task on
  `content_type` (`KilnCMS.CMS.EditorialReadScope.readers/3`): what
  `AssigneeReadsContentType` checks at the write, so the content editor's
  picker never offers an editor scoped away from the document's type.
  """
  def assignable_users(org, content_type) do
    org
    |> KilnCMS.Accounts.Scoping.users_with_tier([:editor, :admin])
    |> KilnCMS.CMS.EditorialReadScope.readers(org, to_string(content_type))
    |> Enum.sort_by(&user_label/1)
    |> Enum.map(&{user_label(&1), &1.id})
  end

  @doc """
  The people a `:user` custom field may name (#2044): everyone with a role on
  the site, admins, editors and viewers alike — the roster
  `Changes.ApplyCustomFields` validates a value against. `[]`, with no read,
  when none of `field_definitions` is a `:user` field.
  """
  def site_people(org, field_definitions) do
    for person <- site_roster(org, field_definitions), do: {user_label(person), person.id}
  end

  @doc """
  The accounts `site_people/2` is built from, sorted by `user_label/1`, with
  only `id`, `name` and `email` read: the content list's person filter
  (`KilnCMSWeb.EditorLive.PersonFilter`, #3937) builds its own labels from the
  same roster, so the two cannot offer different people. `[]`, with no read,
  when none of `field_definitions` is a `:user` field.
  """
  def site_roster(org, field_definitions) do
    if Enum.any?(field_definitions, &(&1.field_type == :user)) do
      query =
        org
        |> KilnCMS.Accounts.Scoping.users_with_tier_query([:admin, :editor, :viewer])
        |> Ash.Query.select([:id, :name, :email])

      # authorize?: false — the roster read of `Scoping.users_with_tier/2`
      # (`User`'s read policy is self-only, and a roster is about other
      # people), narrowed to the three attributes a label needs (#1402).
      people = KilnCMS.Accounts.list_users!(query: query, authorize?: false)
      Enum.sort_by(people, &user_label/1)
    else
      []
    end
  end

  def changeset_errors(%Phoenix.HTML.Form{source: source}), do: changeset_errors(source)
  def changeset_errors(%AshPhoenix.Form{source: source}), do: changeset_errors(source)
  def changeset_errors(%Ash.Changeset{errors: errors}), do: errors
  def changeset_errors(_other), do: []

  @doc """
  A failed write's error as `{field, message}`, worded like the editor's form
  errors; `field` is nil where the error names none.
  """
  def write_error(error) do
    if AshPhoenix.FormData.Error.impl_for(error) do
      case AshPhoenix.FormData.Error.to_form_error(error) do
        [{field, message, vars} | _more] -> {field, translate_error({message, vars})}
        {field, message, vars} -> {field, translate_error({message, vars})}
        _none -> {nil, Exception.message(error)}
      end
    else
      {nil, Exception.message(error)}
    end
  end

  # Which fields the current draft actually proposes, in display order.
  def suggested_fields(nil), do: []

  def suggested_fields(draft) do
    Enum.filter(@seo_suggestion_fields, &(suggested_value(draft, &1) not in [nil, ""]))
  end

  def suggested_value(nil, _field), do: nil
  def suggested_value(draft, "seo_title"), do: draft.seo_title
  def suggested_value(draft, "seo_description"), do: draft.seo_description

  def suggested_value(draft, "seo_keywords"),
    do: KilnCMS.Seo.Draft.keywords_string(draft)

  def suggested_value(_draft, _field), do: nil

  # Stamp each section with how many of its tags are currently ticked. The only
  # part of the picker that depends on the live form, and therefore the only
  # part recomputed per render.
  def with_counts(sections, selected) do
    Enum.map(sections, fn section ->
      Map.put(
        section,
        :selected_count,
        Enum.count(section.tags, &MapSet.member?(selected, &1.id))
      )
    end)
  end

  # Current value of one custom field, from the form's `custom_fields` map
  # (param value mid-edit, otherwise the record's stored value). Keys are always
  # strings (jsonb / form params).
  #
  # A field that failed validation is absent from the cleaned map
  # `ApplyCustomFields` writes back, so reading only that map blanked the whole
  # widget (every part of a composite field) on the first half-filled day, and
  # the next change event then posted the blanks — destroying what was typed.
  # Fall back to what was submitted for a field the cleaned map lacks.
  #
  # And to the stored value for a field nothing submitted: the map can be the
  # posted `custom_fields` argument itself, and a server-side edit of one
  # field (a gallery's remove, a group's "Add row") on a form no change event
  # has filled yet posts that one field alone. An absent key keeps its stored
  # value, so that is what its input shows — not a blank the next save posts.
  def custom_field_value(form, name) do
    case AshPhoenix.Form.value(form, :custom_fields) do
      map when is_map(map) ->
        case Map.fetch(map, name) do
          {:ok, value} -> value
          :error -> submitted_custom_field(form, name)
        end

      _ ->
        submitted_custom_field(form, name)
    end
  end

  defp submitted_custom_field(form, name) do
    case AshPhoenix.Form.params(form) do
      %{"custom_fields" => %{^name => value}} -> value
      _ -> stored_custom_field(form, name)
    end
  end

  defp stored_custom_field(%{data: %{custom_fields: %{} = stored}}, name),
    do: Map.get(stored, name)

  defp stored_custom_field(_form, _name), do: nil

  # Validation messages `ApplyCustomFields` attached for one definition — the
  # errors land on the `:custom_fields` attribute with the field's name in
  # `value`, so they'd otherwise never render anywhere (audit U-H2).
  def custom_field_errors(form, name) do
    form
    |> changeset_errors()
    |> Enum.filter(fn
      %Ash.Error.Changes.InvalidAttribute{field: :custom_fields, value: value} -> value == name
      _ -> false
    end)
    |> Enum.map(& &1.message)
  end

  def seo_field_label("seo_title"), do: gettext("SEO title")
  def seo_field_label("seo_description"), do: gettext("SEO description")
  def seo_field_label("seo_keywords"), do: gettext("SEO keywords")
  def seo_field_label(field), do: field

  def blank_to_nil(value) do
    case String.trim(to_string(value || "")) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def color_for(id),
    do: Enum.at(@cursor_colors, rem(:erlang.phash2(id), length(@cursor_colors)))

  # Hex twins of @cursor_colors (same order), for the CRDT caret labels —
  # TipTap's CollaborationCursor needs CSS color values, not Tailwind classes.
  @cursor_colors_hex ~w(#f43f5e #f59e0b #10b981 #0ea5e9 #8b5cf6 #ec4899)

  def color_hex_for(id),
    do: Enum.at(@cursor_colors_hex, rem(:erlang.phash2(id), length(@cursor_colors_hex)))

  # Up-to-two-letter initials from a display name ("Jane Doe" → "JD",
  # "editor" → "E"), for the roster chips and remote caret labels.
  def initials(nil), do: "?"

  def initials(name) do
    case name |> String.split(~r/\s+/, trim: true) |> Enum.take(2) do
      [] -> "?"
      words -> Enum.map_join(words, &(&1 |> String.first() |> String.upcase()))
    end
  end

  # Focus-tracking attributes for an input; `field` keys the cursor badge.
  # `phx-debounce` coalesces the per-keystroke `validate` events (and the
  # `broadcast_preview/1` they trigger) so fast typing with a pop-out preview
  # open doesn't flood PubSub / LiveView diffing.
  def field_attrs(field) do
    %{
      "phx-focus" => "field_focus",
      "phx-blur" => "field_blur",
      "phx-value-field" => field,
      "phx-debounce" => "300"
    }
  end

  # The set of fields soft-locked *for us* right now: every field held by a
  # session other than this one, straight off the lock map
  # `KilnCMS.Collab.FieldLock` announces. First come, first served — the
  # process that owns the record's locks orders the focus events, so there is
  # no tie to break here. The lock is advisory — the input goes readonly but
  # still submits — and releases when the holder blurs, leaves, goes idle, or
  # is taken over.
  #
  # Keyed on the holder's PID, not their user id: one person with the record
  # open in two tabs is two sessions, and the second tab is locked out of a
  # field the first one holds exactly like anybody else (the takeover dialog
  # is how it gets it back).
  def locked_fields(locks, self_pid) do
    for {field, %{pid: pid}} <- locks, pid != self_pid, into: MapSet.new(), do: field
  end

  # Same set, computed straight from the socket — for `handle_event` clauses
  # that write a field on the author's behalf and must re-check the lock
  # server-side (the rendered `readonly` attribute is not a boundary).
  def locked_fields(socket), do: locked_fields(socket.assigns.field_locks, self())

  def field_locked?(locked, field), do: MapSet.member?(locked, field)

  def lock_ring(locked, field) do
    if field_locked?(locked, field), do: "rounded-md ring-2 ring-warning/50", else: ""
  end

  # Click-to-take-over on a locked field's wrapper: a readonly input still
  # receives the click, which bubbles here and opens the takeover dialog for
  # `field`. Nothing on a free field — a click there is just a click.
  def takeover_attrs(locked, field) do
    if field_locked?(locked, field),
      do: %{"phx-click" => "ask_takeover", "phx-value-field" => field},
      else: %{}
  end

  # The cursor badges, derived from the lock map: one per field held by
  # somebody else. Keyed by field (a field has one holder) rather than by user
  # (a user may hold two fields from two tabs).
  def cursors_from_locks(locks, self_pid) do
    for {field, holder} <- locks, holder.pid != self_pid, into: %{} do
      {field,
       %{id: holder.user_id, name: holder.name, field: field, color: color_for(holder.user_id)}}
    end
  end

  # What the takeover dialog owes the person asking: not a generic "are you
  # sure", but who holds the field and how active they are. `now` is a
  # parameter so the two branches can be tested without waiting 30 s.
  def activity_line(name, holder, now \\ DateTime.utc_now()) do
    if KilnCMS.Collab.FieldLock.typing?(holder, now) do
      gettext("%{name} is typing right now.", name: name)
    else
      gettext(
        "%{name} has had this open for %{open_for} but hasn't typed for %{idle}.",
        name: name,
        open_for: duration_in_words(DateTime.diff(now, holder.acquired_at, :second)),
        idle: duration_in_words(DateTime.diff(now, holder.last_keystroke_at, :second))
      )
    end
  end

  defp duration_in_words(seconds) when seconds < 60, do: gettext("under a minute")
  defp duration_in_words(seconds) when seconds < 120, do: gettext("a minute")

  defp duration_in_words(seconds) when seconds < 3600,
    do: ngettext("%{count} minute", "%{count} minutes", div(seconds, 60))

  defp duration_in_words(seconds),
    do: ngettext("%{count} hour", "%{count} hours", div(seconds, 3600))

  # A human name for a lockable field, for the dialog title and the note the
  # displaced holder gets. Core fields are bare names ("title", "seo_title");
  # block fields are full form paths ("form[blocks][2][body]"), of which only
  # the last segment says what the field is.
  def field_label("title"), do: gettext("Title")
  def field_label("slug"), do: gettext("Slug")
  def field_label("path_alias"), do: gettext("Path alias")
  def field_label("excerpt"), do: gettext("Excerpt")
  def field_label("seo_title"), do: gettext("SEO title")
  def field_label("seo_description"), do: gettext("SEO description")
  def field_label("seo_keywords"), do: gettext("SEO keywords")
  def field_label("seo_image"), do: gettext("Social image")
  def field_label("canonical_url"), do: gettext("Canonical URL")
  def field_label("noindex"), do: gettext("Hide from search engines")
  def field_label("nofollow"), do: gettext("Do not follow links")

  def field_label(field) do
    case Regex.run(~r/\[([^\[\]]+)\]$/, field) do
      [_, "body"] -> gettext("Text block")
      [_, name] -> dsl_label(name)
      nil -> dsl_label(field)
    end
  end

  attr :takeover, :map, required: true, doc: "`%{field, holder}` — the field and who holds it"

  attr :draft?, :boolean,
    required: true,
    doc: "whether the holder's flush persists (a draft and a live document autosave)"

  # The takeover dialog: who holds the field, how active they are, and what a
  # takeover does to them — then the one button.
  def takeover_dialog(assigns) do
    ~H"""
    <.modal id="takeover-dialog" on_close="cancel_takeover">
      <:title>
        {gettext("Take over “%{field}” from %{name}?",
          field: field_label(@takeover.field),
          name: @takeover.holder.name
        )}
      </:title>
      <div class="space-y-3 p-4 text-sm">
        <p id="takeover-activity">{activity_line(@takeover.holder.name, @takeover.holder)}</p>
        <p class="text-base-content/70">
          {gettext(
            "A takeover stops that mid-sentence: the field turns read-only on their side, and a note there says who took it."
          )}
          <span :if={@draft?}>
            {gettext("Nothing is lost — what they had typed is saved first.")}
          </span>
          <span :if={!@draft?}>
            {gettext("What they had typed stays in their editor, unsaved, until they save it.")}
          </span>
        </p>
      </div>
      <div class="flex justify-end gap-2 border-t border-base-content/10 p-4">
        <button type="button" phx-click="cancel_takeover" class="btn btn-ghost btn-sm">
          {gettext("Cancel")}
        </button>
        <button
          type="button"
          id="takeover-confirm"
          phx-click="confirm_takeover"
          class="btn btn-sm btn-warning-fill"
        >
          {gettext("Take over")}
        </button>
      </div>
    </.modal>
    """
  end

  def dsl_label(name), do: name |> to_string() |> Phoenix.Naming.humanize()

  @doc """
  A block TYPE's display name: the block's own `label/0` when it defines one
  (`Kiln.Block.Renderer` — plugin blocks), else the humanized type name.
  """
  def block_label(type), do: KilnCMS.Blocks.editor_meta(type, :label) || dsl_label(type)

  attr :field, :string, required: true
  attr :cursors, :map, required: true

  # Floating badges naming the collaborators currently focused on `field`.
  # Each badge is a button: it opens the takeover dialog for the field, so a
  # keyboard user has the same way in as a click on the locked input.
  def field_cursors(assigns) do
    others = for {_id, c} <- assigns.cursors, c.field == assigns.field, do: c
    assigns = assign(assigns, :others, others)

    ~H"""
    <div :if={@others != []} class="absolute right-1 top-0 z-10 flex gap-1">
      <button
        :for={c <- @others}
        type="button"
        phx-click="ask_takeover"
        phx-value-field={@field}
        title={gettext("%{name} is editing this field", name: c.name)}
        aria-label={gettext("%{name} is editing this field — take it over", name: c.name)}
        class={[
          "flex items-center gap-0.5 rounded px-1.5 py-0.5 text-[10px] font-medium text-white shadow",
          c.color
        ]}
      >
        <.icon name="hero-lock-closed-mini" class="size-3" />{c.name}
      </button>
    </div>
    """
  end

  attr :name, :string, required: true, doc: "the input's form name, its lock's key"
  attr :locked_fields, :any, required: true
  attr :cursors, :map, required: true
  slot :inner_block, required: true

  # What goes around one input that takes the field lock: the ring and the
  # click that opens the takeover dialog while somebody else is in it, and
  # their badge. The input itself takes `field_attrs/1` and is readonly while
  # `field_locked?/2`. Only the input and its label go inside: a button here
  # would open the dialog too.
  #
  # Not for the inputs of a block inside a column. They are no form inputs and
  # store their text by their own `phx-blur`, which `field_attrs/1` would
  # replace.
  def lockable_field(assigns) do
    ~H"""
    <div
      class={["relative", lock_ring(@locked_fields, @name)]}
      {takeover_attrs(@locked_fields, @name)}
    >
      {render_slot(@inner_block)}
      <.field_cursors field={@name} cursors={@cursors} />
    </div>
    """
  end

  # Safe `src` for the image-block preview: a pasted URL is untrusted, so it must
  # clear the same scheme allowlist as delivery before we echo it back. Returns
  # nil (image hidden) for rejected schemes like `javascript:`/`data:`.
  def safe_preview_src(url), do: KilnCMS.HTMLSanitizer.safe_image_src(url)
end
