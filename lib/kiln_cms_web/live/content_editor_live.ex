defmodule KilnCMSWeb.ContentEditorLive do
  @moduledoc """
  Block editor for a single content record of **any** content type. The type
  comes from the `:type` param on `/editor/content/:type/:id` and is resolved
  through `KilnCMS.CMS.ContentTypes`, so types generated with
  `mix kiln.gen.content` are editable here with no extra wiring.

  Edit title/slug (+ excerpt where the type has one) and the typed block tree —
  blocks are authored as native `Ash.Type.Union` member sub-forms (Kiln v2), with
  per-member fields generated from each block's `Kiln.Block` DSL (add/remove/reorder
  via the `Sortable` hook, **TipTap rich text** for `rich_text`). A **side-by-side
  live preview** renders through the same typed serializers as firing/delivery
  (preview parity). Plus SEO & scheduling, version history + restore, and the
  publishing workflow. Editor/admin only.
  """
  use KilnCMSWeb, :live_view

  on_mount KilnCMSWeb.ContentEditor.Session
  on_mount KilnCMSWeb.ContentEditor.BlockOps
  on_mount KilnCMSWeb.ContentEditor.MarkdownImport
  on_mount KilnCMSWeb.ContentEditor.MarkdownMode

  @behaviour KilnCMSWeb.AccessHold
  @behaviour KilnCMSWeb.PageHold
  @behaviour KilnCMSWeb.RoleExpiry

  require Ash.Query
  require Logger

  import Ash.Expr, only: [expr: 1]

  import KilnCMSWeb.BlockDiscussionComponents,
    only: [block_discussion: 1, discussion_state: 3]

  import KilnCMSWeb.VersionDiffComponents, only: [restore_preview: 1, version_compare: 1]
  import KilnCMSWeb.ContentEditor.ChangesComponents, only: [change_preview: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ChangeNotes
  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.Changes.RecordBlockEvents
  alias KilnCMS.CMS.Changes.RestoreVersion
  alias KilnCMS.CMS.ContentCopy
  alias KilnCMS.CMS.ContentLinks
  alias KilnCMS.CMS.ContentTree
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.EditorialReadScope
  alias KilnCMS.CMS.Errors.ReleaseFull
  alias KilnCMS.CMS.FieldConstraints
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldDisplay
  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldWidgets
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.Mentions
  alias KilnCMS.CMS.PreviewToken
  alias KilnCMS.CMS.ReverseFields
  alias KilnCMS.CMS.ScalarLists
  alias KilnCMS.CMS.Severity
  alias KilnCMS.CMS.SpecialDates
  alias KilnCMS.CMS.VersionDiff
  alias KilnCMS.CMS.VersionSnapshot
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.Collab
  alias KilnCMS.Collab.FieldLock
  alias KilnCMS.History
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Media.Ingest
  alias KilnCMS.Notifications
  alias KilnCMS.Search.Related
  alias KilnCMS.Slug
  alias KilnCMS.Unsplash
  alias KilnCMSWeb.AccessHold
  alias KilnCMSWeb.ContentEditor.CardNotice
  alias KilnCMSWeb.ContentEditor.CompositeParams
  alias KilnCMSWeb.ContentEditor.Conditional
  alias KilnCMSWeb.ContentEditor.CustomFieldsPanel
  alias KilnCMSWeb.ContentEditor.FieldEvents
  alias KilnCMSWeb.ContentEditor.FlexibleItems
  alias KilnCMSWeb.ContentEditor.GroupRows
  alias KilnCMSWeb.ContentEditor.HoursPaste
  alias KilnCMSWeb.ContentEditor.InlineLifecycle
  alias KilnCMSWeb.ContentEditor.InlineTerms
  alias KilnCMSWeb.ContentEditor.NewDraft
  alias KilnCMSWeb.ContentEditor.ReferenceValues
  alias KilnCMSWeb.ContentEditor.StringParams
  alias KilnCMSWeb.ContentEditor.UnsavedList
  alias KilnCMSWeb.ContentTrash
  alias KilnCMSWeb.EditorTelemetry
  alias KilnCMSWeb.IdleSession
  alias KilnCMSWeb.InlineEditing
  alias KilnCMSWeb.Presence
  alias KilnCMSWeb.RoleExpiry
  alias KilnCMSWeb.VersionDiffComponents

  import KilnCMSWeb.ContentEditor.BlockParams
  import KilnCMSWeb.ContentEditor.Shared
  import KilnCMSWeb.ContentEditor.Preview

  import KilnCMSWeb.ContentEditor.AdvisoryPanelComponents, only: [assist_panel: 1]

  import KilnCMSWeb.ContentEditor.BlockCanvasComponents
  import KilnCMSWeb.ContentEditor.CardNotice, only: [card_notice: 1]
  import KilnCMSWeb.ContentEditor.ChromeComponents, only: [editor_action_bar: 1]

  import KilnCMSWeb.ContentEditor.BlockOps,
    only: [revalidate: 2, stage_nested_field: 5, update_gallery_images: 3]

  import KilnCMSWeb.ContentEditor.InspectorComponents

  import KilnCMSWeb.ContentEditor.MediaPickerComponents,
    only: [image_picker: 1, file_picker: 1, av_picker: 1]

  import KilnCMSWeb.ContentEditor.Session

  # Preferred display order for the block palette; any block type registered
  # beyond these is appended automatically (the palette is registry-driven, so
  # adding a `Kiln.Block` module needs no editor change).
  @type_order ~w(rich_text heading quote image gallery file embed divider columns accordion faq how_to claim newsletter_signup custom)

  # Stands in for the working draft on the version-compare picker (#467). A
  # version id is a UUID, so this can never collide with one.
  @current_pick "current"

  # Bound the media picker window loaded on mount (newest first) so a large
  # library can't grow each open editor's heap without limit.
  @max_media 500

  # The list fields whose items `list_item_add/remove/reorder` edit: a
  # multiple select's terms and every scalar list (#2289).
  @scalar_list_types ScalarLists.types()
  # The lists whose items the editor adds, removes and reorders in place: the
  # scalar lists, and a `:user` field's people (#2681).
  @list_item_types @scalar_list_types ++ [:user]

  # The dates with an input LiveView does not patch, each remounted by its own
  # count (`rekey_dates/2`).
  @schedule_fields [:scheduled_at, :proposed_publish_at, :unpublish_at]

  # Bound the tag picker the same way (#1149). The filter is a server round-trip
  # (the client-side TagFilter only stops form propagation and pushes the
  # query), so a vocabulary larger than this is still reachable by name — and
  # every tag already on the record is unioned in regardless of the window.
  # Runtime (not compile_env) so a test can lower the window without a recompile.
  defp max_tags,
    do: :kiln_cms |> Application.get_env(:editor, []) |> Keyword.get(:max_tags, 500)

  # Coalescing delay for `{:preview_comments_changed, _}` (#1252 review): one
  # trigger event can fan out several `deliver_as: "comment"` automation
  # rules onto the same document in one Oban batch (see
  # `RouteToBlockThread`'s moduledoc), each broadcasting separately — without
  # this, an editor with the document open got one full comment-list reload
  # per broadcast instead of one for what's effectively a single visible
  # update. Short relative to `@autosave_debounce_ms`: this coalesces a burst
  # arriving over milliseconds, not idle-typing.
  @comments_reload_debounce_ms 300

  # Paste/drop image uploads into the body (the texttile pattern, adapted to a
  # block editor): the rich-text hook hands the files to a hidden
  # `live_file_input`, and each finished entry becomes an image block right
  # after the block it was dropped on. Images only — the file and A/V blocks
  # keep their own pickers — and at the image ceiling `Ingest` will enforce,
  # so an oversized file is refused before a byte travels rather than after.
  @body_image_accept ~w(.jpg .jpeg .png .webp .gif)
  @body_image_max_entries 8

  # An unsaved new document (`/editor/content/:type/new`). Nothing here reads
  # or writes a row: the page shows the title alone, and the writer's first
  # commit — a non-blank title or Save — creates the draft and carries on in
  # this same process (`materialize_draft/1`). Presence, collab, field locks,
  # comments, tasks, releases and history are all keyed on a record id, so
  # they start there rather than being faked with a nil one here.
  @impl true
  def mount(params, session, %{assigns: %{live_action: :new}} = socket) do
    socket = assign_second_factor_verified(socket, session)
    actor = socket.assigns.current_user
    org = socket.assigns.current_org

    case ContentTypes.get(params["type"], org) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/editor")}

      content_type ->
        if NewDraft.may_author?(actor, org.id, content_type) do
          {:ok,
           socket
           |> assign_new_draft(content_type)
           |> assign(:new_publish_date, new_publish_date(params, actor, org))}
        else
          {:ok, push_navigate(socket, to: authoring_refused_path(actor, org, content_type))}
        end
    end
  end

  def mount(%{"id" => id} = params, session, socket) do
    socket = assign_second_factor_verified(socket, session)

    case content_kind(params, socket) do
      nil ->
        {:ok, push_navigate(socket, to: ~p"/editor")}

      kind ->
        record = fetch!(kind, id, socket.assigns.current_user, socket.assigns.current_org)
        {:ok, socket |> mount_record(kind, record, params) |> resume_page()}
    end
  end

  # The page this process takes over when a line comes back (#3972), as
  # `editorPage` in assets/js/form_unsaved.js describes it.
  defp resume_page(socket) do
    case get_connect_params(socket) do
      %{"editor" => %{"nonces" => [_one | _more] = nonces} = page} ->
        dates = if is_map(page["dates"]), do: page["dates"], else: %{}

        nonces = nonces |> Enum.filter(&is_binary/1) |> Enum.take(5)

        # Counted on from the page's own, so the inputs and rich-text editors
        # LiveView does not patch keep their element ids, and what is in them:
        # from zero, one rebuilt earlier would be mounted anew.
        socket
        |> assign(:recovered_from, nonces)
        # Its field locks, read before this was known (#3978).
        |> assign(:earlier_pages, nonces)
        |> then(&assign_locks(&1, &1.assigns.field_locks))
        |> assign(:editor_version, version_count(page["editor"]))
        |> assign(:markdown_generation, version_count(page["markdown"]))
        |> assign(
          :dates_version,
          Map.new(@schedule_fields, &{&1, version_count(dates[Atom.to_string(&1)])})
        )
        |> resume_inspector(page["tab"])

      _first_visit ->
        socket
    end
  end

  # The panel that was open: hiding it takes the caret out of its field (#3978).
  defp resume_inspector(socket, tab) when tab in ["settings", "history"],
    do: show_inspector_tab(socket, String.to_existing_atom(tab))

  defp resume_inspector(socket, _first_or_unknown), do: socket

  # Client-sent, and rendered back into element ids.
  defp version_count(count) when is_integer(count) and count in 0..1_000_000, do: count
  defp version_count(_other), do: 0

  # Whether this session passed a second factor at sign-in, for the collab
  # token (#2247): a passkey-only account past its site's deadline needs it.
  # And the page's admin allowlist stamp, for the same token (#3941).
  defp assign_second_factor_verified(socket, session),
    do:
      socket
      |> assign(:second_factor_verified?, KilnCMSWeb.SecondFactorGate.session_verified?(session))
      |> assign(:allowlist_stamp, KilnCMSWeb.AdminAllowlist.page_stamp(session))

  # Where a writer refused a type lands (#2371): the access-denied page, which
  # stays on screen and says what is missing. An editor holds the role and
  # lacks the type's grant (`editable_types`), so the page names the type and
  # where that grant is set; anyone below editor lacks the role first.
  defp authoring_refused_path(actor, org, content_type) do
    case Scoping.effective_tier(actor, org.id) do
      :editor -> KilnCMSWeb.AccessDenied.path({:type, to_string(content_type.type)})
      _tier -> KilnCMSWeb.AccessDenied.path(:editor)
    end
  end

  # The temporary role this page was opened with has ended, and the one that is
  # left still opens the route (`KilnCMSWeb.RoleExpiry`). An unsaved new document
  # holds a title at most, which the form's recovery brings to the new process.
  # A saved one stays open for a writer who may go on: a new process would start
  # from the saved record, and typing the old one had received goes with it.
  # Everything the role decided is worked out again here instead
  # (`take_role/2`), and the form is left alone.
  @impl RoleExpiry
  def role_ended(%{assigns: %{record: nil} = assigns}) do
    if NewDraft.may_author?(assigns.current_user, assigns.current_org.id, assigns.content_type),
      do: :rejoin,
      else: {:leave, {:type, to_string(assigns.kind)}}
  end

  def role_ended(%{assigns: assigns} = socket) do
    %{kind: kind, record: record, current_user: actor, current_org: org} = assigns

    # A reader who could not write before either has nothing to lose, and stays.
    if may_write?(record, actor, org) or not assigns.may_write? do
      case reread(kind, record.id, actor, org) do
        {:ok, current} -> {:ok, take_role(socket, current)}
        # Trashed while open: the page only offers its text to copy.
        :gone when assigns.gone -> {:ok, take_role(socket, record)}
        :undecided -> :undecided
        _unreadable -> {:leave, {:type, to_string(kind)}}
      end
    else
      {:leave, {:type, to_string(kind)}}
    end
  end

  # The form, as after a reconnect (`recover_form/3`). An unsaved new document
  # joins again whatever it dropped, and its form comes with it.
  @impl RoleExpiry
  def resend_event(%{assigns: %{record: nil}}), do: nil
  def resend_event(_socket), do: "recover_form"

  # What the next autosave would write.
  @impl KilnCMSWeb.PageHold
  def save_taken_in(%{assigns: %{record: nil}} = socket), do: socket

  def save_taken_in(socket) do
    socket
    |> assign(:actor, socket.assigns.current_user)
    |> cancel_autosave_timer()
    |> perform_autosave()
  end

  # After a time in which the person's access couldn't be read
  # (`KilnCMSWeb.AccessHold`). A write of this page that was stored then becomes the
  # lock's basis, with what is newer on top. Anything else that moved the record, an
  # own click among them, counts as anyone's.
  @impl AccessHold
  def access_restored(%{assigns: %{record: nil}} = socket, %{stored: []}), do: socket

  def access_restored(%{assigns: %{record: nil}} = socket, %{stored: [%{id: id} | _]}) do
    %{kind: kind, current_user: actor, current_org: org} = socket.assigns
    open_created(socket, fetch!(kind, id, actor, org))
  end

  def access_restored(%{assigns: %{gone: true}} = socket, _missed), do: socket

  def access_restored(socket, missed) do
    case fetch_latest(socket) do
      :gone -> flag_gone(socket)
      {:ok, record} -> take_in_missed(socket, record, missed)
    end
  end

  # The title is all an unsaved new document has, and it is typed again into the row
  # made for it (`materialize_draft/1`). The last step of a Save cascade can publish.
  @impl AccessHold
  def instead_of({:event, event, params}, %{assigns: %{record: nil}})
      when event in ["validate", "save"] do
    case params do
      %{"form" => %{"title" => title}} when is_binary(title) -> {:new_draft_title, title}
      _no_title -> nil
    end
  end

  def instead_of({:event, _event, _params}, _socket), do: nil

  def instead_of(
        {KilnCMSWeb.ContentEditor.ReferenceInline, {:cascade, ref, _key, _outcome, _title}},
        %{assigns: %{cascade: %{ref: ref, step: step}}}
      ),
      do: {:cascade_timeout, ref, step}

  def instead_of(message, _socket), do: message

  defp reread(kind, id, actor, org),
    do: RoleExpiry.reread(fn -> fetch(kind, id, actor, org) end)

  # `current` is the record as the role that is left reads it. It becomes
  # `@record` only while it is the version the form was built from, since
  # `@record` is what the optimistic lock is judged against
  # (`refresh_saved_record/1`). Otherwise the one held stays, and its private
  # fields are masked here as a read would have.
  defp take_role(socket, current) do
    %{current_user: actor, record: held, release_draft: release_draft} = socket.assigns

    record = if current.lock_version == held.lock_version, do: current, else: held

    socket
    |> assign(:actor, actor)
    |> assign(:tier, KilnCMSWeb.LiveUserAuth.effective_tier(socket))
    |> assign(:record, record)
    # Views computed from what the ended role could read.
    |> cancel_async(:content_intel)
    |> assign(:intel_duplicates, nil)
    |> assign(:compare, nil)
    |> assign(:compare_pick, [])
    |> assign(:restore_preview, nil)
    |> assign(:changes, nil)
    |> assign(:change_preview, nil)
    |> close_conflicts()
    |> close_severity()
    |> reset_picker()
    |> assign_type_fields()
    |> mask_record()
    |> drop_withheld_edits()
    |> load_pick_lists()
    |> load_discussion()
    |> assign(:release_draft, release_draft)
    |> assign_permissions()
    |> refresh_tag_index()
    |> load_around_record()
  end

  defp mask_record(socket),
    do: update(socket, :record, &HiddenFields.drop(&1, socket.assigns.hidden_fields))

  # A value typed into a custom field the ended role alone could write: a save
  # is refused whole for one such field, and its input is gone.
  defp drop_withheld_edits(socket) do
    params = AshPhoenix.Form.params(socket.assigns.form)

    case drop_withheld(params, socket) do
      ^params -> socket
      kept -> assign(socket, :form, AshPhoenix.Form.validate(socket.assigns.form, kept))
    end
  end

  defp drop_withheld(%{"custom_fields" => %{} = custom} = params, %{assigns: assigns}) do
    kept = Map.drop(custom, assigns.hidden_fields ++ assigns.read_only_fields)
    %{params | "custom_fields" => kept}
  end

  defp drop_withheld(params, _socket), do: params

  # No URL state of its own: the one patch this view makes is the unsaved
  # editor becoming the saved one (`materialize_draft/1`), which has already
  # mounted the record by the time the URL follows. LiveView calls
  # `handle_params/3` on every patch, so it must exist.
  @impl true
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  # `?scheduled_at=` from the calendar's "new on this day" picker (#1812): a
  # publish date for a writer who may set one, a proposed one for a writer who
  # may not, nothing for a value that is not a future timestamp
  # (`NewDraft.publish_date/3`). Written when the row is created
  # (`materialize_draft/1`).
  defp new_publish_date(params, actor, org),
    do: NewDraft.publish_date(params["scheduled_at"], actor, org.id)

  defp assign_new_draft(socket, content_type) do
    socket
    |> assign(:kind, content_type.type)
    |> assign(:content_type, content_type)
    |> assign(:reverse_fields, [])
    |> assign(:change_note_required?, false)
    |> assign(:change_note, "")
    |> assign(:change_note_error?, false)
    |> assign(:actor, socket.assigns.current_user)
    |> assign(:record, nil)
    |> assign(:can_restore?, false)
    |> assign(:restore_refusal, nil)
    |> assign(:page_title, gettext("New %{type}", type: String.downcase(content_type.label)))
    |> assign(:form, to_form(%{"title" => ""}, as: :form))
    |> assign(:featured_media, nil)
  end

  # The writer's first commit on `/editor/content/:type/new`: create the row
  # (`NewDraft.create/3` — the scaffold the New button always wrote, same action,
  # actor and tenant), run the record half of mount in THIS process, and patch
  # the URL to the edit route. A patch, not a navigation: the LiveView is not
  # remounted, so the title input the writer is typing in keeps its DOM id
  # (`form_title` in both templates) and LiveView restores its focus and
  # selection after the patch — keystrokes still in the input's debounce are
  # not lost to a reload. `replace: true` so Back leaves the editor instead of
  # returning to a fresh unsaved `/new`.
  #
  # LiveView runs one event at a time per process, so a burst of keystrokes
  # cannot create twice: the first assigns `@record`, and every later event
  # takes the ordinary clauses.
  defp materialize_draft(socket) do
    %{kind: kind, actor: actor, current_org: org} = socket.assigns

    extra =
      case socket.assigns[:new_publish_date] do
        nil -> %{}
        {field, at} -> %{field => at}
      end

    case NewDraft.create(kind, actor, org, extra) do
      {:ok, created} ->
        {:ok, open_created(socket, fetch!(kind, created.id, actor, org))}

      # The grant or role can change between mount and the first commit. When
      # that is why the create was refused, say so the way mount would have;
      # a refusal `may_author?/3` cannot explain keeps the generic flash.
      {:error, %Ash.Error.Forbidden{}} ->
        content_type = socket.assigns.content_type

        if NewDraft.may_author?(actor, org.id, content_type) do
          {:noreply,
           socket
           |> put_flash(:error, gettext("You can't create this content."))
           |> push_navigate(to: ~p"/editor")}
        else
          {:noreply, push_navigate(socket, to: authoring_refused_path(actor, org, content_type))}
        end

      {:error, invalid} ->
        # The flash cannot say why, so the log must: without this line a
        # refused create left nothing to diagnose it by.
        Logger.error(
          "Couldn't create a new #{kind} draft for #{inspect(actor && actor.id)}: " <>
            Exception.message(invalid)
        )

        {:noreply, put_flash(socket, :error, gettext("Couldn't create the draft. Try again."))}
    end
  end

  defp open_created(%{assigns: %{kind: kind}} = socket, record) do
    socket
    |> mount_record(kind, record, %{})
    |> push_patch(to: ~p"/editor/content/#{kind}/#{record.id}", replace: true)
  end

  # The change event a title keystroke sends, replayed into the full editor's
  # `validate` once the row exists — so the typed title lands on the real form
  # and the slug re-derives from it, exactly as the next keystroke would.
  defp title_change(title),
    do: %{"form" => %{"title" => title}, "_target" => ["form", "title"]}

  # The record half of mount — everything keyed on a saved row. Run from
  # `mount/3` for `/editor/content/:type/:id`, and from `materialize_draft/1`
  # when an unsaved new document gets its row.
  defp mount_record(socket, kind, record, params) do
    # Deep-linked from the content list's "Assign" button (#501): open
    # straight to the Settings tab with the assignment form expanded.
    assign_deep_link? = params["assign"] in ["1", "true"]

    actor = socket.assigns.current_user
    org = socket.assigns.current_org
    id = record.id
    content_type = ContentTypes.get!(kind, org)

    topic = Presence.topic(kind, id)

    if connected?(socket) do
      ^topic = Presence.track_editor(self(), kind, id, actor)
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic)
      # Preview-window joins/leaves, so broadcast_preview/1 can no-op
      # while no pop-out is watching.
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, Presence.preview_topic(kind, id))
      # Block discussions: threads and block tasks changing anywhere —
      # another editor's window, the API, `AutoCompleteTasks` on publish,
      # or an editorial-intelligence rule delivering a document-level
      # comment in the background (#946) — arrive as
      # `{:block_thread_changed, _}` / `{:block_task_changed, _}` on the
      # collab topic, which also carries this document's typing
      # indicators. `BroadcastComment` fires that topic unconditionally
      # (block-scoped or the `nil` block_id a document-level comment
      # carries), and the handler below reloads the whole comment list
      # regardless of which block_id it names — so the Document notes
      # panel (which reads `@comments` too) picks up an automation
      # comment through this one subscription, no second one needed.
      Collab.subscribe(kind, record.id)
    end

    socket
    |> assign(:kind, kind)
    |> assign(:content_type, content_type)
    # The other side of every reference that may point at this type and names
    # it (R4): read-only lists of the records connecting here.
    |> assign(:reverse_fields, ReverseFields.for_type(content_type.type, org))
    # Why this change (`KilnCMS.CMS.ChangeNotes`): asked next to Save when the
    # site lists this type. The note rides on a draft's Save and on Publish
    # changes, and is cleared once one of them lands.
    |> assign(
      :change_note_required?,
      ChangeNotes.required?(Accounts.org_id(org), content_type.type)
    )
    |> assign(:change_note, "")
    |> assign(:change_note_error?, false)
    |> assign(:slug_targets, slug_targets(content_type))
    |> assign(:has_excerpt, content_type.excerpt?)
    |> assign(:actor, actor)
    # The last preview link this session minted (Copy preview link), shown
    # until dismissed — `nil` until somebody asks for one.
    |> assign(:share_preview, nil)
    |> assign(:tier, KilnCMSWeb.LiveUserAuth.effective_tier(socket))
    # Whether this site lets editors publish — only which workflow button
    # is OFFERED; the content policy (`Checks.EditorMayPublish`) decides.
    |> assign(
      :editors_can_publish,
      KilnCMS.CMS.EditorialSettings.editors_can_publish?(socket.assigns.current_org)
    )
    |> assign(:block_types, block_types())
    |> assign(:nested_child_types, nested_child_types())
    |> assign(:editors, Presence.editors(kind, id))
    |> assign(:preview_open?, Presence.previews_open?(kind, id))
    # Which page this is, for its own field locks (`FieldLock.returns_to?/2`,
    # #3978) and its form's stamp (`form_stamp/4`). `:earlier_pages` are the
    # processes it says it was on before, as it connects (`resume_page/1`).
    # Not `:recovered_from`, which a replay adds to.
    |> assign(:form_nonce, 8 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower))
    |> assign(:earlier_pages, [])
    |> assign(:opened_at, System.system_time())
    # Advisory field locks (KilnCMS.Collab.FieldLock): the record's lock
    # map as it stands, the field this session is focused on, the open
    # takeover dialog, and the fields a takeover is waiting on us to flush.
    |> assign_locks(if(connected?(socket), do: FieldLock.locks(topic), else: %{}))
    |> assign(:self_field, nil)
    # The field the browser may still hold focus in (#3284): `self_field`
    # without the blur, which a window or tab switch also sends while the
    # input stays the document's active element. See `focused_field_moved?/2`.
    |> assign(:caret_field, nil)
    # The field holding typing the browser has not sent, as `FormFocus`
    # (assets/js/form_focus.js) reports it: a form name, or `nil` for none.
    # `:unknown` until it has, which a page running older JavaScript never does;
    # `caret_field` stands in for it there (#3877).
    |> assign(:unsent_field, :unknown)
    # The stamp and the record of the form the last rebuild replaced, for a
    # report of unsent typing that was on its way meanwhile.
    |> assign(:rebuilt_from, nil)
    # How often "Reload latest" ran, the one remount the person agreed to lose
    # a half-typed date to (assets/js/utc_datetime.js).
    |> assign(:reloads, 0)
    |> assign(:takeover, nil)
    |> assign(:flushing, [])
    # Deep-link focus from an external front end (#355): `?focus=<field>`
    # scrolls to and pulses that field's input on load (block ids use the
    # in-context editor's `?focus=`; this is the custom/core-field twin).
    |> assign(:focus_field, params["focus"])
    # Debounced draft autosave: pending timer ref + status indicator state.
    |> assign(:autosave_timer, nil)
    |> assign(:save_state, :saved)
    # A live document's settings edited since the last Save
    # (docs/working-copy.md) — its text autosaves, its settings do not.
    |> assign(:settings_dirty?, false)
    # Refused saves so far: the Custom fields tab set reselects the tab
    # holding the error after each one (#2653).
    |> assign(:cf_error_attempt, 0)
    |> assign(:inline_dirty, %{})
    # The strip naming record cards whose unsaved edits stopped a reload, a
    # restore or a Save (`CardNotice`); `nil` while there is none.
    |> assign(:card_notice, nil)
    # The records open in a reference field's record cards, whose collab
    # topics this session listens on so a card hears of a trash (#3582,
    # `InlineLifecycle`): card id => %{picker:, topic:, record_id:}.
    |> assign(:inline_watch, %{})
    # How many record cards each top-level picker has open (#3252), picker id
    # => count: the cap of `ReferenceInline.max_open/0` is per form, so each
    # picker is told how many the others hold.
    |> assign(:inline_open, %{})
    # The live component ids of each top-level picker's open cards, picker id
    # => card ids: a cascade only asks a card that is mounted (#3249).
    |> assign(:inline_cards, %{})
    |> assign(:cascade, nil)
    # The lost-update guard's question (#1815): the keys the live page changed
    # after the draft was saved, and what the editor chose for each, while the
    # "Publish changes" panel is open. `nil` when it is closed.
    |> assign(:publish_conflicts, nil)
    |> assign(:custom_conflict_detail, nil)
    |> assign(:conflict_choices, %{})
    # The change-severity question (`KilnCMS.CMS.Severity`), asked when a
    # published edit touches a field the site lists as safety-relevant: `nil`
    # while closed, else `%{action:, resolve:}` of the publish waiting on the
    # answer. The choice never outlives the publish it was made for.
    |> assign(:severity_ask, nil)
    |> assign(:severity_choice, nil)
    |> assign(:severity_error?, false)
    # When the record was last written, by anyone: the stamp the save
    # line shows between saves (`SavedTicker`). Follows `updated_at` so
    # two tabs agree on it.
    |> assign(:saved_at, record.updated_at)
    # Paste/drop image uploads: which block each in-flight file was dropped
    # on, keyed by its (client-unique) file name — see "body_images_anchor".
    |> assign(:body_upload_anchors, %{})
    |> allow_upload(:body_images,
      accept: @body_image_accept,
      max_entries: @body_image_max_entries,
      max_file_size: Ingest.max_image_size(),
      auto_upload: true,
      progress: &handle_body_image_progress/3
    )
    # Uploads from the image picker's own dropzone: the same images and
    # ceiling, but a finished file lands on whatever the drawer was opened
    # for (featured image, social image, a block, a gallery) instead of
    # becoming a new block — see `handle_picker_image_progress/3`.
    |> allow_upload(:picker_images,
      accept: @body_image_accept,
      max_entries: @body_image_max_entries,
      max_file_size: Ingest.max_image_size(),
      auto_upload: true,
      progress: &handle_picker_image_progress/3
    )
    # Debounced comments reload (#1252 review) — see @comments_reload_debounce_ms.
    |> assign(:comments_reload_timer, nil)
    # Set when an optimistic-lock conflict blocks saving until reload.
    |> assign(:conflict, false)
    # Set, with `:conflict`, when the record was trashed or deleted while open
    # (#2332): there is nothing to reload, so saving stays paused for good.
    |> assign(:gone, false)
    # Set when a gone record came back from the trash (#2529): the banner
    # offers "Reload latest" instead of "Back to content".
    |> assign(:restored, false)
    # Bumped on server-driven form replacement (conflict reload, version
    # restore) so rich-text blocks remount and reload TipTap from the new
    # content — `phx-update="ignore"` otherwise keeps the stale editor (#135).
    |> assign(:editor_version, 0)
    # The generation of the form's inputs (#3877), posted with every change as
    # part of `form_stamp/4`. Apart from `editor_version`, which a rebuild under
    # collaboration leaves alone so TipTap is not remounted. The nonce is this
    # mount's own: a counter alone would start again at a value an earlier
    # mount's inputs may still carry.
    |> assign(:form_version, 0)
    # What was saved when this process took over (`own_generation/2`).
    |> assign(:mounted_from, saved_digest(record))
    # The processes this page was on before, by their form nonces, and whether
    # its replay came in (`resume_page/1`, `recover_form/3`).
    |> assign(:recovered_from, [])
    |> assign(:replayed?, false)
    # Keys each schedule input, which LiveView never patches
    # (`phx-update="ignore"`): a new value reaches it by remounting.
    |> assign(:dates_version, Map.from_keys(@schedule_fields, 0))
    # Version compare (#467): the (at most two) history entries picked in the
    # version panel, and the computed diff while the modal is open. Restoring
    # blind is the thing this replaces, so the modal offers Restore itself.
    |> assign(:current_pick, @current_pick)
    |> assign(:compare_pick, [])
    |> assign(:compare, nil)
    # Restore preview (#2294): what a restore would change, shown before the
    # confirm. Both Restore buttons post "restore"; only "confirm_restore"
    # writes, and only for the version this preview shows.
    |> assign(:restore_preview, nil)
    # The History panel's Changes list (the block event log's saves) and the
    # past state one of them is previewing. `nil` until the History tab is
    # opened (`refresh_changes/1`), and for a reader who is shown none.
    |> assign(:changes, nil)
    |> assign(:change_preview, nil)
    # Right inspector rail (Theme A): which panel is showing. All panels stay
    # mounted (form fields must survive submit) — the tab only toggles CSS
    # visibility, never `:if`. Always mounts as `:preview` here (even for
    # the `?assign=1` deep link, switched to `:settings` further below,
    # AFTER `assign_record/2`) — `refresh_preview_html/2` only computes
    # `@preview_html` when `inspector_tab` is `nil`/`:preview` at mount, so
    # defaulting straight to `:settings` left it unassigned and crashed
    # the Preview panel, which stays rendered (CSS-hidden) either way.
    |> assign(:inspector_tab, :preview)
    # Preview render is only refreshed while the Preview tab is showing;
    # this tracks whether an off-tab edit left it needing a re-render.
    |> assign(:preview_stale, false)
    # Side-by-side preview: `:rail` keeps the inspector a narrow column,
    # `:split` widens it to half the editor (`toggle_preview_layout`).
    |> assign(:preview_layout, :rail)
    # AI-assisted SEO drafting (#60). Read once at mount, for this site: its
    # own AI provider (#1557) when it has one switched on, the operator's
    # config otherwise. A provider changed mid-session is picked up by the
    # draft call itself, which resolves again. `seo_drafts`
    # holds the current proposal (never persisted, never broadcast — each
    # editor's suggestions are their own); `seo_dismissed` tracks fields
    # already accepted or waved away so their cards stop rendering.
    |> assign_ai_summary(:seo, KilnCMS.Seo.summary(Accounts.org_id(org)))
    |> assign(:seo_drafting?, false)
    |> assign(:seo_drafts, nil)
    |> assign(:seo_dismissed, MapSet.new())
    # Block-level AI assist (#60) — the body-copy twin of the metadata
    # drafting above, and a separate switch, so a deployment can run one
    # without the other. Read once at mount for the same reason.
    # `assist_block` is the id of the block whose panel is open (nil =
    # closed); only one is ever open, so one suggestion is ever in flight.
    |> assign_ai_summary(
      :assist,
      KilnCMS.Assist.summary(Accounts.org_id(org))
    )
    |> assign(:assist_block, nil)
    |> assign(:assist_action, :rewrite)
    |> assign(:assist_instruction, nil)
    |> assign(:assist_running?, false)
    |> assign(:assist_result, nil)
    # Block-level editorial comments (#404): loaded by `load_discussion/1` (a
    # document's comment volume is small) and refreshed after
    # add/resolve/unresolve. `comment_block` is the id of the block whose
    # thread panel is open (nil = closed, one at a time — same pattern as
    # `assist_block`); `comment_draft` is that panel's textarea value.
    # `?comment=<block_id>` opens that block's thread on arrival — the
    # landing side of the shared preview's comment pins (#802).
    |> assign(:comment_block, params["comment"])
    |> assign(:comment_draft, nil)
    # Mention autocomplete: the candidates for the `@…` currently being
    # typed in the open composer. Filtered in memory from `mention_roster`
    # (loaded once — an org's roster doesn't change mid-session), so a
    # keystroke costs no query. `Notifications.mention_roster/2` is the
    # list `NotifyComment` resolves against after the write, for this
    # document's type (only people who can open its threads), so what the
    # dropdown offers is exactly who a mention reaches. A roster that could
    # not be read is `[]` plus `mentions_unavailable?` (#3052), so the
    # composer says so instead of looking like a site with nobody on it.
    |> assign(
      org
      |> Notifications.fetch_mention_roster(to_string(kind))
      |> mention_roster_assigns()
    )
    |> assign(:mention_suggestions, [])
    # Who is typing into which block's composer, as `block_id => %{name =>
    # timer_ref}`. Transient and never persisted; each entry cancels
    # itself after `@typing_ttl` so a peer who closes the tab mid-word
    # doesn't type forever.
    |> assign(:typing, %{})
    # The task form inside a block's discussion (nil = closed). Separate
    # from `task_draft`, which belongs to the settings panel's
    # document-level assignment — two forms, two drafts, so opening one
    # never half-fills the other.
    |> assign(:block_task_draft, nil)
    # `?threads=unresolved` opens straight onto the blocks needing
    # attention — the landing side of a "here's what's left" link, the
    # same way `?comment=` lands on one block's thread.
    |> assign(:thread_filter, thread_filter_param(params["threads"]))
    # Internal-link suggestions (#377). `nil` = never opened; loading is
    # deferred to first open because it costs a pgvector query plus a
    # record read per neighbour, which no page-load should pay.
    |> assign(:seo_links, nil)
    |> assign(:seo_links_loading?, false)
    # Content intelligence (#339): near-duplicates + tag suggestions, both
    # from the block embeddings this document already has. Same deferral
    # and the same reason as the link suggestions above, doubled — this
    # runs the vector query *and* embeds every unapplied tag name.
    # `nil` = never run; `[]` = ran and found nothing.
    |> assign(:intel_duplicates, nil)
    |> assign(:intel_tags, nil)
    # The tag ranking is partial while the org has tags with no vector yet:
    # `Related.suggest_tags_partial/2` indexes them one window's room at a
    # time. `unindexed` is how many are still out of the ranking (the panel
    # says so); `failed` the ids the embedder answered nothing for, passed
    # back as `:exclude` so the next run moves on instead of re-trying them.
    |> assign(:intel_tags_unindexed, 0)
    |> assign(:intel_tags_failed, [])
    |> assign(:intel_loading?, false)
    # Media picker (image blocks) + relationship pickers (taxonomy, siblings).
    # `picking` is nil (closed), a block index (fill that image block), or
    # `:new` (insert a new image block — opened from the editor chrome).
    |> assign(:picking, nil)
    |> assign(:picked, [])
    |> assign(:media_query, "")
    # nil = not searching (browse the mounted window); a list = DB search
    # results, so the picker also finds items beyond that window.
    |> assign(:picker_media, nil)
    # Unsplash search tab inside the image picker (mirrors `MediaLive`'s
    # own Unsplash tab — see `KilnCMS.Unsplash`). `picker_tab` switches
    # the drawer between the library grid and this search panel;
    # `reset_picker/1` puts it back to `:library` whenever the drawer
    # closes, so reopening it never lands on a stale search.
    |> assign(:unsplash_enabled?, Unsplash.enabled?())
    |> assign(:picker_tab, :library)
    |> assign(:unsplash_query, "")
    |> assign(:unsplash_photos, [])
    |> assign(:unsplash_page, 1)
    |> assign(:unsplash_more?, false)
    |> assign(:unsplash_searching?, false)
    |> assign(:unsplash_importing, MapSet.new())
    # Bumped by `reset_picker/1` each time the drawer closes. An import
    # carries the session it was started in, so a result that lands after
    # the drawer closed (or was reopened, maybe for another target) is told
    # apart from one for the drawer still on screen (#2784).
    |> assign(:picker_session, 0)
    # The dialog that adds one special date to several business hours, or nil.
    |> assign(:special_date, nil)
    |> assign(:file_picking, nil)
    |> assign(:picker_files, nil)
    |> assign(:file_query, "")
    # The A/V picker fills one of three different field pairs on a video
    # block (the media itself, its poster, its caption track), so it
    # carries a `{block_id, field}` target rather than a bare block id
    # like `@file_picking` does — see `open_av_picker`.
    |> assign(:av_picking, nil)
    |> assign(:picker_av, nil)
    |> assign(:av_query, "")
    |> assign(:category_draft, nil)
    |> assign(:category_error, nil)
    |> assign(:tag_query, "")
    |> assign(:max_tags, max_tags())
    |> load_pick_lists()
    # Which tag-picker sections render expanded, and which have rendered at
    # all (#523). Both start empty and are filled by `assign_record/2`
    # below — see `refresh_tag_index/1`.
    |> assign(:tag_sections_open, MapSet.new())
    |> assign(:tag_sections_seen, MapSet.new())
    |> assign(:audiences, audience_options())
    |> assign_type_fields()
    # CRDT collab prototype: when enabled, rich-text blocks sync live
    # between editors over the collab channel (see KilnCMS.Collab.Crdt).
    |> assign(
      :collab_token,
      collab_token(
        actor,
        socket.assigns[:second_factor_verified?],
        socket.assigns[:current_session_jti],
        socket.assigns[:allowlist_stamp]
      )
    )
    # Set when this tab's rich-text blocks could not join the room and edit on
    # their own (#2772): the session then saves its own text, as with
    # collaboration off (`Session.collab_active?/1`).
    |> assign(:collab_solo?, false)
    |> assign(:synced_own?, false)
    # From `record.id`, not the route param: the channel rebuilds the doc
    # key from the record it resolves, and a differently-cased id in the
    # URL would otherwise name the same document under a different key
    # (#655).
    |> assign(:collab_topic, "collab:#{kind}:#{record.id}")
    # The org members eligible to be assigned a task (#501), loaded once (an
    # org's editor roster doesn't change mid-session): only the people who can
    # open a task on this type (`AssigneeReadsContentType`).
    |> assign(:assignable_users, assignable_users(org, kind))
    |> assign(:task_assign_open?, assign_deep_link?)
    |> assign(:task_draft, %{})
    # What the site does with an open task on publish (#818) — the assign
    # form's blank option names it, so the author sees what "site default"
    # means rather than having to go and look.
    |> assign(:auto_complete_default, KilnCMS.CMS.TaskSettings.site_default(org))
    |> assign(:record, record)
    |> load_discussion()
    |> assign_record(record)
    # `?focus=slug` / `?focus=path_alias` names an input in Settings → URL,
    # which the FocusField hook cannot scroll to while the panel is hidden.
    |> open_settings_if_deep_linked(
      assign_deep_link? or params["focus"] in ["slug", "path_alias"]
    )
  end

  # The type's custom fields as the actor's role has them: a private field it
  # may not read is not rendered (nor posted); one it may read but not change
  # renders read-only (#2281).
  defp assign_type_fields(socket) do
    %{kind: kind, content_type: content_type, actor: actor, current_org: org} = socket.assigns
    all_definitions = field_definitions(kind, actor, org)

    {field_definitions, read_only_fields} =
      HiddenFields.console_access(actor, org, content_type, all_definitions)

    hidden_fields =
      for %{name: name} <- all_definitions -- field_definitions, do: name

    socket
    |> assign(:field_definitions, field_definitions)
    # The type's own field-type tokens (#804), off the definitions just
    # loaded — so the live preview derives through exactly the vocabulary
    # `Changes.DeriveSlug` uses, at no extra query.
    |> assign(
      :slug_token_definitions,
      KilnCMS.CMS.Slugs.type_token_definitions(field_definitions)
    )
    # How the type's sections are laid out (#2280); read only when a field
    # is filed under one.
    |> assign(:field_sections, field_sections(content_type, field_definitions, actor, org))
    |> assign(:read_only_fields, read_only_fields)
    |> assign(:hidden_fields, hidden_fields)
    # Who a `:user` field may name (#2044); read only when the type has one.
    |> assign(:site_people, site_people(org, field_definitions))
    # Terms already in use on an open-vocabulary multiple select, which its
    # tag picker suggests beside the options; read only when the type has one.
    |> assign(:select_terms, KilnCMS.CMS.SelectTerms.used(field_definitions))
  end

  # What the media and taxonomy pickers offer, read as the actor.
  defp load_pick_lists(%{assigns: %{actor: actor, current_org: org}} = socket) do
    socket
    |> assign(
      :media,
      # The picker grid needs only these fields; a select keeps 500
      # variants/EXIF-bearing rows out of the editor's heap. Images
      # only (#481 added non-image documents to the library, which the
      # image/gallery/featured/social-image pickers below have no way
      # to render or insert as an `<img>`) — filtered on `content_type`,
      # NOT `width`: a just-uploaded image has `width: nil` until
      # `Media.VariantWorker` runs (see `media_live.ex`), and that
      # window is common enough that a handful of pre-existing tests
      # seed images without ever setting it. `width` is still the right
      # signal for "does this item have a thumbnail to show" (the
      # library grid, `thumb_src/1`) — just not for "is this an image".
      #
      # A NULL `content_type` counts as an image, not excluded: every
      # row was implicitly an image before #481 (documents didn't
      # exist), and plenty of seed data/tests still create rows without
      # setting it. Only a row with a *known, non-image* content_type
      # is confidently a document, below.
      CMS.list_media_items!(
        actor: actor,
        tenant: org,
        query: [
          filter: expr(is_nil(content_type) or ilike(content_type, "image/%")),
          select: [:id, :url, :alt, :caption, :filename],
          sort: [inserted_at: :desc],
          limit: @max_media
        ]
      )
    )
    |> assign(
      :file_media,
      # The document counterpart of `:media` above (#481) — for the
      # file-block picker. `content_type`/`byte_size` are denormalized
      # onto the block at pick time (see `pick_file/2`), same as `alt`
      # is for an image block. Requires an EXPLICIT non-image
      # content_type (see the image filter's comment above) — a row
      # with no content_type at all defaults to the image bucket, not
      # this one. Documents only: video/audio/caption tracks (#494)
      # have their own list below.
      CMS.list_media_items!(
        actor: actor,
        tenant: org,
        query: [
          filter: document_filter(),
          select: [:id, :filename, :content_type, :byte_size, :audience],
          sort: [inserted_at: :desc],
          limit: @max_media
        ]
      )
    )
    |> assign(
      :av_media,
      # Playable media (#494) — video and audio, for the video/audio
      # block pickers. `duration_seconds` and `variants` come along
      # because the picker shows the length and the poster thumbnail,
      # and `duration_seconds` is denormalized onto the block at pick
      # time for the JSON-LD `duration`.
      CMS.list_media_items!(
        actor: actor,
        tenant: org,
        query: [
          filter: av_filter(),
          select: [
            :id,
            :filename,
            :content_type,
            :byte_size,
            :audience,
            :duration_seconds,
            :variants
          ],
          sort: [inserted_at: :desc],
          limit: @max_media
        ]
      )
    )
    # Taxonomy pick-lists are scanned by eye, so they load in alphabetical
    # order rather than whatever Postgres hands back. Tags additionally
    # carry their group, which sections the picker (see `tag_picker/1`).
    |> assign(
      :categories,
      CMS.list_categories!(actor: actor, tenant: org, query: [sort: [name: :asc]])
    )
    # Inline "add a new term" (#1805): offered only where the Taxonomy
    # policies would accept the write. `category_draft` is the open inline
    # name field (`nil` = closed).
    |> assign(:can_create_tag?, InlineTerms.can_create?(:tag, actor, org))
    |> assign(:can_create_category?, InlineTerms.can_create?(:category, actor, org))
    # Three columns, not every column (#528). Cap at `@max_tags` (#1149) —
    # since #638 an unrendered tag is no longer detached by omission, so a
    # bounded window is safe. The filter box queries the full vocabulary;
    # `all_pickable_tags/2` still unions every attached tag so detach stays
    # reachable. See `load_org_tags/3` and `handle_event("filter_tags", …)`.
    |> assign(:tags, load_org_tags(actor, org, socket.assigns.tag_query))
    # `TagGroup`'s primary read is already ordered by position then name.
    #
    # #528 also proposed skipping this read when no tag carries a group —
    # the zero-group case, which is most installs. It is NOT safe, and the
    # suite says so: with no groups loaded, `bucket_for/3` files a tag
    # whose group does not resolve under "Ungrouped", so a tag a
    # collaborator attaches after mount from an out-of-scope group lands
    # there instead of in "Also attached", losing the note explaining where
    # the tag came from. Since #638 a mis-filed tag is no longer *detached*
    # by the next save — the merge verbs only remove what was rendered and
    # unticked — so this is now a labelling question rather than a
    # data-loss one. Still worth one small indexed read: "Ungrouped" tells
    # an editor nothing about why a tag they cannot find in any group is on
    # their post.
    |> assign(:tag_groups, CMS.list_tag_groups!(actor: actor, tenant: org))
  end

  # The document's comments, tasks and release, read as the actor.
  defp load_discussion(socket) do
    %{kind: kind, record: record, actor: actor, current_org: org} = socket.assigns

    socket
    |> assign(:comments, load_comments(kind, record.id, actor, org))
    # Open tasks on this record (#501; usually zero or one). Reloaded after
    # assign/complete.
    |> assign(:tasks, load_tasks(kind, record.id, actor, org))
    # Whether the actor may add to this document's discussion and tasks
    # (`Checks.EditorialAnchorReadable`): an editor whose read scope leaves
    # the type out can open a published document of it, but not its
    # discussion, so the composer and the task forms are not offered. The
    # writes are refused by policy either way.
    |> assign(:can_comment?, can_discuss?(:comment, kind, record, actor, org))
    |> assign(:can_task?, can_discuss?(:task, kind, record, actor, org))
    # Content releases (#500 / #836): the record's pending release, if any,
    # plus the releases it could be added to.
    |> assign_release_state(kind, record.id, actor, org)
  end

  # See the `:inspector_tab` mount comment above for why this runs AFTER
  # `assign_record/2` rather than being folded into the initial assign.
  defp open_settings_if_deep_linked(socket, true), do: assign(socket, :inspector_tab, :settings)
  defp open_settings_if_deep_linked(socket, false), do: socket

  # The content type being edited: from the `:type` param on the generic
  # `/editor/content/:type/:id` route. Returns nil for an unknown type.
  defp content_kind(%{"type" => type}, socket) do
    # Resolve the type within the current site (epic #336) — a dynamic type name
    # only names a type on the org that defined it.
    case ContentTypes.get(type, socket.assigns.current_org) do
      nil -> nil
      ct -> ct.type
    end
  end

  # A block's thread changed — here, in another editor's window, through the
  # API, or an editorial-intelligence rule delivering a document-level
  # comment in the background (#946). The message names the block but
  # carries no rows: each session re-reads with its OWN actor and tenant, so
  # a peer who may no longer read this content simply keeps what it has.
  # Reloading the whole document's list rather than the one block is
  # deliberate — it's one query either way, and the alternative is merging a
  # partial result into an assign that another message may already have moved.
  #
  # Debounced (#1252 review): a single trigger event can fan out several
  # editorial-intelligence reactions into the same Oban batch, each landing a
  # `deliver_as: "comment"` finding — several broadcasts back-to-back for one
  # visible update — so this cancels any pending reload and schedules a fresh
  # one instead of reloading on every single message.
  @impl true
  def handle_info({:block_thread_changed, _block_id}, socket) do
    if ref = socket.assigns.comments_reload_timer, do: Process.cancel_timer(ref)

    timer = Process.send_after(self(), :reload_comments, @comments_reload_debounce_ms)
    {:noreply, assign(socket, :comments_reload_timer, timer)}
  end

  # The debounced reload `{:block_thread_changed, _}` above schedules.
  def handle_info(:reload_comments, socket) do
    {:noreply, socket |> assign(:comments_reload_timer, nil) |> reload_comments()}
  end

  def handle_info({:block_task_changed, _block_id}, socket),
    do: {:noreply, reload_tasks(socket)}

  # A reference field's record cards (#2283) now have, or no longer have,
  # unsaved edits. Kept in its own assign and read only by the unsaved-changes
  # guard: a card edit is a change to *another* record, so it must not touch
  # `save_state` (and so never schedules this record's autosave).
  def handle_info(
        {KilnCMSWeb.ContentEditor.ReferencePicker, {:inline_dirty, name, picker_id, keys}},
        socket
      )
      when is_binary(name) and is_binary(picker_id) and is_list(keys) do
    dirty =
      if keys == [],
        do: Map.delete(socket.assigns.inline_dirty, name),
        else: Map.put(socket.assigns.inline_dirty, name, {picker_id, keys})

    {:noreply, put_inline_dirty(socket, dirty)}
  end

  # A record card read its record (#3582): listen on that record's collab
  # topic while the card is open, so a trash elsewhere reaches the card.
  def handle_info(
        {KilnCMSWeb.ContentEditor.ReferenceInline, {:watch, picker_id, card_id, kind, record_id}},
        socket
      )
      when is_binary(picker_id) and is_binary(card_id) and is_binary(kind) do
    {:noreply, InlineLifecycle.watch(socket, picker_id, card_id, kind, record_id)}
  end

  # A picker's open cards changed (#3582): a closed card stops listening, and
  # the count feeds the form-wide cap on open cards (#3252).
  # Above the `{op, name, arg}` clause below, which this would otherwise match.
  def handle_info(
        {KilnCMSWeb.ContentEditor.ReferencePicker, {:inline_open, picker_id, card_ids}},
        socket
      )
      when is_binary(picker_id) and is_list(card_ids) do
    socket =
      socket
      |> InlineLifecycle.open(picker_id, card_ids)
      |> update(:inline_open, fn open ->
        if card_ids == [],
          do: Map.delete(open, picker_id),
          else: Map.put(open, picker_id, length(card_ids))
      end)
      |> update(:inline_cards, fn cards ->
        if card_ids == [],
          do: Map.delete(cards, picker_id),
          else: Map.put(cards, picker_id, card_ids)
      end)

    {:noreply, socket}
  end

  # A record open in a card was trashed, purged or restored (#3582).
  # `Session` takes the ones about this document; any that reach here name
  # another record, and only a card open on it hears of it.
  def handle_info({:content_lifecycle, event, id}, socket)
      when event in [:trashed, :purged, :restored],
      do: {:noreply, InlineLifecycle.route(socket, event, id)}

  # A card answered the cascade (I3): the next one goes, or, with every card
  # saved, the Save or workflow step that was waiting goes. The first failure
  # stops it, and the parent is not written. A saved card is clean from here:
  # its picker says so too, but only after the step that was waiting has run,
  # and that step must not hold the form for its sake (`dirty_cards_lost/2`).
  def handle_info(
        {KilnCMSWeb.ContentEditor.ReferenceInline, {:cascade, ref, _key, outcome, title}},
        %{assigns: %{cascade: %{ref: ref} = cascade}} = socket
      ) do
    case outcome do
      :ok ->
        {:noreply,
         socket
         |> card_saved(Map.get(cascade, :card))
         |> advance_cascade(%{cascade | saved: cascade.saved + 1})}

      :error ->
        {:noreply, fail_cascade(socket, cascade, title)}

      # The card's record was trashed or deleted before its turn (#3582).
      :gone ->
        {:noreply, fail_cascade_gone(socket, title)}
    end
  end

  def handle_info({KilnCMSWeb.ContentEditor.ReferenceInline, {:cascade, _ref, _, _, _}}, socket),
    do: {:noreply, socket}

  def handle_info(
        {:cascade_timeout, ref, step},
        %{assigns: %{cascade: %{ref: ref, step: step} = cascade}} = socket
      ),
      do: {:noreply, fail_cascade(socket, cascade, nil)}

  def handle_info({:cascade_timeout, _ref, _step}, socket), do: {:noreply, socket}

  # Typed as the new document was being made (`instead_of/2`).
  def handle_info({:new_draft_title, title}, socket),
    do: handle_event("validate", title_change(title), socket)

  # "Paste opening hours" asks for the week it read to be filled in, and for
  # the days in `replace` to be written over. It goes through the same gate as
  # the field's other buttons.
  def handle_info({HoursPaste, {target, read, replace}}, socket),
    do: {:noreply, put_hours(socket, slider_target(target), {:paste, read, replace})}

  # A reference field's picker (R9) asks for a pick, a removal or a reorder;
  # the value lives in the form, so the edit is made here, through the same
  # params-then-validate path as every other list edit.
  def handle_info({KilnCMSWeb.ContentEditor.ReferencePicker, {op, name, arg}}, socket)
      when is_binary(name),
      do: {:noreply, apply_reference_edit(socket, op, name, arg)}

  # The same picker inside a flexible item (#2282) names the item's address and
  # its sub-field; only a pick or a clear of a single reference is written.
  def handle_info({KilnCMSWeb.ContentEditor.ReferencePicker, {:item, at, sub, op, arg}}, socket)
      when is_binary(at) and is_binary(sub) and op in [:put, :remove] do
    value = if op == :put and is_binary(arg), do: arg, else: ""

    if item_value_editable?(socket, at, sub, :reference) do
      {:noreply, put_item_value(socket, at, sub, :reference, value)}
    else
      {name, _segments} = FlexibleItems.parse(at)
      key = FlexibleItems.dom_key(at) <> "-" <> sub
      {:noreply, refuse_reference(socket, name, key)}
    end
  end

  def handle_info(
        {KilnCMSWeb.ContentEditor.ReferencePicker, {:item, _at, _sub, _op, _arg}},
        socket
      ),
      do: {:noreply, socket}

  # One special date for the places ticked in the dialog: first what it would
  # do, then doing it, and undoing it if asked. A group's row is named by its
  # position, so if anything is no longer as the dialog shows it (a co-editor's
  # save came in), nothing is changed.
  def handle_info(
        {KilnCMSWeb.SpecialDateDialog, {:preview, entry, keys, replace?}},
        %{assigns: %{special_date: %{step: :form} = state}} = socket
      ) do
    {values, definitions, places} = special_date_places(socket)

    if Enum.map(places, &Map.delete(&1, :hours?)) ==
         Enum.map(state.places, &Map.delete(&1, :hours?)) do
      how = [only: keys, replace?: replace?]
      {_changed, places} = SpecialDates.add(values, definitions, entry, how)

      status =
        if Enum.any?(places, &SpecialDates.changed?(&1.outcome)), do: :ready, else: :unchanged

      result = %{id: socket.assigns.record.id, title: nil, status: status, places: places}
      state = Map.merge(state, %{step: :preview, entry: entry, how: how, notice: nil})
      {:noreply, assign(socket, :special_date, %{state | results: [result]})}
    else
      {:noreply, special_date_moved(socket, places)}
    end
  end

  def handle_info(
        {KilnCMSWeb.SpecialDateDialog, :apply},
        %{assigns: %{special_date: %{step: :preview, results: [shown]} = state}} = socket
      ) do
    {values, definitions, places} = special_date_places(socket)
    {changed, results} = SpecialDates.add(values, definitions, state.entry, state.how)

    if results == shown.places do
      state = %{state | step: :done, results: [%{shown | status: :edited}]}
      {:noreply, socket |> put_custom_fields(values, changed) |> assign(:special_date, state)}
    else
      {:noreply, special_date_moved(socket, places)}
    end
  end

  def handle_info(
        {KilnCMSWeb.SpecialDateDialog, :undo},
        %{assigns: %{special_date: %{step: :done, results: [done]} = state}} = socket
      ) do
    {values, definitions, _places} = special_date_places(socket)

    {socket, result} =
      case SpecialDates.take_out(values, definitions, state.entry, done.places) do
        {:ok, before} -> {put_custom_fields(socket, values, before), done}
        :error -> {socket, %{done | status: :refused} |> Map.put(:reason, :stale)}
      end

    {:noreply, assign(socket, :special_date, %{state | step: :undone, results: [result]})}
  end

  def handle_info(
        {KilnCMSWeb.SpecialDateDialog, :form},
        %{assigns: %{special_date: %{}}} = socket
      ) do
    {_values, _definitions, places} = special_date_places(socket)
    {:noreply, open_special_date(socket, places)}
  end

  # An upload that finished after a temporary role had ended (`hold_upload/2`).
  def handle_info({:upload_done, upload, ref}, socket) do
    case Enum.find(socket.assigns.uploads[upload].entries, &(&1.ref == ref)) do
      nil -> {:noreply, socket}
      entry when upload == :body_images -> handle_body_image_progress(upload, entry, socket)
      entry -> handle_picker_image_progress(upload, entry, socket)
    end
  end

  # Last. The editor listens on topics it does not own: the collab topic of
  # every record open in a card (#3582), whose message set may grow
  # (`KilnCMS.Collab`). A message nothing above expects is dropped rather than
  # taking the editor down with a `FunctionClauseError`.
  def handle_info(_message, socket), do: {:noreply, socket}

  # Drafting results. Note the double wrap: `start_async` wraps the function's
  # own return, so a successful generation arrives as `{:ok, {_version, {:ok, _}}}`.
  # All three arms must clear `seo_drafting?` or the button stays stuck forever.
  @impl true
  # A plugin field type's hook asked the server something (#1918).
  def handle_async({FieldEvents, _field} = key, result, socket),
    do: {:noreply, FieldEvents.handle_async(key, result, socket)}

  def handle_async(:seo_draft, {:ok, {version, result}}, socket) do
    socket = assign(socket, :seo_drafting?, false)

    cond do
      # A conflict reload or version restore replaced the form while we waited;
      # the suggestion describes content the author is no longer editing.
      version != socket.assigns.editor_version ->
        {:noreply, socket}

      match?({:ok, _draft}, result) ->
        {:ok, draft} = result
        {:noreply, assign(socket, :seo_drafts, draft)}

      true ->
        {:error, reason} = result
        {:noreply, put_flash(socket, :error, seo_error_message(reason))}
    end
  end

  def handle_async(:seo_links, {:ok, suggestions}, socket) do
    {:noreply,
     socket
     |> assign(:seo_links_loading?, false)
     |> assign(:seo_links, suggestions)}
  end

  def handle_async(:seo_links, {:exit, reason}, socket) do
    Logger.warning("Internal-link suggestion task exited: #{KilnCMS.FetchError.describe(reason)}")

    # An empty list rather than nil: nil means "not loaded yet" and would make
    # the panel try again on every open.
    {:noreply, socket |> assign(:seo_links_loading?, false) |> assign(:seo_links, [])}
  end

  # Content intelligence (#339). Stamped with the editor version like the other
  # async results: a run started before a conflict reload describes content the
  # author no longer has, and its tag suggestions would be applied to a form
  # that was replaced underneath them.
  def handle_async(:content_intel, {:ok, {version, %{} = intel}}, socket) do
    if version == socket.assigns.editor_version do
      {duplicates, duplicates_reason} = intel_outcome(intel.duplicates)
      {tags, tags_reason} = intel_outcome(intel.tags)
      index = tag_index(intel.tags)

      socket =
        socket
        |> assign(:intel_loading?, false)
        |> assign(:intel_duplicates, duplicates)
        |> assign(:intel_tags, tags)
        |> assign(:intel_tags_unindexed, index.unindexed)
        |> update(:intel_tags_failed, &Enum.uniq(&1 ++ index.failed))

      # Same reasoning as the `{:exit, reason}` clause below: `[]` alone reads
      # as the panel's ordinary "nothing similar found" empty state, which is a
      # *result* — and a `KilnCMS.LLM.Budget`-blocked call (#1076) is the
      # absence of one. Without the flash the two are indistinguishable, and an
      # author would reasonably publish the duplicate the click never checked.
      # Either reason is shown — whichever call was blocked, the message names
      # why, the same as `seo_error_message/1` does for the SEO panel.
      case duplicates_reason || tags_reason do
        nil -> {:noreply, socket}
        reason -> {:noreply, put_flash(socket, :error, intel_error_message(reason))}
      end
    else
      {:noreply, assign(socket, :intel_loading?, false)}
    end
  end

  # Stopped because the role that asked for it ended (`take_role/2`): nothing
  # failed, and the panel offers to look again.
  def handle_async(:content_intel, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, assign(socket, :intel_loading?, false)}

  def handle_async(:content_intel, {:exit, reason}, socket) do
    Logger.warning("Content intelligence task exited: #{KilnCMS.FetchError.describe(reason)}")

    # `[]`, not nil, so the button stops offering a first run it already made.
    # But `[]` alone renders the panel's ordinary empty state — "Nothing similar
    # found." — which is a *result*, and this is the absence of one. The flash
    # is what carries that difference; without it a crashed analysis is
    # indistinguishable from a clean bill of health, and an author would
    # reasonably publish the duplicate we failed to look for.
    #
    # Only a *task-level* failure lands here (a lost DB connection, say). An
    # embedder that raises does not: `KilnCMS.Cache.fetch/3` wraps it in
    # `Cachex.fetch`, which catches fallback exceptions, so a broken model
    # degrades to an empty suggestion list through the `{:ok, _}` clause above
    # and still reads as "nothing found". Widening that is #851's neighbourhood,
    # not this clause's.
    {:noreply,
     socket
     |> assign(:intel_loading?, false)
     |> assign(:intel_duplicates, [])
     |> assign(:intel_tags, [])
     |> assign(:intel_tags_unindexed, 0)
     |> put_flash(:error, gettext("Couldn't analyze this content. Please try again."))}
  end

  def handle_async(:seo_draft, {:exit, reason}, socket) do
    Logger.warning("SEO drafting task exited: #{KilnCMS.FetchError.describe(reason)}")

    {:noreply,
     socket
     |> assign(:seo_drafting?, false)
     |> put_flash(:error, gettext("Couldn't generate suggestions. Please try again."))}
  end

  # Block assist results (#60). Same double wrap as `:seo_draft`, and one extra
  # stamp: the *block id* the request was made for. `editor_version` catches a
  # conflict reload; the block id catches the author closing the panel and
  # opening another block's while the first was still running, which would
  # otherwise offer block A's prose under block B's Insert button.
  def handle_async(:assist, {:ok, {version, block_id, result}}, socket) do
    socket = assign(socket, :assist_running?, false)

    if version != socket.assigns.editor_version or block_id != socket.assigns.assist_block do
      # Silent, deliberately. Closing the panel or opening another block's
      # cancels the task (`cancel_assist/1`), so reaching here at all means the
      # generator reported inside the race window of an action the author took
      # on purpose. A flash would appear or not depending on timing.
      {:noreply, socket}
    else
      case result do
        {:ok, suggestion} -> {:noreply, assign(socket, :assist_result, suggestion)}
        {:error, reason} -> {:noreply, put_flash(socket, :error, assist_error_message(reason))}
      end
    end
  end

  # A run the author walked away from — see `cancel_assist/1`. Nothing to
  # report: they closed the panel, and `assist_running?` is already false.
  def handle_async(:assist, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:assist, {:exit, reason}, socket) do
    Logger.warning("Block assist task exited: #{KilnCMS.FetchError.describe(reason)}")

    {:noreply,
     socket
     |> assign(:assist_running?, false)
     |> put_flash(:error, gettext("Couldn't generate text. Please try again."))}
  end

  def handle_async(:unsplash_search, result, socket) do
    socket = assign(socket, :unsplash_searching?, false)

    case result do
      # A result for a query the author has since replaced — drop it.
      {:ok, {query, _page, _result}} when query != socket.assigns.unsplash_query ->
        {:noreply, socket}

      {:ok, {_query, page, {:ok, %{photos: photos, more?: more?}}}} ->
        photos = if page == 1, do: photos, else: socket.assigns.unsplash_photos ++ photos

        {:noreply,
         socket
         |> assign(:unsplash_photos, photos)
         |> assign(:unsplash_page, page)
         |> assign(:unsplash_more?, more?)}

      _error ->
        {:noreply,
         put_flash(socket, :error, gettext("Unsplash search failed — please try again."))}
    end
  end

  def handle_async({:unsplash_import, id}, result, socket) do
    socket =
      assign(socket, :unsplash_importing, MapSet.delete(socket.assigns.unsplash_importing, id))

    case result do
      {:ok, {target, {:ok, item}}} ->
        socket
        |> assign(:media, [media_row(item) | socket.assigns.media])
        |> route_imported_item(target, item)
        |> then(&{:noreply, &1})

      _error ->
        {:noreply,
         put_flash(socket, :error, gettext("Couldn't import that photo from Unsplash."))}
    end
  end

  # `@record` is the row — state, lock version, the published text. The form,
  # the block children and the rich-text bodies are built from the WORKING
  # VIEW of it (docs/working-copy.md): a live document with pending changes
  # edits its working copy, and everything the form is seeded from must agree
  # on that or the first autosave would write the published text back over
  # the draft.
  defp assign_record(socket, record) do
    previous = socket.assigns[:form]
    socket = adopt_record(socket, record)
    if previous, do: reset_shifted_hours_pastes(socket, previous)
    socket
  end

  # `assign_record/2` for an autosave, which puts the blank rows a save drops
  # back (`keep_blank_group_rows/2`), so no row changes places.
  defp adopt_record(socket, record) do
    socket = assign(socket, :record, record)
    view = WorkingCopy.view(record)

    socket
    |> assign(:page_title, view.title)
    |> assign(:slug_customized?, slug_customized?(socket))
    |> assign_permissions()
    |> assign(:form, build_form(view, socket.assigns.actor))
    # A form built fresh from the record holds no unsaved settings, so the
    # flag goes with the form it described. A caller that must not lose them
    # either refuses first (`settle_before_workflow/1`, `publish_changes/2`)
    # or puts them back on the new form (`keep_settings_edits/3`).
    |> assign(:settings_dirty?, false)
    |> refresh_featured_media()
    |> refresh_tag_index()
    |> seed_block_children(view)
    |> load_around_record()
  end

  # What the actor may do with `@record`: which buttons, fields and assists are
  # offered. The writes ask again.
  defp assign_permissions(%{assigns: %{record: record}} = socket) do
    socket
    |> assign(:may_write?, may_write?(record, socket.assigns.actor, socket.assigns.current_org))
    |> assign_restore_refusal()
    # Only OFFERS the Settings tab's Move to trash (#2137); `move_to_trash`
    # asks again. Computed when a record is assigned (mount, reload), not on
    # every save: the destroy policy doesn't depend on the record's state, and
    # the handler's own check is the one that counts.
    |> assign(
      :may_trash?,
      ContentTypes.can_destroy?(socket.assigns.kind, record, socket.assigns.actor,
        tenant: record.org_id
      )
    )
    # Only OFFERS the Trash section's Restore from Trash link (#2336). Asks the
    # restore policy, not the destroy one behind `@may_trash?`: today both are
    # admin-only, but they are separate policies and the link is a way to
    # restore. Not `@can_restore?`, which is version restore.
    |> assign(
      :may_open_trash?,
      ContentTypes.can_restore?(socket.assigns.kind, record, socket.assigns.actor,
        tenant: record.org_id
      )
    )
    # Only OFFERS the Copy preview link action; `share_preview` asks again.
    |> assign(:may_share_preview?, PreviewToken.mintable?(record, socket.assigns.actor))
    # Recomputed alongside `may_write?` and for the same reason: a reload that
    # lands a change (a publish, a re-scoped grant) must re-evaluate both.
    |> assign(
      :may_suggest_seo?,
      may_write_fields?(
        record,
        socket.assigns.actor,
        socket.assigns.current_org,
        seo_suggestion_fields()
      )
    )
    |> assign(
      :may_assist_blocks?,
      may_write_fields?(record, socket.assigns.actor, socket.assigns.current_org, ["blocks"])
    )
  end

  # What the page shows beside the form, read as the actor.
  defp load_around_record(socket) do
    socket
    |> refresh_preview()
    |> load_versions()
    |> load_translations()
    |> load_fragment_options()
    |> load_redirects()
    |> load_links()
    |> load_tree()
  end

  # Where this document sits, and where it could sit (#1597, D21). Refreshed
  # with the record, so a move is reflected without a reload — and so the
  # options never go stale against a tree another editor has changed under us.
  #
  # Both reads go through `ContentTree`, which offers only placements the
  # `:move` write would accept. A new draft has no id and nothing to move, so
  # it is skipped entirely rather than reading the whole type for a picker the
  # inspector will not render.
  defp load_tree(%{assigns: %{record: %{id: nil}}} = socket),
    do: socket |> assign(:parent_options, []) |> assign(:parent_path, [])

  defp load_tree(socket) do
    %{record: record, kind: kind, actor: actor, current_org: org} = socket.assigns
    opts = [actor: actor, tenant: org]

    socket
    |> assign(:parent_options, ContentTree.candidate_parents(kind, record, opts))
    |> assign(:parent_path, ContentTree.ancestors(kind, record, opts))
  end

  attr :value, :string, required: true
  attr :error?, :boolean, default: false
  attr :published?, :boolean, default: false

  # Why this change (`KilnCMS.CMS.ChangeNotes`), for a type the site lists. Named
  # outside the editor form's params with a `phx-change` of its own, so typing
  # here never marks the record dirty; Save and Publish changes carry it.
  defp change_note_input(assigns) do
    ~H"""
    <div id="change-note" class="border-b border-base-content/10 bg-base-100 px-4 py-2">
      <label for="change-note-input" class="mb-1 block text-xs font-medium text-base-content/70">
        {if @published?,
          do: gettext("Why this change? Asked when you publish your changes."),
          else: gettext("Why this change? Asked when you save.")}
      </label>
      <input
        type="text"
        id="change-note-input"
        name="_kiln_change_note"
        value={@value}
        phx-change="change_note"
        phx-debounce="300"
        maxlength={ChangeNotes.max_length()}
        autocomplete="off"
        placeholder={gettext("For example: dose corrected to match the cited source")}
        aria-invalid={@error? && "true"}
        aria-describedby={@error? && "change-note-error"}
        class={["field-input w-full text-sm", @error? && "border-error"]}
      />
      <p :if={@error?} id="change-note-error" class="mt-1 text-xs text-error">
        {gettext("Say why you made this change.")}
      </p>
    </div>
    """
  end

  attr :choice, :string, default: nil
  attr :error?, :boolean, default: false

  # How much a published edit matters (`KilnCMS.CMS.Severity`), asked when the
  # edit touches a field the site lists as safety-relevant. Empty until the
  # editor picks; Publish stays off until then. Buttons, not radios, because
  # this renders inside the editor's own form and a radio would post with it.
  defp severity_ask(assigns) do
    assigns = assign(assigns, :options, severity_options())

    ~H"""
    <div
      id="severity-ask"
      role="group"
      aria-labelledby="severity-ask-title"
      class="card card-pad border border-warning/40 bg-warning/5"
    >
      <h2 id="severity-ask-title" class="text-sm font-medium">
        {gettext("How much does this change matter?")}
      </h2>
      <p class="mt-1 text-sm text-base-content/70">
        {gettext(
          "This edit touches a field your site marks as safety-relevant. Sites that read this content use your answer to decide how loudly to surface the change."
        )}
      </p>
      <div class="mt-3 grid gap-2 sm:grid-cols-3">
        <button
          :for={{value, label, hint} <- @options}
          id={"severity-#{value}"}
          type="button"
          phx-click="severity_choose"
          phx-value-severity={value}
          aria-pressed={to_string(@choice == value)}
          class={[
            "rounded-lg border p-3 text-left transition-colors duration-150",
            if(@choice == value,
              do: "border-primary bg-primary/10",
              else: "border-base-content/15 hover:bg-base-200"
            )
          ]}
        >
          <span class="block text-sm font-medium">{label}</span>
          <span class="mt-0.5 block text-xs text-base-content/70">{hint}</span>
        </button>
      </div>
      <p
        :if={@error?}
        id="severity-ask-error"
        role="alert"
        class="mt-2 flex items-center gap-1 text-sm text-error"
      >
        <.icon name="hero-exclamation-circle" class="size-4" />
        {gettext("Choose how much this change matters before publishing.")}
      </p>
      <div class="mt-3 flex justify-end gap-2">
        <button type="button" phx-click="severity_cancel" class="btn btn-sm btn-default">
          {gettext("Cancel")}
        </button>
        <button
          id="severity-confirm"
          type="button"
          phx-click="severity_confirm"
          phx-disable-with={gettext("Publishing…")}
          disabled={is_nil(@choice)}
          class="btn btn-sm btn-primary"
        >
          {gettext("Publish")}
        </button>
      </div>
    </div>
    """
  end

  defp severity_options do
    [
      {"critical", gettext("Critical"),
       gettext("Sites should surface this prominently, like a safety or legal correction.")},
      {"notable", gettext("Notable"),
       gettext("Worth knowing about, but not urgent: a real correction or addition.")},
      {"routine", gettext("Routine"),
       gettext("Nothing to alert anyone about: wording, formatting, housekeeping.")}
    ]
  end

  attr :keys, :list, required: true
  attr :choices, :map, required: true
  attr :resource, :atom, required: true
  # Per-key detail for the whole-map "custom_fields" row (#2294): entries, the
  # definitions by name, and the resolved media / reference labels.
  attr :custom_detail, :map, default: nil

  # The lost-update guard's question (#1815), asked before "Publish changes"
  # would overwrite a live value someone changed after the draft was saved.
  # Buttons, not a form: this renders inside the editor's own form.
  defp publish_conflicts(assigns) do
    ~H"""
    <div
      id="publish-conflicts"
      role="alertdialog"
      aria-labelledby="publish-conflicts-title"
      class="card card-pad border border-warning/40 bg-warning/5"
    >
      <h2 id="publish-conflicts-title" class="text-sm font-medium">
        {gettext("Someone changed the live page after you saved your draft")}
      </h2>
      <p class="mt-1 text-sm text-base-content/70">
        {gettext(
          "These fields were changed on the live page since then. For each one, keep the live version or publish yours."
        )}
      </p>
      <ul class="mt-3 divide-y divide-base-content/10">
        <li
          :for={key <- @keys}
          id={"publish-conflict-#{key}"}
          class="flex flex-wrap items-center justify-between gap-2 py-2"
        >
          <span class="text-sm font-medium">{held_key_label(@resource, key)}</span>
          <VersionDiffComponents.entry_detail
            :if={key == "custom_fields" && @custom_detail}
            id="publish-conflict-custom_fields-detail"
            entries={@custom_detail.entries}
            definitions={@custom_detail.definitions}
            display={@custom_detail.display}
          />
          <span class="flex gap-1">
            <button
              type="button"
              phx-click="conflict_choose"
              phx-value-key={key}
              phx-value-choice="theirs"
              aria-pressed={to_string(@choices[key] == "theirs")}
              class={[
                "btn btn-sm",
                if(@choices[key] == "theirs", do: "btn-primary", else: "btn-default")
              ]}
            >
              {gettext("Keep the live version")}
            </button>
            <button
              type="button"
              phx-click="conflict_choose"
              phx-value-key={key}
              phx-value-choice="mine"
              aria-pressed={to_string(@choices[key] == "mine")}
              class={[
                "btn btn-sm",
                if(@choices[key] == "mine", do: "btn-primary", else: "btn-default")
              ]}
            >
              {gettext("Use mine")}
            </button>
          </span>
        </li>
      </ul>
      <div class="mt-3 flex flex-wrap gap-2">
        <button
          type="button"
          phx-click="conflict_choose_all"
          phx-value-choice="theirs"
          class="btn btn-sm btn-default"
        >
          {gettext("Keep all live versions")}
        </button>
        <button
          type="button"
          phx-click="conflict_choose_all"
          phx-value-choice="mine"
          class="btn btn-sm btn-default"
        >
          {gettext("Use all of mine")}
        </button>
        <span class="ml-auto flex gap-2">
          <button type="button" phx-click="conflict_cancel" class="btn btn-sm btn-default">
            {gettext("Cancel")}
          </button>
          <button
            id="publish-conflicts-confirm"
            type="button"
            phx-click="conflict_publish"
            disabled={map_size(@choices) < length(@keys)}
            class="btn btn-sm btn-primary"
          >
            {gettext("Publish changes")}
          </button>
        </span>
      </div>
    </div>
    """
  end

  # Whether the actor may WRITE this record — the authorization both AI-assist
  # affordances need and a read-only viewer lacks (#550). The route's editor-tier
  # gate and the mount read-check are coarser: they admit a reviewer or a
  # read-only-on-one-type role who can OPEN someone else's draft, and both
  # `seo_suggest` and `assist_run` bill an org LLM run, so read access must not
  # be enough to spend that budget. Keyed on `:autosave` — the action the editor
  # actually persists through, and the same gate the collab channel admits
  # editors with (`KilnCMSWeb.CollabChannel`). Recomputed here (not once at
  # mount) so a reload that lands a state change — e.g. a publish — re-evaluates.
  defp may_write?(record, actor, org), do: Ash.can?({record, :autosave}, actor, tenant: org)

  @doc false
  # Whether the actor may change ALL of `fields` on this record's type (#868).
  #
  # `may_write?/3` cannot answer this. It is `Ash.can?`, and `Ash.can?` builds
  # the changeset with **empty input** — while `Changes.EnforceFieldGrants`
  # only raises a violation for an attribute that was `supplied?`. So no field
  # is ever supplied during the check, no error is ever added, and every
  # field-granted editor passes a gate the save will then refuse field by
  # field. A *change* is structurally invisible to `Ash.can?`; asking the same
  # question the change asks is the only way to get the same answer.
  #
  # Mirrors the change exactly, including the tier condition: grants bind an
  # effective **editor**, and effective admins are exempt (the policy bypass).
  # Getting that wrong in the other direction would hide the control from an
  # admin who happens to carry a `field_grants` entry.
  defp may_write_fields?(record, actor, org, fields) do
    Enum.any?(fields, &field_granted?(record, actor, org, &1))
  end

  # One field. `may_write_fields?/4` is `any?` over these rather than `all?`
  # because each suggestion is accepted on its own (`seo_accept` writes exactly
  # one attribute) — an editor granted `seo_title` alone can take that card and
  # save cleanly, so hiding the whole panel from them would be a second bug in
  # the opposite direction. The per-card accept re-checks with this.
  defp field_granted?(record, actor, org, field) do
    if Scoping.effective_tier(actor, org) == :editor do
      case Scoping.field_grant(actor, org, ContentTypes.grant_key(record)) do
        nil -> true
        allowed -> field in allowed
      end
    else
      true
    end
  end

  # Whether the slug is the author's own (pinned) or still auto-derived — while
  # not customized, editing a slug-source field re-derives the slug live
  # (WordPress-style). Published/scheduled content is always treated as pinned:
  # a title edit must never silently move a live URL. The `untitled-<n>`
  # scaffold slug stamped by the list view's "New" button counts as underived.
  defp slug_customized?(socket) do
    record = socket.assigns.record

    if record.state != :draft do
      true
    else
      derived =
        KilnCMS.CMS.Slugs.derive_base(
          socket.assigns.content_type.slug_pattern,
          slug_context(socket),
          slug_token_definitions(socket)
        )

      not KilnCMS.CMS.Slugs.underived?(record.slug, derived)
    end
  end

  # Keep the slug tracking its source fields until the author pins it by
  # typing in the slug field themselves (see `slug_customized?/1`). Clearing
  # the slug field unpins it — derivation resumes, and `DeriveSlug` fills any
  # blank on save. Which fields count as sources depends on the type's pattern
  # (`slug_targets/1`, computed at mount): category/date edits only re-derive
  # when the pattern actually uses those tokens.
  defp sync_slug(params, target, socket) do
    cond do
      target == ["form", "slug"] ->
        {params, assign(socket, :slug_customized?, String.trim(params["slug"] || "") != "")}

      target in socket.assigns.slug_targets and not socket.assigns.slug_customized? ->
        {Map.put(params, "slug", derive_unique_slug(socket, params)), socket}

      true ->
        {params, socket}
    end
  end

  # The type's extra token definitions (#804), resolved at mount and kept in
  # assigns: `Slugs.descriptor_token_definitions/4` can read FieldDefinition
  # rows, and this is consulted on every keystroke that touches a slug source.
  defp slug_token_definitions(socket), do: socket.assigns[:slug_token_definitions] || []

  defp slug_targets(ct) do
    [["form", "title"], ["form", "seo_keywords"]] ++
      if(Slug.Pattern.uses?(ct.slug_pattern, "category"),
        do: [["form", "category_id"]],
        else: []
      ) ++
      if(Slug.Pattern.uses_dates?(ct.slug_pattern), do: [["form", "scheduled_at"]], else: [])
  end

  # Derivation + pathauto-style dedupe, so the slug shown live is the one that
  # will actually save ("guide-kiln-2" when "guide-kiln" is taken). Shares
  # `Slugs.derive_base/3` with the resource-level `DeriveSlug` change —
  # including the type's own field-type tokens (#804), without which the
  # preview and the save disagreed and every draft read as author-pinned.
  defp derive_unique_slug(socket, params) do
    base =
      KilnCMS.CMS.Slugs.derive_base(
        socket.assigns.content_type.slug_pattern,
        slug_context(socket, params),
        slug_token_definitions(socket)
      )

    if base == "",
      do: "",
      else: KilnCMS.CMS.Slugs.ensure_unique(base, slug_scope(socket))
  end

  # Token inputs for pattern expansion — from the live form params when given
  # (a keystroke), else the record (mount/reload). The date anchor mirrors
  # `DeriveSlug`: publish date, else the (live) scheduled date, else the
  # record's creation date — stable across sessions, so reopening a draft
  # tomorrow can't flip it to "pinned".
  defp slug_context(socket, params \\ nil) do
    record = socket.assigns.record

    %{
      title: param_or(params, "title", record.title),
      seo_keywords: param_or(params, "seo_keywords", Map.get(record, :seo_keywords)),
      category_slug: category_slug(socket, param_or(params, "category_id", record.category_id)),
      # String keys, matching `Slugs.changeset_custom_fields/2` and what a
      # `[field:<name>]` resolver looks up. Omitted entirely before #804, so a
      # field-token pattern never previewed the same slug it saved.
      custom_fields: slug_custom_fields(record, params),
      date: slug_date(record, params)
    }
  end

  defp slug_custom_fields(record, params) do
    case params && params["custom_fields"] do
      %{} = posted -> Map.new(posted, fn {key, value} -> {to_string(key), value} end)
      _absent -> stringify_custom_fields(Map.get(record, :custom_fields))
    end
  end

  defp stringify_custom_fields(%{} = fields),
    do: Map.new(fields, fn {key, value} -> {to_string(key), value} end)

  defp stringify_custom_fields(_other), do: %{}

  defp param_or(nil, _key, fallback), do: fallback
  defp param_or(params, key, fallback), do: params[key] || fallback

  defp slug_date(record, params) do
    record.published_at || form_scheduled_at(params) || record.scheduled_at ||
      record.inserted_at
  end

  # The scheduling panel's (UTC) value as typed, so date tokens track it live.
  defp form_scheduled_at(nil), do: nil

  defp form_scheduled_at(params) do
    with value when is_binary(value) and value != "" <- params["scheduled_at"],
         {:ok, datetime, _offset} <- DateTime.from_iso8601(String.replace(value, " ", "T")) do
      datetime
    else
      _ -> nil
    end
  end

  # Category slugs resolve from the mount-time list (the same one the select
  # offers, so every pickable id is present). A rename by another user
  # mid-session isn't reflected until reopen — consistent with the rest of the
  # mount-scoped assigns.
  defp category_slug(socket, category_id) do
    Enum.find_value(socket.assigns.categories, fn category ->
      category.id == category_id && category.slug
    end)
  end

  defp slug_scope(socket) do
    KilnCMS.CMS.Slugs.unique_scope(
      socket.assigns.content_type,
      socket.assigns.record,
      socket.assigns.current_org
    )
  end

  # Seed the socket-managed children of every stored `columns` block, keyed by the
  # block's stable id (#335). Children live in socket state (not bound form
  # inputs) because a `{:array, :map}` field isn't an AshPhoenix sub-form; they're
  # injected back into the form params on every validate/save so the form — and
  # thus the preview and the eventual write — stays in sync. See `inject_children/2`.
  defp seed_block_children(socket, record) do
    # Rich-text bodies (Portable Text) held in socket state, keyed by block id
    # (or "idx-N" for a not-yet-saved block) and injected into the form params
    # on every validate/save/autosave — see inject_rich_bodies/2. Seeded from
    # the stored blocks on every record (re)load: the rendered form only
    # round-trips `legacy_html`, so without the seed a save that never touched
    # a PT-backed block would replace its `body` with the empty default. The
    # TipTap hook's pushes then overwrite the seeded entry as the author types.
    rich_bodies =
      record.blocks
      |> KilnCMS.CMS.TypedBlocks.to_typed()
      |> Enum.filter(&match?(%KilnCMS.Blocks.RichText{body: [_ | _]}, &1))
      |> Map.new(fn %KilnCMS.Blocks.RichText{} = b -> {b.id, b.body} end)

    socket
    |> assign(:block_children, column_children(record))
    |> assign(:rich_bodies, rich_bodies)
  end

  defp column_children(record) do
    record.blocks
    |> KilnCMS.CMS.TypedBlocks.to_typed()
    |> Enum.filter(&match?(%KilnCMS.Blocks.Columns{}, &1))
    |> Map.new(fn %KilnCMS.Blocks.Columns{} = c -> {c.id, normalize_columns(c.columns)} end)
  end

  # Per-locale coverage for the Translations panel (only rendered when the
  # install has more than one locale).
  # Candidates for the fragment picker (#479): published documents of every
  # content type, most recent first, bounded.
  #
  # Published-only because a fragment pointing at a draft expands to nothing —
  # offering one would be a picker whose choices silently do not render. Loaded
  # once per editor mount rather than per keystroke: it feeds a `<select>`, and
  # the cap is what keeps that select usable as much as what keeps the query
  # cheap.
  @fragment_option_limit 200

  defp load_fragment_options(socket) do
    org = socket.assigns.current_org

    options =
      for ct <- ContentTypes.all() ++ ContentTypes.dynamic_all(org),
          record <-
            ContentTypes.list!(ct,
              actor: socket.assigns.actor,
              tenant: org,
              query: [
                filter: [state: :published],
                select: [:id, :title, :updated_at],
                sort: [updated_at: :desc],
                limit: @fragment_option_limit
              ]
            ) do
        {"#{record.title} (#{ct.label})", "#{ct.type}:#{record.id}"}
      end

    assign(socket, :fragment_options, options)
  end

  # The option list, with the block's own current reference guaranteed present.
  #
  # `@fragment_options` is published-only and capped, so a target that was
  # unpublished (or has simply aged out of the cap) would match no option — the
  # browser would fall back to the prompt, and the next `phx-change` would post
  # a blank, clearing a reference on a block nobody touched. The stored value is
  # prepended instead, labelled so the editor can see what happened.
  defp fragment_options_for(options, bf) do
    bf[:ref].value |> fragment_ref_value() |> ensure_option(options)
  end

  defp ensure_option("", options), do: options

  defp ensure_option(current, options) do
    if Enum.any?(options, fn {_label, value} -> value == current end),
      do: options,
      else: [{gettext("Current target (unpublished or not listed)"), current} | options]
  end

  # The stored `%{"type" =>, "id" =>}` as the picker's `"type:id"` option value.
  defp fragment_ref_value(%{"type" => type, "id" => id}) when is_binary(id), do: "#{type}:#{id}"
  defp fragment_ref_value(%{type: type, id: id}) when is_binary(id), do: "#{type}:#{id}"
  defp fragment_ref_value(_ref), do: ""

  defp load_translations(socket) do
    coverage =
      KilnCMS.CMS.Translations.coverage(socket.assigns.kind, socket.assigns.record,
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org
      )

    socket
    |> assign(:translations, coverage)
    # Field-level localization (#1327): which fields are shared with the
    # other locale variants (read-only on a translation) and what an empty
    # fallback field inherits. Built from the coverage just read.
    |> assign(
      :localization,
      KilnCMSWeb.ContentEditor.Localization.build(
        socket.assigns.record,
        Map.get(socket.assigns, :field_definitions, []),
        coverage
      )
    )
  end

  # The redirects standing under this record's address: every retired path
  # that 301s to it (`Changes.RecordSlugRedirect`), newest first. Reloaded from
  # `assign_record/2` rather than once at mount because the set moves with the
  # record — a published slug or alias save leaves one behind, and so does a
  # restore (the change re-fires from a `before_action` write, #691) — and the
  # list has to be right the moment the save that created a row lands.
  #
  # Read as the actor: `Redirect`'s read policy is world-readable (delivery
  # serves the same map to anyone), so nothing is hidden and no bypass is
  # needed. Keyed on the type descriptor's name the way the recording change
  # keys it, so a dynamic entry finds its rows too.
  defp load_redirects(socket) do
    redirects =
      CMS.list_redirects!(
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        query: [
          filter: [
            target_type: to_string(socket.assigns.content_type.type),
            target_id: socket.assigns.record.id
          ],
          sort: [inserted_at: :desc]
        ]
      )

    assign(socket, :redirects, redirects)
  end

  # "What links here" and this record's broken references (#1594), from the
  # `ContentLink` edges. Both are read as the actor, so an editor scoped away
  # from a type is not shown a referrer they could not open. Reloaded with the
  # record: a save can add or clear a reference.
  @backlinks_shown 20

  defp load_links(socket) do
    %{record: record, actor: actor, current_org: org} = socket.assigns
    opts = [actor: actor, tenant: org]
    backlinks = ContentLinks.backlinks(record, opts)

    socket
    |> assign(:backlink_count, length(backlinks))
    |> assign(:backlinks, backlinks |> Enum.take(@backlinks_shown) |> Enum.map(&backlink_row/1))
    |> assign(:broken_references, ContentLinks.broken(record, opts))
  end

  defp backlink_row(%{link: link, source: source}) do
    %{
      id: source.id,
      title: source.title,
      state: source.state,
      field: link.field,
      kind: link.kind,
      editor_type: link.source_type || ContentTypes.type_name_for(source)
    }
  end

  defp load_versions(socket) do
    opts = [
      actor: socket.assigns.actor,
      # Version twins are tenant-strict (#419) — history reads carry the org.
      tenant: socket.assigns.current_org,
      query: [
        filter: [version_source_id: socket.assigns.record.id],
        sort: [version_inserted_at: :desc],
        limit: 15
      ]
    ]

    versions = list_versions(socket.assigns.kind, opts)

    socket
    |> assign(:versions, versions)
    |> refresh_compare(versions)
    |> refresh_changes()
  end

  # The History panel's Changes list: the record's recent saves, from the
  # block event log. Read only while that panel is showing: when it is opened
  # (`show_inspector_tab/2`) and, through `load_versions/1`, after each save
  # and reload. Never at mount on another tab, so an editor who does not open
  # History pays no query for it.
  defp refresh_changes(socket) do
    if socket.assigns[:inspector_tab] == :history and socket.assigns[:record],
      do: assign(socket, :changes, read_changes(socket)),
      else: socket
  end

  # `nil` for a reader who is shown no list (`changes_visible?/1`); an empty
  # list for a type whose saves record nothing.
  #
  # The document is the one this page loaded as the signed-in user, under
  # their org: id, type and org all come from assigns, never from an event.
  # `History.changes/3` reads as the system actor and would answer for any
  # document it was handed.
  defp read_changes(socket) do
    %{record: record, current_org: org} = socket.assigns

    if changes_visible?(socket) do
      changes =
        case RecordBlockEvents.document_type(record.__struct__) do
          nil -> %{saves: [], older: :none}
          type -> History.changes(type, record.id, org_id: Accounts.org_id(org))
        end

      names = Map.new(socket.assigns.assignable_users, fn {label, id} -> {id, label} end)
      %{changes | saves: Enum.map(changes.saves, &Map.put(&1, :who, change_author(&1, names)))}
    end
  end

  # Who the Changes list is for: whoever reads this type's editorial work,
  # the rule the record's version history follows (`ReadableContentType` in
  # `KilnCMS.CMS.VersionPolicies`), since the log holds the same block bodies,
  # drafts included. An editor scoped away from the type can still open a
  # published document of it and must not see its drafts here. Asked through
  # `EditorialReadScope`, not `Ash.can?` on the version read: that policy has
  # a filter check beside it, so `can?` answers "maybe" for everyone.
  #
  # `blocks` is never among the hidden fields today (a read restriction hides
  # private custom fields only, `KilnCMS.CMS.HiddenFields`). Asked anyway: if
  # it ever is, this list must not be the way around it.
  defp changes_visible?(socket) do
    %{kind: kind, actor: actor, current_org: org, hidden_fields: hidden} = socket.assigns

    "blocks" not in hidden and EditorialReadScope.reader?(actor, org, to_string(kind))
  end

  # The roster the task picker already holds: this site's editors and admins
  # who read the type. A save by anyone else (a removed member, an editor
  # since scoped away) is not named.
  defp change_author(%{actor_id: nil}, _names), do: gettext("System or API")
  defp change_author(%{actor_id: id}, names), do: Map.get(names, id, gettext("Another person"))

  # The record was re-read, so anything derived from it is stale. Two ways that
  # bites an open comparison:
  #
  #   * A picked version can be *gone* — autosave coalescing prunes superseded
  #     snapshots (#32) on every debounced save. Drop the pick, close the
  #     comparison, and say why; silently emptying the panel reads as a bug.
  #   * The "Current draft" side can have *moved* — a pending autosave firing
  #     while the modal is open leaves it describing a document that no longer
  #     exists, which is exactly what `build_compare/2` refuses to do elsewhere.
  #     Recompute rather than close: the editor is mid-read.
  defp refresh_compare(socket, versions) do
    picks = socket.assigns.compare_pick
    live = MapSet.new(versions, & &1.id)
    kept = Enum.filter(picks, &(&1 == @current_pick or MapSet.member?(live, &1)))

    cond do
      kept != picks and socket.assigns.compare ->
        socket
        |> assign(:compare_pick, kept)
        |> assign(:compare, nil)
        |> put_flash(:info, gettext("A version you were comparing was superseded."))

      kept != picks ->
        assign(socket, :compare_pick, kept)

      socket.assigns.compare ->
        case build_compare(socket, picks) do
          {:ok, compare} -> assign(socket, :compare, compare)
          :error -> assign(socket, :compare, nil)
        end

      true ->
        socket
    end
  end

  defp build_form(record, actor) do
    # Blocks are authored as native `Ash.Type.Union` member sub-forms (Kiln v2):
    # each block sub-form is a typed block resource (Heading/Image/…), so fields
    # bind straight to the typed attributes. The update is scoped to the record's
    # own org (epic #336) so a save stays in the site it was loaded from.
    record
    |> ensure_block_ids()
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: record.org_id,
      forms: [auto?: true],
      # A draft's Save asks for a change note when the site lists the type
      # (`Changes.RecordChangeNote` judges, at submit only).
      context: %{require_change_note: true},
      prepare_source: &AccessHold.note_stored/1
    )
    |> to_form()
  end

  @doc false
  # The mount's mention assigns from `Notifications.fetch_mention_roster/2`'s
  # answer (#3052): a failed read suggests no one and says so in the composer.
  def mention_roster_assigns({:ok, roster}),
    do: [mention_roster: roster, mentions_unavailable?: false]

  def mention_roster_assigns(:error), do: [mention_roster: [], mentions_unavailable?: true]

  # --- generic dispatch to the per-kind code interfaces (via the registry) ---

  defp fetch!(kind, id, actor, org) do
    kind
    |> ContentTypes.get_record!(id, record_opts(kind, actor, org))
    # The pickers show the working copy's tags and related content (#1815);
    # the attributes stay the row's, which every save is judged against.
    |> WorkingCopy.with_held_relationships(actor: actor, tenant: org)
  end

  # `fetch!/4` for a record that may have gone from under an open editor: a
  # peer moved it to the trash or purged it (#2332). `:gone` when the read
  # finds nothing; any other failure is returned for the caller to decide.
  @doc false
  def fetch(kind, id, actor, org) do
    case ContentTypes.get_record(kind, id, record_opts(kind, actor, org)) do
      {:ok, record} ->
        {:ok, WorkingCopy.with_held_relationships(record, actor: actor, tenant: org)}

      {:error, error} ->
        if InlineEditing.not_found?(error), do: :gone, else: {:error, error}
    end
  end

  # Whether this session's record is gone (#2332). Asked after a write was
  # refused as stale, to tell "someone else saved" from "someone trashed it".
  @doc false
  def gone?(socket) do
    %{kind: kind, record: record, actor: actor, current_org: org} = socket.assigns
    fetch(kind, record.id, actor, org) == :gone
  end

  # Scope the load to the current site's org (epic #336) so an editor on one
  # site's subdomain can only open that site's content.
  defp record_opts(kind, actor, org) do
    [
      actor: actor,
      tenant: org,
      # `health`/`due_at` are expression calculations, so they cost a couple of
      # columns in the same SELECT rather than a second query
      # (docs/content-lifecycles.md).
      load: [:category, :featured_image, :tags, :health, :due_at, related_name(kind)]
    ]
  end

  # `<select>` options for the consumer-facing audience (KilnCMS.CMS.Audiences):
  # `{humanized label, atom value}`. The select is only rendered when more than
  # one audience is configured (see the template).

  defp audience_options do
    Enum.map(KilnCMS.CMS.Audiences.all(), &{Phoenix.Naming.humanize(&1), &1})
  end

  # The self-referential m2m relationship/argument names follow the convention
  # `related_<type>s` / `related_<type>_ids`. `to_existing_atom` (rather than
  # interpolating a new atom) keeps this safe even though `kind` originates from
  # a route param — it's already registry-validated, and the atoms are defined
  # at compile time by `KilnCMS.CMS.Content`. Dynamic kinds (string names) all
  # live on the generic entry tier, so they resolve to its `related_entrys`.
  defp related_name(kind), do: String.to_existing_atom("related_#{interface_kind(kind)}s")
  defp related_field(kind), do: String.to_existing_atom("related_#{interface_kind(kind)}_ids")
  defp related_current(kind, record), do: Map.get(record, related_name(kind))

  # The related-content picker (#2025) is the reference picker (R9) over this
  # record's own type, writing `related_<type>_ids` instead of a custom field.
  # It is handed a field definition built here, never stored: its name can't
  # be a custom field's (those start with a letter), so the picker's edits and
  # search inputs never collide with a field's.
  @related_picker "_related"

  defp related_definition(kind) do
    %KilnCMS.CMS.FieldDefinition{
      name: @related_picker,
      label: gettext("Related %{kind}s", kind: kind),
      field_type: :reference,
      multiple: true,
      target_type: to_string(kind),
      target_types: [],
      link_fields: [],
      required: false,
      help_text: nil,
      max_items: nil,
      max_sources: nil
    }
  end

  # Where an admin sets up a reference field on this type: the fields admin,
  # with this type ticked (`FieldDefinitionLive` reads `?type=`).
  defp related_fields_href(kind, :admin) do
    scope =
      case ContentTypes.get!(kind) do
        %{source: :dynamic, definition: definition} -> "def:#{definition.id}"
        ct -> to_string(ct.type)
      end

    ~p"/editor/fields?#{[type: scope]}"
  end

  defp related_fields_href(_kind, _tier), do: nil

  # The related ids the editor holds now, in order: the form's once touched,
  # else the record's. The picker's hidden inputs post a leading `""` so an
  # emptied list still arrives; it is never an id.
  defp related_ids(socket) do
    %{form: form, kind: kind, record: record} = socket.assigns

    form
    |> selected_ids(related_field(kind), current_ids(related_current(kind, record)))
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
  end

  # A pick, removal or reorder from the related-content picker, through the
  # same params-then-validate path as a reference field's: the complete
  # `related_<type>_ids` list goes into the form params, so a save writes it
  # (or holds it in a published record's working copy) exactly as the old
  # multi-select's did, and the order rides along.
  defp edit_related(socket, op, arg) do
    if socket.assigns.may_write? and not shared_link_locked?(socket, :related) do
      ids = edit_reference_list(related_ids(socket), op, arg)

      params =
        socket.assigns.form
        |> AshPhoenix.Form.params()
        |> Map.put(to_string(related_field(socket.assigns.kind)), ids)

      socket = assign(socket, :form, AshPhoenix.Form.validate(socket.assigns.form, params))
      broadcast_preview(socket)
      mark_dirty(socket, :settings)
    else
      socket
    end
  end

  # The picker's leading `""` is not an id (see `related_ids/1`).
  defp drop_blank_related(params, socket) do
    key = to_string(related_field(socket.assigns.kind))

    case params do
      %{^key => ids} when is_list(ids) -> Map.put(params, key, Enum.reject(ids, &(&1 == "")))
      _other -> params
    end
  end

  defp interface_kind(kind) do
    case ContentTypes.get!(kind) do
      %{source: :dynamic} -> :entry
      ct -> ct.type
    end
  end

  # The Yjs fragment key for one rich-text block: its **stable block id**
  # (blocks carry a writable uuid primary key precisely so identity survives
  # reorders, restores and round-trips), so two sessions always bind the same
  # text to the same fragment regardless of block positions. Pre-id legacy
  # blocks (stored before ids existed and not yet backfilled) fall back to the
  # index — the old, positional behavior — until their next save assigns one.
  defp collab_fragment(bf) do
    case bf[:id] && bf[:id].value do
      id when is_binary(id) and id != "" -> "block-#{id}"
      _missing -> "block-idx-#{bf.index}"
    end
  end

  # Socket token for the CRDT collab prototype; nil (and thus no data-collab
  # attributes, no channel) when the flag is off. Mount is editor/admin-gated,
  # so a token only ever reaches an authorized editor.
  #
  # Bound to this browser session (#2490), whose jti `SessionTracking` put in
  # `:current_session_jti`: the socket lives no longer than the session. A
  # mount that cannot name its session gets no token and edits on its own,
  # rather than a token no sign-out could reach.
  #
  # `stamp` is the address the admin allowlist admitted this page from (#3941),
  # for a socket that cannot see the client itself.
  defp collab_token(actor, second_factor_verified?, session_jti, stamp) do
    if KilnCMS.Collab.Crdt.enabled?() and is_binary(session_jti) do
      KilnCMSWeb.CollabSocket.token(actor, second_factor_verified? == true, session_jti, stamp)
    end
  end

  # A dynamic kind's custom fields are scoped by its TypeDefinition, a compiled
  # kind's by its type atom (see FieldDefinition's two scopes). Resolved and read
  # under the current org (epic #336).
  defp field_definitions(kind, actor, org) do
    case ContentTypes.get!(kind, org) do
      %{source: :dynamic, definition: definition} ->
        CMS.field_definitions_for_definition!(definition.id, actor: actor, tenant: org)

      ct ->
        CMS.field_definitions_for!(ct.type, actor: actor, tenant: org)
    end
  end

  # The layout rows of the type's custom-field sections (`FieldSection`,
  # #2280), scoped like the definitions and read as the editor. None when no
  # field is filed under a section: there is nothing for a row to lay out.
  defp field_sections(content_type, definitions, actor, org) do
    cond do
      not Enum.any?(definitions, & &1.section) ->
        []

      content_type.source == :dynamic ->
        CMS.field_sections_for_definition!(content_type.definition.id,
          actor: actor,
          tenant: org
        )

      true ->
        CMS.field_sections_for!(content_type.type, actor: actor, tenant: org)
    end
  end

  defp list_versions(kind, opts), do: ContentTypes.list_versions!(kind, opts)

  defp restore_version(kind, record, vid, actor),
    do: ContentTypes.restore_version(kind, record, vid, actor: actor, tenant: record.org_id)

  # ── Version compare (#467) ─────────────────────────────────────────────────

  # Resolves the two picked history entries into snapshots and diffs them.
  #
  # Reads carry the actor, not `authorize?: false`: the diff exposes a version's
  # whole `changes` payload, so it must be gated by the same version read policy
  # as the history list itself (`KilnCMS.CMS.VersionPolicies`). A forbidden read
  # raises rather than quietly diffing a partial history, which would render a
  # confident-looking diff of the wrong document.
  # Module.concat on a module Kiln already defines (a registered resource or its AshPaperTrail
  # Version twin): no new atom from input.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp build_compare(socket, picks) do
    record = socket.assigns.record
    resource = record.__struct__
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

    with [_, _] = resolved <- Enum.map(picks, &resolve_pick(socket, &1)),
         false <- Enum.any?(resolved, &is_nil/1),
         [left, right] <- Enum.sort(resolved, &pick_before?/2),
         {:ok, old, new} <- snapshots(Module.concat(resource, Version), record, left, right, opts) do
      # A read of the versions masks these already; the record held may be from
      # before a temporary role ended.
      hidden = socket.assigns.hidden_fields

      diff =
        VersionDiff.between(
          HiddenFields.drop_changes(old, hidden),
          HiddenFields.drop_changes(new, hidden),
          resource
        )

      definitions = Map.new(socket.assigns.field_definitions, &{&1.name, &1})

      {:ok,
       %{
         diff: diff,
         definitions: definitions,
         display:
           FieldDisplay.context(
             socket.assigns.field_definitions,
             diff,
             opts[:actor],
             opts[:tenant]
           ),
         left: side(left),
         right: side(right)
       }}
    else
      _unusable -> :error
    end
  rescue
    error ->
      AccessHold.raise_unreadable(error)

      # `:error` level with the stacktrace, not `:warning`: Sentry's logger
      # handler is registered at the default `:error` threshold, so a warning
      # here would make every compare failure — a forbidden read, a broken
      # snapshot, a dead connection — invisible outside the raw prod log.
      Logger.error("version compare failed: #{Exception.format(:error, error, __STACKTRACE__)}")

      :error
  end

  defp resolve_pick(_socket, @current_pick), do: {:current, nil}

  defp resolve_pick(socket, version_id) do
    case Enum.find(socket.assigns.versions, &(&1.id == version_id)) do
      nil -> nil
      version -> {:version, version}
    end
  end

  defp snapshots(version_module, record, {:version, old}, {:version, new}, opts),
    do: VersionSnapshot.pair(version_module, record.id, old, new, opts)

  # The working draft is whatever the record holds now. The editor autosaves on a
  # debounce, so that is the saved state, not the keystroke in flight.
  defp snapshots(version_module, record, {:version, old}, {:current, _}, opts) do
    with {:ok, snapshot} <- VersionSnapshot.at(version_module, record.id, old, opts) do
      {:ok, snapshot, VersionSnapshot.current(record)}
    end
  end

  defp snapshots(_version_module, _record, _left, _right, _opts), do: :error

  # The draft is always the newer side, so a comparison reads before → after.
  # Two saved versions defer to `VersionSnapshot.before?/2` rather than
  # re-deriving the rule — it is the ordering authority for version history, and
  # a second copy here could drift out of agreement with the fold itself.
  defp pick_before?({:current, _}, _right), do: false
  defp pick_before?(_left, {:current, _}), do: true
  defp pick_before?({:version, left}, {:version, right}), do: VersionSnapshot.before?(left, right)

  defp side({:current, _}), do: %{label: gettext("Current draft"), version_id: nil}
  defp side({:version, version}), do: %{label: version_label(version), version_id: version.id}

  defp do_workflow(kind, verb, record, actor, extra \\ []) do
    opts = Keyword.merge([actor: actor, tenant: record.org_id], extra)

    with {:error, error} <- ContentTypes.transition(kind, verb, record, opts),
         do: {:error, AccessHold.raise_unreadable(error)}
  end

  # Which half of a live document a form change touched (docs/working-copy.md):
  # the title or the body autosave into the working copy; every other field is
  # a setting that waits for Save and then goes live. An unknown target counts
  # as text — the side that autosaves — because a text edit misfiled as a
  # setting would be the one that could go unsaved.
  defp dirty_scope(["form", field | _rest]) when field in ["title", "blocks"], do: :text
  defp dirty_scope(["form", _field | _rest]), do: :settings
  defp dirty_scope(_target), do: :text

  defp save_draft(socket, params) do
    params = Map.merge(params, change_note_params(socket))

    result =
      EditorTelemetry.span(:save, %{kind: socket.assigns.kind}, fn ->
        AshPhoenix.Form.submit(socket.assigns.form, params: params)
      end)

    case result do
      {:ok, record} ->
        {:noreply, saved(socket, record)}

      {:error, form} ->
        raise_unreadable(form)

        cond do
          stale_conflict?(form) ->
            {:noreply, flag_conflict(socket)}

          change_note_missing?(form) ->
            {:noreply, change_note_asked(socket)}

          true ->
            {:noreply,
             socket
             |> assign(:form, form)
             |> flash_save_errors()}
        end
    end
  end

  # Save on a LIVE document (docs/working-copy.md): nothing readers see moves
  # (#1815). Up to three writes, in this order: a pending text edit is flushed
  # through the same path the debounce takes; the held settings — SEO, custom
  # fields, category, featured image, tags, related content, slug — go to the
  # working copy through `:save_working_copy`'s `fields`; and the operational
  # ones — audience, passphrase, schedule, lifecycle — go live through
  # `:update`, as they always have, and only when one of them actually
  # changed (an `:update` on a live row re-fires its artifacts and its
  # `updated` webhook).
  #
  # Neither write goes through `@form`. That form's data is the working view —
  # the copy the editor is typing — and `:update`'s pipeline reads what it does
  # not receive in params off `changeset.data`: `SetSearchText` would index the
  # draft's words on the live row, and the fired artifacts would carry them.
  # Throwaway forms on the row itself keep both writes judged against the
  # published record.
  defp save_live(socket, params) do
    {held, operational} = WorkingCopy.split_params(resource(socket), params)

    with {:ok, socket} <- flush_working_copy(socket, params),
         {:ok, record} <- save_held(socket, socket.assigns.record, held),
         {:ok, record} <- save_operational(socket, record, operational) do
      {:noreply, saved(socket, record)}
    else
      {:error, %Phoenix.LiveView.Socket{} = socket} -> {:noreply, socket}
      {:error, form} -> {:noreply, settings_refused(socket, form, params)}
    end
  end

  # A refusal because the person's access can't be read is none.
  defp raise_unreadable(form),
    do: form |> changeset_errors() |> Enum.each(&AccessHold.raise_unreadable/1)

  defp resource(socket), do: socket.assigns.record.__struct__

  defp save_held(_socket, record, held) when map_size(held) == 0, do: {:ok, record}

  defp save_held(socket, record, held) do
    form =
      AshPhoenix.Form.for_update(record, :save_working_copy,
        actor: socket.assigns.actor,
        tenant: record.org_id,
        prepare_source: &AccessHold.note_stored/1
      )

    EditorTelemetry.span(:save, %{kind: socket.assigns.kind}, fn ->
      AshPhoenix.Form.submit(form, params: %{"fields" => held})
    end)
  end

  defp save_operational(socket, record, operational) do
    if operational_change?(socket, record, operational) do
      form =
        AshPhoenix.Form.for_update(record, :update,
          actor: socket.assigns.actor,
          tenant: record.org_id,
          prepare_source: &AccessHold.note_stored/1
        )

      EditorTelemetry.span(:save, %{kind: socket.assigns.kind}, fn ->
        AshPhoenix.Form.submit(form, params: operational)
      end)
    else
      {:ok, record}
    end
  end

  # Whether the operational params move anything on the row. Judged by an
  # unsubmitted `:update` changeset, so the comparison is on cast values (a
  # posted `"members"` against a stored `:members`). A passphrase is never
  # stored where a comparison could see it, so supplying one counts, and so
  # does a param that does not cast: the submit is what reports it.
  defp operational_change?(socket, record, operational) do
    if passphrase_supplied?(operational) do
      true
    else
      changeset =
        Ash.Changeset.for_update(record, :update, operational,
          actor: socket.assigns.actor,
          tenant: record.org_id
        )

      not changeset.valid? or
        Enum.any?(Map.keys(operational), fn key ->
          attribute = Ash.Resource.Info.attribute(record.__struct__, key)
          attribute != nil and Ash.Changeset.changing_attribute?(changeset, attribute.name)
        end)
    end
  end

  defp passphrase_supplied?(params) do
    params["access_password"] not in [nil, ""] or
      params["remove_access_password"] in ["true", true]
  end

  # The errors belong on the form that is showing. Re-validating it with the
  # full params reproduces every settings error the throwaway just hit — those
  # fields are the same either way.
  defp settings_refused(socket, form, params) do
    raise_unreadable(form)

    if stale_conflict?(form) do
      flag_conflict(socket)
    else
      socket
      |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params, errors: true))
      |> flash_save_errors()
    end
  end

  # Re-fetch so the relationship pickers reflect the saved links (the submit
  # result doesn't carry loaded relationships).
  defp saved(socket, record) do
    reloaded =
      fetch!(socket.assigns.kind, record.id, socket.assigns.actor, socket.assigns.current_org)

    socket =
      if saved_since?(record, reloaded),
        do: socket |> assign(:settings_dirty?, false) |> adopt_saved_over(record, reloaded),
        else:
          adopt_own_write(
            socket,
            reloaded,
            &(&1 |> mark_saved() |> assign(:settings_dirty?, false))
          )

    socket
    |> clear_change_note()
    |> put_flash(:info, saved_message(record, socket.assigns[:cascade_saved] || 0))
  end

  # A live document's Save holds its changes back (#1815) — say where they went.
  # After a cascade (#2283) it also says how many related records went first.
  defp saved_message(record, related) do
    base =
      if WorkingCopy.pending?(record),
        do: gettext("Saved. Readers see these changes once you publish them."),
        else: gettext("Saved.")

    if related > 0 do
      base <>
        " " <>
        ngettext(
          "Also saved %{count} related record.",
          "Also saved %{count} related records.",
          related
        )
    else
      base
    end
  end

  # Write whatever text is waiting for the debounce into the working copy now,
  # so a Save or a "Publish changes" acts on what is on screen. Only when
  # something IS waiting: a flush with nothing pending would still cut a
  # version row per Save. `{:error, socket}` carries the conflict banner
  # `do_autosave/1` raised, or — for a copy that failed validation, where the
  # indicator alone would leave a click on Save looking like nothing happened
  # — a flash saying why the rest did not run. Nor does the rest run when the
  # flush found a peer's save and rebuilt the form from it (#3877): the params
  # still to write are the old form's, and would put the peer's settings back.
  defp flush_working_copy(socket, params) do
    if socket.assigns.save_state in [:pending, :error] do
      form_version = socket.assigns.form_version
      socket = socket |> cancel_autosave_timer() |> autosave_working_copy(params)

      cond do
        socket.assigns.conflict ->
          {:error, socket}

        socket.assigns.form_version != form_version ->
          {:error, drop_stale_edit(socket)}

        socket.assigns.save_state != :saved ->
          {:error,
           put_flash(
             socket,
             :error,
             gettext("Couldn't save the working copy — check the title and body for errors.")
           )}

        true ->
          {:ok, socket}
      end
    else
      {:ok, socket}
    end
  end

  # Release the field locks only when the person deliberately leaves the
  # editor (`{:shutdown, :left}` is live navigation). A transport close — a
  # reload, a tab close, a network drop — stops the channel with
  # `{:shutdown, :closed}` instead and must fall through to the lock's
  # monitor, so the grace period can hand the field back silently.
  @impl true
  # Nothing was tracked or locked for an unsaved new document.
  def terminate(_reason, %{assigns: %{record: nil}}), do: :ok

  def terminate({:shutdown, :left}, %{assigns: %{kind: kind, record: record}} = _socket) do
    FieldLock.release_all(Presence.topic(kind, record.id), self())
    :ok
  end

  def terminate(_reason, _socket), do: :ok

  @impl true
  # An unsaved new document handles two events, and a change is a commit only
  # when there is something to keep. Everything else on the full editor needs a
  # record and is not rendered here; a forged event for it is dropped rather
  # than reaching a clause that reads `@record.id`.
  def handle_event(
        "validate",
        %{"form" => %{"title" => title}},
        %{assigns: %{record: nil}} = socket
      )
      when is_binary(title) do
    if String.trim(title) == "" do
      {:noreply, assign(socket, :form, to_form(%{"title" => title}, as: :form))}
    else
      case materialize_draft(socket) do
        {:ok, socket} -> handle_event("validate", title_change(title), socket)
        {:noreply, socket} -> {:noreply, socket}
      end
    end
  end

  def handle_event("save", params, %{assigns: %{record: nil}} = socket) do
    title =
      case params do
        %{"form" => %{"title" => title}} when is_binary(title) -> String.trim(title)
        _other -> ""
      end

    case materialize_draft(socket) do
      {:ok, socket} when title == "" ->
        {:noreply, put_flash(socket, :info, gettext("Saved."))}

      {:ok, socket} ->
        # Through `validate` first so the slug derives from the title exactly
        # as it would have while typing, then the ordinary Save.
        {:noreply, socket} = handle_event("validate", title_change(title), socket)
        handle_event("save", %{"form" => AshPhoenix.Form.params(socket.assigns.form)}, socket)

      {:noreply, socket} ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, %{assigns: %{record: nil}} = socket), do: {:noreply, socket}

  # A plugin field type's client hook calling its `handle_input_event/3`
  # (#1918). Answered asynchronously as a "kiln:field_reply" push event.
  def handle_event("kiln:field_event", payload, socket),
    do: {:noreply, FieldEvents.start(socket, payload)}

  # A paste/drop upload starting (`BodyImageUploader` → `this.upload/2`) arrives
  # as the form's own change event with `_target` naming the file input. The
  # entries ride along on the socket; nothing in the form moved, so this must
  # not touch the form or mark the draft dirty.
  def handle_event("validate", %{"_target" => ["body_images"]}, socket), do: {:noreply, socket}

  # A change posted from inputs rendered before the form was rebuilt from the
  # record (#3284): every input goes with it, the old values included, so
  # applying it would put them back over what was just loaded.
  def handle_event("validate", %{"form" => params} = event, socket) when is_map(params) do
    if stale_form?(event, socket) and not from_held_page?(event, socket),
      do: {:noreply, drop_stale_edit(socket)},
      else: validate_form(params, event, socket)
  end

  # LiveView replaying the form after a reconnect (`phx-auto-recover`), with
  # what the page held then: `recover_form/3`.
  def handle_event("recover_form", %{"form" => params} = event, socket) when is_map(params) do
    list =
      case UnsavedList.parse(event["_form_unsaved"]) do
        {:ok, list} -> list
        # A page from before the deploy that brought the list, say.
        :unknown -> %UnsavedList{names: :all}
      end

    {:noreply, recover_form(socket, event, list)}
  end

  def handle_event("recover_form", _params, socket), do: {:noreply, socket}

  # The page is back without its replay having been answered, and has shown the
  # saved record over what it held (`FormUnsaved`).
  def handle_event("recover_failed", _params, socket), do: {:noreply, tell_lost(socket)}

  # The TipTap hook pushes its document (debounced) instead of mirroring into a
  # form input: AshPhoenix only applies params for fields the rendered form
  # knows (_touched), so a hook-injected input is silently dropped. Convert to
  # Portable Text here and re-validate with the body injected — the same
  # server-held-state pattern as columns children (apply_children/2).
  #
  # `rich_text_mirror` is the same push for text another peer typed: under
  # collaboration only the elected persister's tab sends it, so its form (and
  # autosave) carries everyone's words (#3462). Same handling, but it is not
  # the person's activity (`KilnCMSWeb.IdleSession.activity_event?/1`), so a
  # passive persister still idles out.
  #
  # Each push carries the editor generation its host was mounted under
  # (`data-editor-version`). One from an older generation was typed into an
  # editor that has since been rebuilt from the record (a co-editor's save
  # adopted by an idle session, a conflict reload, a version restore, #3284):
  # sent before the remount, or out of the debounce before the patch reached
  # the browser. Applied, it would put the old body onto the rebuilt form and
  # the next autosave would write it over what was just loaded, so it is
  # dropped and the person is told (a mirror carries only other peers' text,
  # which the shared document still holds, so it goes quietly). A push with
  # no version is from a page still running older JavaScript, and counts as
  # current.
  #
  # After a reconnect the generation alone would let through what was typed
  # before it, whoever saved meanwhile, so the push names its form as well
  # (`stale_text?/2`, #3972).
  #
  # The reply says whether the body was taken: the page counts one that was not
  # as unsaved still (`noteSaved` in assets/js/rich_text.js).
  def handle_event(event, %{"doc" => doc} = params, socket)
      when event in ["rich_text_body", "rich_text_mirror"] and is_map(doc) do
    cond do
      not (stale_editor_version?(Map.get(params, "version"), socket) or
               stale_text?(params, socket)) ->
        {:reply, %{taken: true}, apply_rich_text_push(socket, doc, params)}

      # Only other peers' text, which the shared document still holds: nothing
      # of this person's is lost, so nothing to tell them.
      event == "rich_text_mirror" ->
        {:reply, %{taken: false}, socket}

      true ->
        {:reply, %{taken: false}, drop_stale_edit(socket)}
    end
  end

  # The `BodyImageUploader` hook names the block each pasted/dropped file was
  # dropped on, keyed by the (client-unique) file name, just before it hands
  # the files to the `live_file_input`. The entries themselves arrive through
  # the upload channel; this is the one thing they cannot carry. Both pushes
  # travel the same channel in order, so the anchor is here before the entry.
  def handle_event("body_images_anchor", %{"names" => names} = p, socket) when is_list(names) do
    after_id = anchor_id(p["after"])

    anchors =
      Enum.reduce(names, socket.assigns.body_upload_anchors, fn
        name, acc when is_binary(name) -> Map.put(acc, name, after_id)
        _other, acc -> acc
      end)

    {:noreply, assign(socket, :body_upload_anchors, anchors)}
  end

  # Cancel one body upload, or dismiss one that failed the client-side checks
  # (too large, not an image) and is standing in the list with its error.
  def handle_event("cancel_body_image", %{"ref" => ref}, socket) when is_binary(ref) do
    name =
      Enum.find_value(socket.assigns.uploads.body_images.entries, fn entry ->
        entry.ref == ref && entry.client_name
      end)

    {:noreply, socket |> cancel_upload(:body_images, ref) |> drop_anchor(name)}
  end

  # A rich-text block came back from a dropped connection to find the record
  # saved by someone else meanwhile (rich_text.js compares the record version
  # its host carried before and after the rejoin). It reloaded the saved text
  # rather than write its own over a co-editor's save, and says so once.
  def handle_event("rich_text_superseded", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext(
         "This content was saved elsewhere while you were offline. A text block reloaded the saved version; the edits you made to it since were not applied."
       )
     )}
  end

  # Right inspector rail (Theme A): switch the visible panel. Pure view state —
  # every panel stays mounted, so no form data is touched.
  def handle_event("switch_inspector_tab", %{"tab" => tab}, socket)
      when tab in ~w(settings preview history) do
    {:noreply, show_inspector_tab(socket, String.to_existing_atom(tab))}
  end

  # Unknown/garbled tab value — ignore it rather than crash the editor.
  def handle_event("switch_inspector_tab", _params, socket), do: {:noreply, socket}

  # "Edit URL" under the title: the slug lives in Settings → URL, so open that
  # panel and put the caret in the slug. The focus runs client-side after the
  # patch that un-hides the panel (`phx:kiln:focus-field` in app.js) — focusing
  # an input inside a `hidden` panel does nothing.
  def handle_event("edit_url", _params, socket) do
    {:noreply, reveal_url_field(socket, "slug")}
  end

  # Side-by-side preview (Theme A): `:split` widens the inspector to half the
  # editor beside the canvas. Entering it shows the Preview tab through the same
  # path as clicking that tab, so edits made while another tab was open are
  # caught up rather than shown stale beside the canvas.
  def handle_event("toggle_preview_layout", _params, socket) do
    case socket.assigns.preview_layout do
      :split ->
        {:noreply, assign(socket, :preview_layout, :rail)}

      _rail ->
        {:noreply, socket |> assign(:preview_layout, :split) |> show_inspector_tab(:preview)}
    end
  end

  # Open the media browser to fill a specific image block.
  # Open the media browser to fill a specific existing image block, addressed by
  # its stable id — the block is looked up again at pick time, so a reorder or
  # removal in between can't redirect the image to the wrong block (audit T5.1).
  #
  # Neither opens for a block whose image is shared across locales on a
  # translation (#2270, #1896): the disabled button is not a boundary, and the
  # save would be refused.
  def handle_event("open_picker", %{"bid" => bid}, socket) when is_binary(bid) and bid != "" do
    if block_fields_locked?(socket, bid, [:media_id, :url]),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :picking, {:block, bid})}
  end

  def handle_event("open_picker", _params, socket), do: {:noreply, socket}

  # Open the media browser from the editor chrome to insert a *new* image block.
  def handle_event("open_media_browser", _params, socket),
    do: {:noreply, assign(socket, :picking, :new)}

  # Open the (searchable) media browser to choose the featured image (#154),
  # replacing the load-everything <select>.
  # Neither opens on a translation whose type shares the featured image
  # (#1860): the hidden controls are not a boundary, and the save would be
  # refused.
  def handle_event("open_featured_picker", _params, socket) do
    if shared_locked?(socket, :featured_image_id),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :picking, :featured)}
  end

  def handle_event("clear_featured", _params, socket) do
    if shared_locked?(socket, :featured_image_id) do
      {:noreply, socket}
    else
      params = AshPhoenix.Form.params(socket.assigns.form) |> Map.put("featured_image_id", nil)

      {:noreply,
       socket
       |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
       |> refresh_featured_media()
       |> mark_dirty(:settings)}
    end
  end

  # Open the media browser to choose the social (og:image) card image (#476),
  # replacing the bare URL box. The text input stays for off-site absolute URLs.
  def handle_event("open_seo_image_picker", _params, socket),
    do: {:noreply, assign(socket, :picking, :seo_image)}

  def handle_event("clear_seo_image", _params, socket),
    do: {:noreply, put_seo_image(socket, nil)}

  # Copy the featured image across rather than making the author pick it twice —
  # it is the fallback delivery would use anyway, made explicit and editable.
  def handle_event("use_featured_image", _params, socket) do
    case featured_image_url(socket) do
      nil -> {:noreply, socket}
      url -> {:noreply, put_seo_image(socket, url)}
    end
  end

  # Apply a pending `.md` import (`KilnCMSWeb.ContentEditor.MarkdownImport`
  # parsed the file and holds it until the author confirms). Handled here, not
  # in that hook, because an imported title or slug has to go through
  # `sync_slug/3` exactly as a typed one does.
  def handle_event("markdown_import_apply", %{"mode" => mode}, socket) do
    case KilnCMSWeb.ContentEditor.MarkdownImport.apply_import(socket, mode) do
      {:ok, params, target, socket} ->
        {params, socket} = sync_slug(params, target, socket)
        socket = revalidate(socket, params)
        broadcast_preview(socket)
        {:noreply, socket |> refresh_preview() |> mark_dirty()}

      :error ->
        {:noreply, socket}
    end
  end

  # Ask the configured generator for SEO suggestions (#60). Off unless an
  # operator configured a model; the control isn't rendered otherwise.
  def handle_event("seo_suggest", _params, socket) do
    # Ignore a re-click while a run is in flight: the disabled attribute is
    # client-side only, so a fast double-click (or a replayed event) would
    # otherwise start a second generation and bill for it.
    #
    # `may_write?` is the authorization boundary (#550): read access is enough to
    # REACH this handler (a reviewer can open the record), but billing an org LLM
    # run needs write access. The hidden button is not the control — a
    # replayed/forged event reaches here regardless — so refuse server-side.
    # `may_suggest_seo?` as well as `may_write?` (#868): a field-granted editor
    # passes `may_write?`, because that is `Ash.can?` and the grant lives in a
    # *change*, which `Ash.can?` cannot see. Billing an LLM run for fields the
    # save will refuse one by one is the outcome that gate was missing.
    if socket.assigns.seo_drafting? or not socket.assigns.seo_enabled? or
         not socket.assigns.may_write? or not socket.assigns.may_suggest_seo? do
      {:noreply, socket}
    else
      document = seo_document(socket)
      # The rate-limit bucket keys interpolate this, so it must be the id —
      # `current_org` is the Organization struct (Ash takes it as a tenant, but
      # a struct in a bucket key would blow up on String.Chars).
      org_id = Accounts.org_id(socket.assigns.current_org)
      actor_id = socket.assigns.actor.id
      # Stamped so a result that lands after a conflict reload or a version
      # restore (both bump `editor_version`) can be recognized as stale.
      version = socket.assigns.editor_version

      {:noreply,
       socket
       |> assign(:seo_drafting?, true)
       # Clear the previous proposal, not just the dismissed set: emptying
       # `seo_dismissed` alone would re-render the *old* cards for the length of
       # the call (and permanently if it fails), letting "Use all" clobber
       # fields the author has since accepted and hand-edited.
       |> clear_seo_suggestions()
       |> start_async(:seo_draft, fn ->
         # Captures plain data only — never the socket or the form struct,
         # both of which are stale the moment an autosave rebuilds the form.
         {version, KilnCMS.Seo.draft(document, org_id: org_id, user_id: actor_id)}
       end)}
    end
  end

  # Load internal-link suggestions the first time the panel is opened. Repeat
  # opens reuse what's already there — the author can refresh explicitly.
  #
  # `may_write?` for the same reason the two intelligence handlers below carry
  # it (#550/#916): a pgvector query plus a record read per neighbour, on an
  # explicit click, re-triggerable indefinitely and with no budget bucket. It is
  # cheaper than the intelligence refresh — no embedding is generated — but it
  # is the same shape, and gating one of the two would have been arbitrary.
  def handle_event("seo_links_refresh", _params, socket) do
    if socket.assigns.seo_links_loading? or not socket.assigns.may_write?,
      do: {:noreply, socket},
      else: {:noreply, load_link_suggestions(socket)}
  end

  # ── Content intelligence (#339) ───────────────────────────────────────────

  # Near-duplicates + tag suggestions, on an explicit click. Same "never on
  # mount" rule as the link suggestions: this is a pgvector query, a record read
  # per neighbour, and one embedding per unapplied tag name.
  #
  # `may_write?` gates it for the reason `seo_suggest` above states (#550): read
  # access is enough to REACH this handler, but this one is unbounded work on a
  # cold cache — a `list_tags!` plus an embedding per unapplied tag — and it is
  # re-triggerable on every click, with no budget bucket in front of it. The
  # hidden control is not the boundary; a replayed event arrives regardless.
  def handle_event("content_intel_refresh", _params, socket) do
    if socket.assigns.intel_loading? or not socket.assigns.may_write?,
      do: {:noreply, socket},
      else: {:noreply, load_content_intel(socket)}
  end

  # Attach a suggested tag. Writes through the form rather than the record, so
  # it lands in the same save as everything else the author is editing and is
  # undoable by unticking the checkbox the picker already renders for it.
  def handle_event("intel_add_tag", %{"id" => id}, socket) when is_binary(id) do
    if socket.assigns.may_write? and not shared_link_locked?(socket, :tags),
      do: {:noreply, add_suggested_tag(socket, id)},
      else: {:noreply, socket}
  end

  def handle_event("intel_add_tag", _params, socket), do: {:noreply, socket}

  # The `Clipboard` JS hook pushes this after a successful copy. Without a
  # clause here the push would crash the LiveView — the hook predates this
  # view, so it had no handler until now.
  def handle_event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, gettext("Copied to clipboard."))}

  # Copy preview link: a short-lived, read-only link to this one draft for
  # someone without an editor account (`KilnCMS.CMS.PreviewToken`). Minted on
  # demand, like a release's preview link (`ReleaseLive`) — the link exists
  # because somebody asked to share it.
  #
  # `@may_share_preview?` only decides whether the button is offered.
  # `PreviewToken.mint/3` re-reads the record with the actor and asks the
  # editorial read grant again, now, so a forged event or a grant revoked since
  # mount is refused here rather than trusted from an assign.
  #
  # Replies with the URL for the `CopyPreviewLink` hook to put on the
  # clipboard, and assigns it so it is on screen when the clipboard refuses:
  # a write after a server round-trip has left the click's user activation,
  # which some browsers require.
  def handle_event("share_preview", _params, %{assigns: %{record: %{id: id}}} = socket) do
    case PreviewToken.mint(socket.assigns.kind, id,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, minted} ->
        {:reply, %{url: minted.url}, assign(socket, :share_preview, minted)}

      {:error, _refused} ->
        {:noreply,
         put_flash(socket, :error, gettext("You can't share a preview of this document."))}
    end
  end

  # The unsaved new-draft screen has no document to share (and no button).
  def handle_event("share_preview", _params, socket), do: {:noreply, socket}

  def handle_event("dismiss_share_preview", _params, socket),
    do: {:noreply, assign(socket, :share_preview, nil)}

  def handle_event("seo_dismiss", %{"field" => field}, socket) when is_binary(field),
    do:
      {:noreply, assign(socket, :seo_dismissed, MapSet.put(socket.assigns.seo_dismissed, field))}

  def handle_event("seo_dismiss_all", _params, socket),
    do: {:noreply, socket |> assign(:seo_drafts, nil) |> assign(:seo_dismissed, MapSet.new())}

  def handle_event("seo_accept", %{"field" => field}, socket) when is_binary(field) do
    {socket, outcome} = apply_suggestion(socket, field)
    {:noreply, flash_outcomes(socket, [{field, outcome}])}
  end

  def handle_event("seo_accept_all", _params, socket) do
    # Only the cards still on screen. `suggested_fields/1` alone would also
    # re-apply fields the author already accepted (and possibly hand-edited)
    # or explicitly dismissed.
    {socket, outcomes} =
      socket
      |> pending_suggestions()
      |> Enum.reduce({socket, []}, fn field, {acc, outcomes} ->
        {acc, outcome} = apply_suggestion(acc, field)
        {acc, [{field, outcome} | outcomes]}
      end)

    {:noreply, flash_outcomes(socket, Enum.reverse(outcomes))}
  end

  # ── Block-level AI assist (#60) ───────────────────────────────────────────
  #
  # Two rules hold for every clause below.
  #
  # First, anything that can reach the provider or write to the document
  # re-checks `assist_enabled?` and the edit guards. The controls aren't
  # rendered when the feature is off, but "not rendered" is a client-side fact
  # and these are plain pushed events. (The panel-state clauses — close,
  # action, instruction, dismiss — deliberately don't: they only move socket
  # state that nothing renders while the feature is off, and guarding them
  # would suggest they were a boundary.)
  #
  # Second, every clause has a catch-all behind it. A pushed event missing its
  # key would otherwise raise FunctionClauseError, which takes the LiveView —
  # and the author's unsaved work — down with it.

  def handle_event("assist_open", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "" do
    if socket.assigns.assist_enabled? do
      # `close_assist/1` rather than three inline assigns: the previous block's
      # suggestion describes content this block doesn't contain, and its Insert
      # button would put it somewhere it was never generated for. Sharing the
      # reset means a later assign can't be dropped from one path only.
      {:noreply, socket |> close_assist() |> assign(:assist_block, block_id)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("assist_open", _params, socket), do: {:noreply, socket}

  def handle_event("assist_close", _params, socket), do: {:noreply, close_assist(socket)}

  def handle_event("assist_action", %{"action" => action}, socket) when is_binary(action) do
    case KilnCMS.Assist.Action.fetch(action) do
      {:ok, %{id: id}} -> {:noreply, assign(socket, :assist_action, id)}
      # Never mints an atom from the pushed string; an unknown id is simply
      # ignored rather than becoming a selected action nothing can render.
      :error -> {:noreply, socket}
    end
  end

  def handle_event("assist_action", _params, socket), do: {:noreply, socket}

  # The instruction box lives inside the main content <form>, so LiveView
  # serializes that form alongside it. Only this one top-level key is read —
  # `validate` owns everything under "form" and is not fired by this binding.
  def handle_event("assist_instruction", params, socket) do
    instruction =
      case params["assist_instruction"] do
        # Clamped *here*, not only in `Request.new/1`. That clamp bounds what
        # reaches the provider; this bounds what the server holds. Without it a
        # crafted push parks an arbitrarily large string in socket assigns for
        # the life of the session — `maxlength` on the input is client-side.
        value when is_binary(value) ->
          value |> String.slice(0, KilnCMS.Assist.max_instruction_chars()) |> String.trim()

        _ ->
          ""
      end

    {:noreply,
     assign(socket, :assist_instruction, if(instruction == "", do: nil, else: instruction))}
  end

  def handle_event("assist_run", %{"bid" => block_id}, socket) when is_binary(block_id) do
    # Ignore a re-click while a run is in flight: the disabled attribute is
    # client-side only, so a fast double-click (or a replayed event) would
    # otherwise start a second generation and bill for it. The block id must
    # match the open panel, and must actually name a block on this form —
    # an unknown id degrades to an empty passage, which `:draft` accepts, so
    # without this check a crafted push buys a billed generation for nothing.
    if assist_runnable?(socket, block_id) do
      request = assist_request(socket, block_id)
      org_id = Accounts.org_id(socket.assigns.current_org)
      actor_id = socket.assigns.actor.id
      version = socket.assigns.editor_version

      {:noreply,
       socket
       |> assign(:assist_running?, true)
       |> assign(:assist_result, nil)
       |> start_async(:assist, fn ->
         # Captures plain data only — never the socket or the form struct,
         # both of which are stale the moment an autosave rebuilds the form.
         {version, block_id, KilnCMS.Assist.run(request, org_id: org_id, user_id: actor_id)}
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("assist_run", _params, socket), do: {:noreply, socket}

  def handle_event("assist_dismiss", _params, socket),
    do: {:noreply, assign(socket, :assist_result, nil)}

  # Hand the suggestion to the block's TipTap editor as a client-side command.
  #
  # Deliberately NOT a server-side write to the block tree: rich text lives
  # under `phx-update="ignore"` with a shared Y.Doc, so writing prose into the
  # form here would force the document back into the editor, discarding the
  # author's cursor and undo stack and desynchronizing collaborators. The hook
  # applies it as an ordinary editor transaction — undoable, and correct under
  # collaboration — then pushes the new body back the usual way.
  def handle_event("assist_apply", %{"mode" => mode}, socket)
      when mode in ~w(insert replace) do
    case {socket.assigns.assist_result, socket.assigns.assist_block} do
      {%KilnCMS.Assist.Suggestion{} = suggestion, block_id} when is_binary(block_id) ->
        apply_assist(socket, block_id, mode, suggestion)

      _ ->
        {:noreply, socket}
    end
  end

  # A mode outside insert/replace is ignored, not left to fall through.
  def handle_event("assist_apply", _params, socket), do: {:noreply, socket}

  # ── Block-level editorial comments (#404) ───────────────────────────────────
  #
  # One thread per block; `RouteToBlockThread` on the resource is what makes
  # that true regardless of caller, so nothing here has to track which comment
  # is a reply to which — only ever "add a comment to this block" and "resolve
  # this block's thread". `comment_draft` is synced the same way
  # `assist_instruction` is: this panel sits inside the main content `<.form>`,
  # which can't nest another `<form>`, so the textarea keeps its own
  # unprefixed `phx-change` and the Send button reads the synced assign rather
  # than anything in the click event.

  def handle_event("comment_open", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "" do
    {:noreply, socket |> close_comment_panel() |> assign(:comment_block, block_id)}
  end

  def handle_event("comment_open", _params, socket), do: {:noreply, socket}

  def handle_event("comment_close", _params, socket), do: {:noreply, close_comment_panel(socket)}

  def handle_event("comment_draft", params, socket) do
    body = params["comment_body"]

    {:noreply,
     socket
     |> assign(:comment_draft, body)
     |> suggest_mentions(body)}
  end

  # The composer's hook says the author is typing. Broadcast-only: nothing is
  # stored, and our own echo is dropped on receipt rather than here, so the
  # message shape stays the same for every recipient.
  def handle_event("comment_typing", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "" do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      Collab.topic(socket.assigns.kind, socket.assigns.record.id),
      {:typing, socket.assigns.actor.id, Presence.display_name(socket.assigns.actor), block_id}
    )

    {:noreply, socket}
  end

  def handle_event("comment_typing", _params, socket), do: {:noreply, socket}

  # Insert the chosen handle in place of the partial `@…` the author was
  # typing. Done server-side against `comment_draft` — the assign the Send
  # button reads — so the textarea and the value that will actually be posted
  # cannot disagree.
  def handle_event("mention_pick", %{"handle" => handle}, socket) when is_binary(handle) do
    draft = complete_mention(socket.assigns.comment_draft, handle)

    {:noreply,
     socket
     |> assign(:comment_draft, draft)
     |> assign(:mention_suggestions, [])
     |> push_event("mention:inserted", %{value: draft})}
  end

  def handle_event("mention_pick", _params, socket), do: {:noreply, socket}

  # Narrow the block tree to blocks needing attention, and back.
  #
  # An assign, not a URL patch: every param this LiveView cares about is read
  # once at mount, and its `handle_params/3` is a deliberate no-op (it exists
  # only for the unsaved-draft → saved transition). Round-tripping a display
  # filter through the address bar would give that callback work it has never
  # needed. `?threads=` is the way *in* to a filtered view; the chip is the way
  # to change it once there.
  def handle_event("toggle_thread_filter", _params, socket) do
    filter = if socket.assigns.thread_filter == :unresolved, do: nil, else: :unresolved
    {:noreply, assign(socket, :thread_filter, filter)}
  end

  # ── Turning a block's discussion into a task ────────────────────────────────

  # Seeded from the thread rather than blank: the assignee from the first
  # `@mention` the root comment resolves, the note from its body, a due date a
  # week out. The common case is then one click and a confirm, and every field
  # is still editable — a seed the author has to correct is cheaper than a form
  # they have to fill.
  def handle_event("block_task_open", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "",
      do: {:noreply, assign(socket, :block_task_draft, seed_block_task(socket, block_id))}

  def handle_event("block_task_open", _params, socket), do: {:noreply, socket}

  def handle_event("block_task_close", _params, socket),
    do: {:noreply, assign(socket, :block_task_draft, nil)}

  def handle_event("block_task_draft", %{"task_assignee_id" => v}, socket) when is_binary(v),
    do: {:noreply, put_block_task_draft(socket, "assignee_id", v)}

  def handle_event("block_task_draft", %{"task_due_on" => v}, socket) when is_binary(v),
    do: {:noreply, put_block_task_draft(socket, "due_on", v)}

  def handle_event("block_task_draft", %{"task_note" => v}, socket) when is_binary(v),
    do: {:noreply, put_block_task_draft(socket, "note", v)}

  def handle_event("block_task_draft", %{"task_auto_complete" => v}, socket) when is_binary(v),
    do: {:noreply, put_block_task_draft(socket, "auto_complete", v)}

  def handle_event("block_task_draft", _params, socket), do: {:noreply, socket}

  def handle_event("block_task_submit", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "" do
    draft = socket.assigns.block_task_draft || %{}

    attrs = %{
      content_type: to_string(socket.assigns.kind),
      content_id: socket.assigns.record.id,
      block_id: block_id,
      assignee_id: blank_to_nil(draft["assignee_id"]),
      due_on: blank_to_nil(draft["due_on"]),
      note: blank_to_nil(draft["note"]),
      auto_complete_on_publish: tri_state(draft["auto_complete"])
    }

    case CMS.assign_task(attrs, actor: socket.assigns.actor, tenant: socket.assigns.current_org) do
      {:ok, _task} ->
        {:noreply,
         socket
         |> reload_tasks()
         |> assign(:block_task_draft, nil)
         |> put_flash(:info, gettext("Task created on this block."))}

      {:error, _error} ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't assign that task."))}
    end
  end

  def handle_event("block_task_submit", _params, socket), do: {:noreply, socket}

  # Re-anchor a task that was filed against the whole document. Only tasks with
  # no block of their own are offered (see `linkable_tasks/2`), and the id is
  # checked against that same list rather than trusted: a pushed payload names
  # whatever it likes.
  def handle_event("block_task_link", %{"link_task_id" => id}, socket)
      when is_binary(id) and id != "" do
    block_id = socket.assigns.comment_block

    with true <- is_binary(block_id),
         task when not is_nil(task) <-
           Enum.find(socket.assigns.tasks, &(&1.id == id and is_nil(&1.block_id))) do
      case CMS.update_task(task, %{block_id: block_id},
             actor: socket.assigns.actor,
             tenant: socket.assigns.current_org
           ) do
        {:ok, _task} ->
          {:noreply,
           socket
           |> reload_tasks()
           |> put_flash(:info, gettext("Task moved to this block."))}

        {:error, _error} ->
          {:noreply, put_flash(socket, :error, gettext("Couldn't move that task."))}
      end
    else
      _no_such_open_task -> {:noreply, socket}
    end
  end

  def handle_event("block_task_link", _params, socket), do: {:noreply, socket}

  def handle_event("comment_add", %{"bid" => block_id}, socket)
      when is_binary(block_id) and block_id != "" do
    body = socket.assigns.comment_draft

    if is_binary(body) and String.trim(body) != "" do
      case CMS.add_comment(
             %{
               content_type: to_string(socket.assigns.kind),
               content_id: socket.assigns.record.id,
               block_id: block_id,
               body: body
             },
             actor: socket.assigns.actor,
             tenant: socket.assigns.current_org
           ) do
        {:ok, _comment} ->
          {:noreply,
           socket
           |> reload_comments()
           |> assign(:comment_draft, nil)
           |> assign(:mention_suggestions, [])}

        {:error, _error} ->
          {:noreply, put_flash(socket, :error, gettext("Couldn't add comment."))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("comment_add", _params, socket), do: {:noreply, socket}

  def handle_event("comment_resolve", %{"id" => id}, socket) when is_binary(id),
    do: resolve_comment_thread(socket, id, :resolve_comment)

  def handle_event("comment_unresolve", %{"id" => id}, socket) when is_binary(id),
    do: resolve_comment_thread(socket, id, :unresolve_comment)

  # ── Editorial tasks (#501) ───────────────────────────────────────────────
  def handle_event("task_assign_open", _params, socket),
    do: {:noreply, socket |> assign(:task_assign_open?, true) |> assign(:task_draft, %{})}

  def handle_event("task_assign_close", _params, socket),
    do: {:noreply, socket |> assign(:task_assign_open?, false) |> assign(:task_draft, %{})}

  def handle_event("task_draft_change", %{"task_assignee_id" => v}, socket) when is_binary(v),
    do: {:noreply, put_task_draft(socket, "assignee_id", v)}

  def handle_event("task_draft_change", %{"task_due_on" => v}, socket) when is_binary(v),
    do: {:noreply, put_task_draft(socket, "due_on", v)}

  def handle_event("task_draft_change", %{"task_note" => v}, socket) when is_binary(v),
    do: {:noreply, put_task_draft(socket, "note", v)}

  def handle_event("task_draft_change", %{"task_auto_complete" => v}, socket) when is_binary(v),
    do: {:noreply, put_task_draft(socket, "auto_complete", v)}

  def handle_event("task_draft_change", _params, socket), do: {:noreply, socket}

  def handle_event("task_assign_submit", _params, socket) do
    draft = socket.assigns.task_draft

    attrs = %{
      content_type: to_string(socket.assigns.kind),
      content_id: socket.assigns.record.id,
      assignee_id: draft["assignee_id"],
      due_on: blank_to_nil(draft["due_on"]),
      note: blank_to_nil(draft["note"]),
      # `nil` means "inherit the site default" (#818) — a real third value, not
      # an omission, so the blank option has to survive as nil rather than
      # being dropped from the map.
      auto_complete_on_publish: tri_state(draft["auto_complete"])
    }

    case CMS.assign_task(attrs, actor: socket.assigns.actor, tenant: socket.assigns.current_org) do
      {:ok, _task} ->
        {:noreply,
         socket
         |> reload_tasks()
         |> assign(:task_assign_open?, false)
         |> assign(:task_draft, %{})}

      {:error, _error} ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't assign that task."))}
    end
  end

  # No `<form>` for any of this — see `release_panel/1`. Each control carries its
  # own `phx-change` into `@release_draft`; the button is a plain `phx-click`.
  def handle_event("release_draft_change", %{"release_target" => v}, socket) when is_binary(v),
    do: {:noreply, put_release_draft(socket, "release_id", v)}

  def handle_event("release_draft_change", %{"release_action" => v}, socket) when is_binary(v),
    do: {:noreply, put_release_draft(socket, "action", v)}

  def handle_event("release_draft_change", _params, socket), do: {:noreply, socket}

  # Move the document (#1597, D21). Its own action, so this writes immediately
  # rather than staging a form change — the inspector says so next to the
  # control. `""` means "make it a root".
  #
  # The options were built from `ContentTree.candidate_parents/3`, which applies
  # the same rule as the write, so a refusal here is a tree that changed under
  # the editor (or a hand-sent value) rather than a UI that offered the
  # impossible. Either way the reason is worth showing: "would nest too deep"
  # and "one of this document's own children" are both actionable.
  # Guarded (#764): a hand-sent `parent_id` of any other shape must not reach
  # the body, where it would be handed to the action. `KilnCMSWeb.MalformedEvent`
  # makes the unmatched event a no-op. `""` is a binary and means "make it a
  # root", so the guard admits it.
  #
  # Settled first, as Mark reviewed is (#2777): the move rebuilds the form.
  def handle_event("move_parent", %{"parent_id" => parent_id}, socket)
      when is_binary(parent_id) do
    case settle_before_edit(socket) do
      {:ok, socket} -> {:noreply, move_parent(socket, parent_id)}
      {:error, socket} -> {:noreply, socket}
    end
  end

  def handle_event("release_add", _params, socket) do
    draft = socket.assigns.release_draft
    release_id = draft["release_id"] || default_release_id(socket)

    attrs = %{
      release_id: release_id,
      content_type: to_string(socket.assigns.kind),
      content_id: socket.assigns.record.id,
      action: release_action(draft["action"])
    }

    case CMS.add_release_item(attrs,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, _item} ->
        {:noreply,
         socket
         |> reload_release_state()
         |> put_flash(:info, gettext("Added to the release."))}

      # The reason matters here in a way it doesn't for most adds — "already in
      # another open release", "outside your content-type scope" and "release is
      # full" are all things the editor can act on. Re-read the panel too: a
      # release that went live since it was drawn ("no longer open for
      # changes", #2740) should leave the picker, not be offered again.
      {:error, error} ->
        {:noreply,
         socket
         |> reload_release_state()
         |> put_flash(:error, release_error_message(error))}
    end
  end

  def handle_event("release_remove", _params, socket) do
    case socket.assigns.release_item do
      nil ->
        {:noreply, socket}

      item ->
        case CMS.cancel_release_item(item, %{},
               actor: socket.assigns.actor,
               tenant: socket.assigns.current_org
             ) do
          {:ok, _} ->
            {:noreply,
             socket
             |> reload_release_state()
             |> put_flash(:info, gettext("Removed from the release."))}

          # Most often the release went live since the panel was drawn (#2740):
          # re-read it so the panel shows where the item stands now.
          {:error, _} ->
            {:noreply,
             socket
             |> reload_release_state()
             |> put_flash(:error, gettext("Couldn't remove it from that release."))}
        end
    end
  end

  def handle_event("task_complete", %{"id" => id}, socket) when is_binary(id) do
    case Enum.find(socket.assigns.tasks, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      task ->
        case CMS.complete_task(task, %{}, actor: socket.assigns.actor) do
          {:ok, _task} ->
            {:noreply, reload_tasks(socket)}

          {:error, _error} ->
            {:noreply, put_flash(socket, :error, gettext("Couldn't update that task."))}
        end
    end
  end

  # The gallery's picker is multi-select (#482): a gallery is built from several
  # images at once, and re-opening a drawer per image turns "add these eight" into
  # eight round trips through a modal.
  def handle_event("open_gallery_picker", %{"bid" => bid}, socket)
      when is_binary(bid) and bid != "",
      do: {:noreply, socket |> assign(:picking, {:gallery, bid}) |> assign(:picked, [])}

  def handle_event("open_gallery_picker", _params, socket), do: {:noreply, socket}

  # Selection is an ordered list, not a set: the order images are clicked is the
  # order they land in the gallery, which is the least surprising thing a
  # multi-select can do and saves a reorder afterwards.
  def handle_event("toggle_pick", %{"id" => id, "url" => url}, socket)
      when is_binary(id) and is_binary(url) do
    picked = socket.assigns.picked

    picked =
      if Enum.any?(picked, &(&1.id == id)),
        do: Enum.reject(picked, &(&1.id == id)),
        else: picked ++ [%{id: id, url: url}]

    {:noreply, assign(socket, :picked, picked)}
  end

  # A gallery custom field (`multiple` media) uses the same multi-select drawer
  # as the gallery block; its confirm button names the field instead of a block.
  def handle_event("open_field_gallery_picker", %{"field" => name}, socket)
      when is_binary(name) do
    if field_gallery_editable?(socket, name) and field_list_of?(socket, name, :media),
      do: {:noreply, socket |> assign(:picking, {:field_gallery, name}) |> assign(:picked, [])},
      else: {:noreply, socket}
  end

  # Only into the field the drawer was opened for, and only when something was
  # picked: an empty confirm changes nothing and must not mark the draft dirty.
  def handle_event("add_picked_images", %{"field" => name}, socket) when is_binary(name) do
    case socket.assigns do
      %{picking: {:field_gallery, ^name}, picked: [_ | _] = picked} ->
        ids = Enum.map(picked, & &1.id)

        {:noreply,
         socket
         |> update_field_gallery(name, &Enum.uniq(&1 ++ ids))
         |> reset_picker()}

      _other ->
        {:noreply, reset_picker(socket)}
    end
  end

  # Remove and move for a gallery field. (A list of references sends the same
  # edits from its picker — the `ReferencePicker` `handle_info/2` clause.)
  # A single media custom field (#2054) picks through the same drawer, in
  # single-select mode; `pick_image` with `index: "field_media"` lands the pick.
  def handle_event("open_field_media_picker", %{"field" => name}, socket)
      when is_binary(name) do
    if field_media_editable?(socket, name),
      do: {:noreply, assign(socket, :picking, {:field_media, name})},
      else: {:noreply, socket}
  end

  def handle_event("clear_field_media", %{"field" => name}, socket) when is_binary(name),
    do: {:noreply, put_field_media(socket, name, "")}

  # A media sub-field of a flexible item (#2282) picks through the same drawer.
  # The event names the item's `_id` address and the sub-field, never a type or
  # a value: both are resolved against the live form now, so a stale page or a
  # forged address opens nothing and writes nothing.
  def handle_event("open_item_media_picker", %{"at" => at, "field" => sub}, socket)
      when is_binary(at) and is_binary(sub) do
    if item_value_editable?(socket, at, sub, :media),
      do: {:noreply, assign(socket, :picking, {:item_media, at, sub})},
      else: {:noreply, socket}
  end

  def handle_event("open_item_media_picker", _params, socket), do: {:noreply, socket}

  def handle_event("clear_item_media", %{"at" => at, "field" => sub}, socket)
      when is_binary(at) and is_binary(sub),
      do: {:noreply, put_item_value(socket, at, sub, :media, "")}

  def handle_event("clear_item_media", _params, socket), do: {:noreply, socket}

  def handle_event("field_gallery_remove", %{"field" => name, "id" => id}, socket)
      when is_binary(name) and is_binary(id),
      do: {:noreply, update_field_gallery(socket, name, &List.delete(&1, id))}

  def handle_event("field_gallery_move", %{"field" => name, "id" => id, "dir" => dir}, socket)
      when is_binary(name) and is_binary(id) and dir in ["up", "down"] do
    {:noreply, update_field_gallery(socket, name, &move_id(&1, id, dir))}
  end

  # A slider number's blank state (#2432): "Set a value" stores the field's
  # minimum (the value a slider would start on), "Clear" stores none. The
  # event names only the field, never a value, so a forged one can't write
  # anything the slider itself couldn't; and only a field whose widget is a
  # slider answers it. A slider in a group's row or a flexible item (#3944)
  # names its cell as well (`slider_target/1`), resolved the same way.
  def handle_event("number_field_set", params, socket),
    do: {:noreply, put_slider(socket, slider_target(params), :set)}

  def handle_event("number_field_clear", params, socket),
    do: {:noreply, put_slider(socket, slider_target(params), :clear)}

  # The buttons beside a business hours field's days, each naming its field or
  # cell as a slider's do. They write only what the field already holds:
  # Monday's times on other days, or no times on one.
  def handle_event("hours_copy", %{"to" => to} = params, socket) when to in ["weekdays", "week"],
    do: {:noreply, put_hours(socket, slider_target(params), {:copy, to})}

  def handle_event("hours_clear", %{"day" => day} = params, socket) when is_binary(day),
    do: {:noreply, put_hours(socket, slider_target(params), {:clear, day})}

  # A blank break to type in, or one of a day's further breaks taken away: a
  # weekday's (`day`) or a special date's (`entry`, its place in the list). An
  # added one is asked for by the number it gets, so a second click sent before
  # the first was answered adds nothing.
  def handle_event("hours_break_add", %{"break" => number} = params, socket)
      when number in ["2", "3"] do
    target = slider_target(params)

    case hours_day(params) do
      :error ->
        {:noreply, socket}

      day ->
        part =
          case day do
            {:special, index} -> "special-#{index}-break_#{number}_from"
            day -> "#{day}_break_#{number}_from"
          end

        {:noreply,
         socket
         |> put_hours(target, {:add_break, day, String.to_integer(number)})
         |> focus_hours_part(target, part)}
    end
  end

  def handle_event("hours_break_remove", %{"break" => number} = params, socket)
      when number in ["2", "3"] do
    target = slider_target(params)

    # The button that had the focus goes with the break.
    case hours_day(params) do
      :error ->
        {:noreply, socket}

      day ->
        prefix =
          case day do
            {:special, index} -> "special-#{index}"
            day -> day
          end

        {:noreply,
         socket
         |> put_hours(target, {:remove_break, day, String.to_integer(number)})
         |> focus_hours_part(target, "#{prefix}-break-add")}
    end
  end

  # Its special dates, one more or one less. `entry` is a place in that list;
  # `index`, where there is one, is still the group row the field is in.
  # On an add it is the place the new one gets, for the caret.
  def handle_event("hours_special_add", params, socket) do
    target = slider_target(params)
    socket = put_hours(socket, target, :add_special)

    case hours_day(params) do
      {:special, index} -> {:noreply, focus_hours_part(socket, target, "special-#{index}-date")}
      _no_place -> {:noreply, socket}
    end
  end

  def handle_event("hours_special_remove", %{"entry" => entry} = params, socket)
      when is_binary(entry) do
    target = slider_target(params)

    {:noreply,
     socket
     |> put_hours(target, {:remove_special, entry})
     |> focus_hours_part(target, "special-add")}
  end

  # A special date's last day, which makes it a range: a blank one to fill in, or
  # the one it has taken away. `entry` is its place in the list.
  def handle_event("hours_through_add", params, socket),
    do: {:noreply, change_through(socket, params, :add_through, "through")}

  def handle_event("hours_through_remove", params, socket),
    do: {:noreply, change_through(socket, params, :remove_through, "through-add")}

  # One special date for several of the record's business hours at once. The
  # dialog checks the date and sends it back (`handle_info/2`); the change is an
  # edit of the form like any other, stored by the next save.
  def handle_event("special_date_open", _params, socket) do
    case special_date_places(socket) do
      {_values, _definitions, []} -> {:noreply, socket}
      {_values, _definitions, places} -> {:noreply, open_special_date(socket, places)}
    end
  end

  def handle_event("special_date_close", _params, socket),
    do: {:noreply, assign(socket, :special_date, nil)}

  # The items of a list field — a multiple select's terms, a multiple
  # string's phrases (the `TermPicker` hook, each item's ×, and a drag through
  # the shared `Sortable` hook): server-side edits of the form params, as a
  # gallery's are.
  def handle_event("list_item_add", %{"field" => name, "item" => item}, socket)
      when is_binary(name) and is_binary(item) do
    # A label typed or picked in a tag picker names its option's value.
    {:noreply,
     update_list_items(socket, name, fn items, definition ->
       add_item(items, FieldDefinition.option_value(definition, String.trim(item)), definition)
     end)}
  end

  def handle_event("list_item_remove", %{"field" => name, "index" => index}, socket)
      when is_binary(name) and is_binary(index) do
    case Integer.parse(index) do
      {index, ""} ->
        {:noreply,
         update_list_items(socket, name, fn items, _def -> List.delete_at(items, index) end)}

      _other ->
        {:noreply, socket}
    end
  end

  # Pushed by the `Sortable` hook with the items' old positions in their new
  # order; anything that is not a permutation of them is ignored.
  def handle_event("list_item_reorder", %{"field" => name, "order" => order}, socket)
      when is_binary(name) and is_list(order) do
    {:noreply, update_list_items(socket, name, &reorder_items(&1, order, &2))}
  end

  # A repeating group's rows (`GroupRows`): add, remove, move and a dragged
  # order, each a rewrite of the posted rows through the same
  # params-then-validate path a gallery takes, so a row edit is dirty and
  # autosaves like any other field edit.
  def handle_event("group_row_add", %{"field" => name}, socket) when is_binary(name),
    do: {:noreply, update_group_rows(socket, name, &GroupRows.add/2)}

  def handle_event("group_row_remove", %{"field" => name, "index" => index}, socket)
      when is_binary(name) and is_binary(index) do
    {:noreply,
     socket
     |> reset_hours_pastes(name)
     |> update_group_rows(name, index, &GroupRows.remove(&1, &2))}
  end

  def handle_event("group_row_move", %{"field" => name, "index" => index, "dir" => dir}, socket)
      when is_binary(name) and is_binary(index) and dir in ["up", "down"] do
    {:noreply,
     socket
     |> reset_hours_pastes(name)
     |> update_group_rows(name, index, &GroupRows.move(&1, &2, dir))}
  end

  # Pushed by the `Sortable` hook (`data-sort-event`) with the rows' old
  # positions in their new order.
  def handle_event("group_row_reorder", %{"field" => name, "order" => order}, socket)
      when is_binary(name) and is_list(order) do
    {:noreply,
     socket
     |> reset_hours_pastes(name)
     |> update_group_rows(name, fn rows, _def -> GroupRows.reorder(rows, order) end)}
  end

  # A flexible field's items (`FlexibleItems`, #2282): add, remove, move,
  # duplicate and a dragged order. Each names its target by `_id` path, never
  # by position, so a stale page acts on the item it showed, not on whatever
  # now sits at that index; each is a rewrite of the posted items through the
  # same params-then-validate path a group takes.
  def handle_event("flex_add", %{"at" => at, "type" => type}, socket)
      when is_binary(at) and is_binary(type),
      do: {:noreply, update_flexible(socket, at, &FlexibleItems.add(&1, &2, type))}

  def handle_event("flex_remove", %{"at" => at}, socket) when is_binary(at),
    do:
      {:noreply,
       update_flexible_item(socket, at, fn items, _def, id -> FlexibleItems.remove(items, id) end)}

  def handle_event("flex_move", %{"at" => at, "dir" => dir}, socket)
      when is_binary(at) and dir in ["up", "down"] do
    {:noreply,
     update_flexible_item(socket, at, fn items, _def, id -> FlexibleItems.move(items, id, dir) end)}
  end

  def handle_event("flex_duplicate", %{"at" => at}, socket) when is_binary(at),
    do: {:noreply, update_flexible_item(socket, at, &FlexibleItems.duplicate/3)}

  # Pushed by the `Sortable` hook (`data-sort-event`) with the list's address
  # and the items' `_id`s in their new order.
  def handle_event("flex_reorder", %{"field" => at, "order" => order}, socket)
      when is_binary(at) and is_list(order),
      do:
        {:noreply,
         update_flexible(socket, at, fn items, _def -> FlexibleItems.reorder(items, order) end)}

  def handle_event("add_picked_images", %{"bid" => bid}, socket) when is_binary(bid) do
    case socket.assigns.picked do
      [] ->
        {:noreply, reset_picker(socket)}

      picked ->
        # Alt is left blank deliberately rather than seeded from the library
        # item: `MediaItem.alt` is the library-wide description, and what ships
        # is the block's own. Pre-filling it would make a per-placement
        # description look already written, and the publish gate (#403) is what
        # asks for it — better it asks than that a stale default sails past.
        rows = for image <- picked, do: %{"url" => image.url, "media_id" => image.id, "alt" => ""}

        {:noreply, socket} = update_gallery_images(socket, bid, &(&1 ++ rows))
        {:noreply, reset_picker(socket)}
    end
  end

  def handle_event("close_picker", _params, socket),
    do: {:noreply, reset_picker(socket)}

  # The picker's dropzone form (`picker_upload/1`): its change event only
  # carries the entries, which ride on the socket; there is nothing to
  # validate beyond what `allow_upload` already enforces.
  def handle_event("validate_picker_upload", _params, socket), do: {:noreply, socket}

  # Cancel one picker upload, or dismiss one that failed the client-side checks.
  def handle_event("cancel_picker_upload", %{"ref" => ref}, socket) when is_binary(ref),
    do: {:noreply, cancel_upload(socket, :picker_images, ref)}

  # Live-filter the browser grid as the user types.
  def handle_event("search_media", %{"q" => q}, socket) when is_binary(q) do
    results =
      if q == "",
        do: nil,
        else: search_media(q, socket.assigns.actor, socket.assigns.current_org)

    {:noreply, socket |> assign(:media_query, q) |> assign(:picker_media, results)}
  end

  # --- Unsplash (image picker tab) --------------------------------------------
  #
  # Mirrors `KilnCMSWeb.MediaLive`'s own Unsplash tab (search + import), except
  # importing here has to land the new item on whatever the picker was opened
  # for — see `route_picked_item/2` below — rather than just refreshing a
  # library grid.

  def handle_event("picker_tab", %{"tab" => tab}, socket) when tab in ~w(library unsplash) do
    {:noreply, assign(socket, :picker_tab, String.to_existing_atom(tab))}
  end

  def handle_event("unsplash_search", %{"q" => q}, socket) when is_binary(q) do
    if socket.assigns.unsplash_enabled? do
      case String.trim(q) do
        "" ->
          {:noreply,
           socket
           |> assign(:unsplash_query, "")
           |> assign(:unsplash_photos, [])
           |> assign(:unsplash_more?, false)
           |> assign(:unsplash_searching?, false)}

        query ->
          {:noreply,
           socket
           |> assign(:unsplash_query, query)
           |> assign(:unsplash_page, 1)
           |> assign(:unsplash_searching?, true)
           |> start_async(:unsplash_search, fn -> {query, 1, Unsplash.search(query, 1)} end)}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("unsplash_load_more", _params, socket) do
    if socket.assigns.unsplash_enabled? do
      %{unsplash_query: query, unsplash_page: page} = socket.assigns
      next = page + 1

      {:noreply,
       socket
       |> assign(:unsplash_searching?, true)
       |> start_async(:unsplash_search, fn -> {query, next, Unsplash.search(query, next)} end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("unsplash_import", %{"id" => id}, socket) when is_binary(id) do
    if socket.assigns.unsplash_enabled? do
      photo = Enum.find(socket.assigns.unsplash_photos, &(&1.id == id))

      if is_nil(photo) or MapSet.member?(socket.assigns.unsplash_importing, id) do
        {:noreply, socket}
      else
        actor = socket.assigns.actor
        org = socket.assigns.current_org
        # What the drawer is open for, and which opening of it: the result
        # lands only if both still hold when it arrives.
        target = {socket.assigns.picker_session, socket.assigns.picking}

        {:noreply,
         socket
         |> assign(:unsplash_importing, MapSet.put(socket.assigns.unsplash_importing, id))
         |> start_async({:unsplash_import, id}, fn ->
           {target, Unsplash.import_photo(photo, actor: actor, tenant: org)}
         end)}
      end
    else
      {:noreply, socket}
    end
  end

  # Server-side tag vocabulary filter (#1149). The box lives inside the content
  # form, so the TagFilter hook stops propagation and pushes this event rather
  # than letting `phx-change` mark the document dirty on every keystroke.
  def handle_event("filter_tags", %{"q" => q}, socket) when is_binary(q) do
    prev = socket.assigns.tag_query
    q = String.trim(q)

    socket =
      socket
      |> assign(:tag_query, q)
      |> assign(
        :tags,
        load_org_tags(socket.assigns.actor, socket.assigns.current_org, q)
      )
      |> refresh_tag_index()

    # Clearing a filter undoes the force-open the template applied while
    # narrowing — except for sections that now hold a live tick. Folding those
    # away would hide the box the editor just checked (#523, e2e).
    socket =
      if prev != "" and q == "" do
        selected = selected_tag_ids(socket.assigns.form, socket.assigns.record)

        keep =
          for section <- with_counts(socket.assigns.tag_index.sections, selected),
              section.selected_count > 0,
              into: MapSet.new(),
              do: section.key

        update(socket, :tag_sections_open, &MapSet.union(&1, keep))
      else
        socket
      end

    {:noreply, socket}
  end

  # Add a tag from the picker's filter box (#1805): the "Create tag" button, or
  # Enter in the box (the TagFilter hook sends what is typed). A name that
  # already exists ticks that tag instead of making a second one. Only the tag
  # row is written now; attaching it is an ordinary tick, so it reaches the
  # entry through the draft and Save like any other.
  def handle_event("create_tag", %{"name" => name}, socket) when is_binary(name) do
    %{actor: actor, current_org: org} = socket.assigns

    cond do
      not socket.assigns.can_create_tag? or shared_link_locked?(socket, :tags) ->
        {:noreply, socket}

      socket.assigns.conflict ->
        {:noreply, put_flash(socket, :error, gettext("Reload the page before changing tags."))}

      true ->
        case InlineTerms.find_or_create(:tag, name, actor, org) do
          {:ok, tag, _how} ->
            {:noreply, pick_new_tag(socket, tag)}

          {:error, message} ->
            {:noreply, put_flash(socket, :error, message)}

          :ignore ->
            {:noreply, socket}
        end
    end
  end

  def handle_event("create_tag", _params, socket), do: {:noreply, socket}

  # The Category field's "New category" affordance (#1805). The name field sits
  # inside the editor form, so — like `comment_draft` — it carries its own
  # `phx-change` and the Add button reads the synced assign.
  def handle_event("category_new_open", _params, socket) do
    if socket.assigns.can_create_category? and not shared_locked?(socket, :category_id) do
      {:noreply, socket |> assign(:category_draft, "") |> assign(:category_error, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("category_new_cancel", _params, socket),
    do: {:noreply, socket |> assign(:category_draft, nil) |> assign(:category_error, nil)}

  def handle_event("category_new_draft", params, socket) do
    case {socket.assigns.category_draft, params["new_category_name"]} do
      {draft, value} when is_binary(draft) and is_binary(value) ->
        {:noreply, socket |> assign(:category_draft, value) |> assign(:category_error, nil)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("create_category", params, socket) do
    %{actor: actor, current_org: org} = socket.assigns
    # Enter in the field sends what is typed (the hook); the button relies on
    # the synced draft.
    name = params["name"] || socket.assigns.category_draft

    cond do
      not socket.assigns.can_create_category? or is_nil(socket.assigns.category_draft) ->
        {:noreply, socket}

      socket.assigns.conflict ->
        {:noreply,
         put_flash(socket, :error, gettext("Reload the page before changing the category."))}

      true ->
        case InlineTerms.find_or_create(:category, name, actor, org) do
          {:ok, category, _how} ->
            {:noreply, pick_new_category(socket, category)}

          {:error, message} ->
            {:noreply, assign(socket, :category_error, message)}

          :ignore ->
            {:noreply, socket}
        end
    end
  end

  # Set the social card image from the library (#476). No `id` in the match —
  # `apply_pick(:seo_image, ...)` never reads it, so binding it here would be
  # an unguarded client value with nothing to guard it against (#764).
  def handle_event("pick_image", %{"index" => "seo_image", "url" => url}, socket)
      when is_binary(url),
      do: {:noreply, socket |> apply_pick(:seo_image, nil, url) |> reset_picker()}

  # Set the featured image from the library (#154).
  def handle_event("pick_image", %{"index" => "featured", "id" => media_id}, socket)
      when is_binary(media_id),
      do: {:noreply, socket |> apply_pick(:featured, media_id, nil) |> reset_picker()}

  # Insert a library image as a brand-new image block (browser opened from the
  # editor chrome): the URL becomes the block content and its id is stashed in
  # `data` so delivery can build srcset.
  def handle_event("pick_image", %{"index" => "new", "id" => media_id, "url" => url}, socket)
      when is_binary(media_id) and is_binary(url),
      do: {:noreply, socket |> apply_pick(:new, media_id, url) |> reset_picker()}

  # Set a single media custom field (#2054) — only the field the drawer was
  # opened for, so a stale or crafted pick can't land somewhere else.
  def handle_event("pick_image", %{"index" => "field_media", "field" => name, "id" => id}, socket)
      when is_binary(name) and is_binary(id) do
    case socket.assigns.picking do
      {:field_media, ^name} = target ->
        {:noreply, socket |> apply_pick(target, id, nil) |> reset_picker()}

      _other ->
        {:noreply, reset_picker(socket)}
    end
  end

  # Set a media sub-field of a flexible item (#2282) — only the item and
  # sub-field the drawer was opened for.
  def handle_event(
        "pick_image",
        %{"index" => "item_media", "at" => at, "field" => sub, "id" => id},
        socket
      )
      when is_binary(at) and is_binary(sub) and is_binary(id) do
    case socket.assigns.picking do
      {:item_media, ^at, ^sub} = target ->
        {:noreply, socket |> apply_pick(target, id, nil) |> reset_picker()}

      _other ->
        {:noreply, reset_picker(socket)}
    end
  end

  # Fill the existing image block identified by `bid`. Its current position is
  # resolved from the live form now, not captured when the picker opened, so a
  # concurrent reorder/removal can't misdirect the image (audit T5.1).
  def handle_event("pick_image", %{"index" => "block", "bid" => bid} = p, socket)
      when is_binary(bid) do
    %{"id" => media_id, "url" => url} = p
    {:noreply, socket |> apply_pick({:block, bid}, media_id, url) |> reset_picker()}
  end

  # Open the file-library drawer to fill a specific `:file` block (#481).
  # Mirrors `open_picker`/"pick_image" for images, but a distinct assign
  # (`@file_picking`) rather than reusing `@picking` — the two libraries
  # (`@media` images-only, `@file_media` documents-only, see mount) are
  # filtered opposites of each other, so one picker component can't serve
  # both without threading a mode flag through every existing `@picking`
  # match in this module.
  def handle_event("open_file_picker", %{"bid" => bid}, socket) when is_binary(bid) and bid != "",
    do: {:noreply, assign(socket, :file_picking, bid)}

  def handle_event("open_file_picker", _params, socket), do: {:noreply, socket}

  def handle_event("close_file_picker", _params, socket), do: {:noreply, reset_picker(socket)}

  # Live-filter the file-picker grid as the user types.
  def handle_event("search_file_media", %{"q" => q}, socket) when is_binary(q) do
    results =
      if q == "",
        do: nil,
        else: search_media(q, socket.assigns.actor, socket.assigns.current_org, :file)

    {:noreply, socket |> assign(:file_query, q) |> assign(:picker_files, results)}
  end

  # Fill the file block identified by `@file_picking` from the library.
  # `content_type`/`byte_size`/`filename` are looked up server-side from the
  # actor-authorized `MediaItem` rather than trusted from the click payload —
  # denormalizing a client-supplied size/type onto the block would let it
  # display something that doesn't match what `MediaDownloadController`
  # actually serves. A direct `get_media_item` here, not a lookup in
  # `@file_media`/`@picker_files`: a search result outside the mounted
  # window lives ONLY in `@picker_files`, and an id present in neither list
  # (a stale click, or a co-editor's concurrent delete) must still resolve
  # correctly rather than silently no-op.
  def handle_event("pick_file", %{"id" => media_id}, socket) when is_binary(media_id) do
    bid = socket.assigns.file_picking
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    with {:ok, item} <- CMS.get_media_item(media_id, actor: actor, tenant: org),
         index when not is_nil(index) <- block_index_by_id(socket.assigns.form, bid) do
      blocks =
        socket.assigns.form
        |> full_blocks_input()
        |> List.update_at(
          index,
          &Map.merge(&1, %{
            "media_id" => item.id,
            "filename" => item.filename,
            "content_type" => item.content_type,
            "byte_size" => item.byte_size
          })
        )

      params = socket.assigns.form |> AshPhoenix.Form.params() |> Map.put("blocks", blocks)

      socket = socket |> revalidate(params) |> reset_picker()
      broadcast_preview(socket)
      {:noreply, mark_dirty(socket)}
    else
      _ -> {:noreply, reset_picker(socket)}
    end
  end

  # Open the A/V drawer to fill one field pair of a video/audio block (#494).
  #
  # `field` distinguishes the three things a video block picks from a library:
  # the video itself, its poster image, and its WebVTT caption track. They
  # need three different libraries (`:av`, `:image`, `:captions`) and write
  # three different field pairs, so the target is `{block_id, field}` — one
  # drawer parameterized, rather than three near-identical copies of the
  # `@file_picking` machinery.
  def handle_event("open_av_picker", %{"bid" => bid, "field" => field}, socket)
      when is_binary(bid) and bid != "" and field in ~w(media poster captions) do
    if block_fields_locked?(socket, bid, av_media_fields(field)),
      do: {:noreply, socket},
      else: {:noreply, assign(socket, :av_picking, {bid, field})}
  end

  def handle_event("open_av_picker", _params, socket), do: {:noreply, socket}

  def handle_event("close_av_picker", _params, socket), do: {:noreply, reset_picker(socket)}

  # Live-filter the A/V picker grid as the user types, against whichever
  # library the open target wants.
  def handle_event("search_av_media", %{"q" => q}, socket) when is_binary(q) do
    results =
      if q == "",
        do: nil,
        else:
          search_media(
            q,
            socket.assigns.actor,
            socket.assigns.current_org,
            av_picker_kind(socket.assigns.av_picking)
          )

    {:noreply, socket |> assign(:av_query, q) |> assign(:picker_av, results)}
  end

  # Fill the field pair identified by `@av_picking`. Everything denormalized
  # onto the block is read server-side from the actor-authorized `MediaItem`,
  # never trusted from the click payload — same reasoning as `pick_file`, and
  # the same direct `get_media_item` rather than a lookup in the mounted list
  # (a search result outside the mounted window lives only in `@picker_av`).
  def handle_event("pick_av", %{"id" => media_id}, socket) when is_binary(media_id) do
    with {bid, field} <- socket.assigns.av_picking,
         false <- block_fields_locked?(socket, bid, av_media_fields(field)),
         {:ok, item} <-
           CMS.get_media_item(media_id,
             actor: socket.assigns.actor,
             tenant: socket.assigns.current_org
           ),
         index when not is_nil(index) <- block_index_by_id(socket.assigns.form, bid) do
      blocks =
        socket.assigns.form
        |> full_blocks_input()
        |> List.update_at(index, &Map.merge(&1, av_block_patch(field, item)))

      params = socket.assigns.form |> AshPhoenix.Form.params() |> Map.put("blocks", blocks)

      socket = socket |> revalidate(params) |> reset_picker()
      broadcast_preview(socket)
      {:noreply, mark_dirty(socket)}
    else
      _ -> {:noreply, reset_picker(socket)}
    end
  end

  # Retire one of the redirects listed under the address field. Only a row the
  # panel rendered — one standing under THIS record — is reachable from here:
  # the id is matched against `@redirects`, never fetched, so a crafted event
  # cannot name a redirect at some other record. The destroy then runs as the
  # actor, and `Redirect`'s policy re-proves that they may write the target
  # (`Checks.WritesRedirectTarget`) — the same gate `@may_write?` shows the
  # button behind, asked again by the layer that owns it.
  def handle_event("delete_redirect", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    with %{} = redirect <- Enum.find(socket.assigns.redirects, &(&1.id == id)),
         :ok <- CMS.destroy_redirect(redirect, actor: actor, tenant: org) do
      {:noreply, socket |> load_redirects() |> put_flash(:info, gettext("Redirect deleted."))}
    else
      # Already gone (deleted from `/editor/redirects`, or by the record moving
      # back onto that path) or refused — either way the list is stale, so
      # reload it alongside the message.
      _ ->
        {:noreply,
         socket
         |> load_redirects()
         |> put_flash(:error, gettext("Couldn't delete that redirect."))}
    end
  end

  # A Save posts every input, as a change does, so one submitted from inputs
  # rendered before a rebuild is dropped the same way (#3284).
  #
  # Saving is paused in a conflict, and not by the disabled button alone.
  # "Reload latest" is the way on.
  def handle_event("save", %{"form" => params} = all, socket) when is_map(params) do
    cond do
      socket.assigns.conflict -> {:noreply, refuse_conflicted_save(socket)}
      stale_form?(all, socket) -> {:noreply, drop_stale_edit(socket)}
      true -> save_form(params, all, socket)
    end
  end

  # Discard local changes and reload the latest saved version, clearing the
  # conflict. (The simplest safe resolution — a merge UI is future work.)
  # A record gone from under the editor (#2332) has no latest version; the
  # banner no longer offers this, and the form is kept.
  #
  # Not when it would take away a record card with unsaved edits (#3254): the
  # reload rebuilds this form while the cards keep their own state, so a card
  # whose row the latest version still has keeps its edits, and one whose row
  # is gone would lose them. Nor while a cascade runs: the reload would give
  # its parent write a lock version the older params would then pass.
  def handle_event("reload_conflict", _params, %{assigns: %{cascade: %{}}} = socket),
    do: {:noreply, put_flash(socket, :info, cascade_running_message())}

  # The banner's Reload is a click elsewhere, so no input keeps focus through
  # it (#3284). Not in `load_latest/2`: a lock takeover reloads with the
  # caret in the field it took.
  def handle_event("reload_conflict", _params, socket) do
    with {:ok, record} <- fetch_latest(socket),
         [] <- dirty_cards_lost(socket, record) do
      {:noreply,
       socket
       |> load_latest(record)
       |> update(:reloads, &(&1 + 1))
       |> assign(:caret_field, nil)
       # The conflict's own message, which the reload has answered (#4025).
       |> clear_flash(:error)
       |> put_flash(:info, gettext("Reloaded the latest version."))}
    else
      :gone -> {:noreply, flag_gone(socket)}
      lost -> {:noreply, refuse_for_cards(socket, :reload, lost)}
    end
  end

  # Half a date can't be sent, so when its input goes the page says only that
  # it went (assets/js/utc_datetime.js). Changes nothing but the flash.
  def handle_event("date_cleared", _params, socket) do
    {:noreply,
     put_flash(
       socket,
       :error,
       gettext(
         "A date you had only half typed was cleared, because this page was updated. Check the dates in Settings."
       )
     )}
  end

  # The strip's two ways out (`CardNotice`). Discard asks each card the strip
  # was raised for to put its own edits back, in this session only: nothing is
  # written, so there is nothing to authorize, and the cards are the server's,
  # never the client's to name. The strip goes when the cards report clean.
  def handle_event("discard_notice_cards", _params, socket) do
    socket = drop_unmounted_dirty(socket)

    for %{cards: cards} <- List.wrap(socket.assigns.card_notice),
        {_name, picker_id, keys} <- cards,
        key <- keys do
      send_update(KilnCMSWeb.ContentEditor.ReferenceInline,
        id: card_id(picker_id, key),
        discard: true
      )
    end

    {:noreply, socket}
  end

  def handle_event("dismiss_card_notice", _params, socket),
    do: {:noreply, assign(socket, :card_notice, nil)}

  # This tab's rich-text blocks could not join the collab room (refused, timed
  # out, or the socket never connected) and mounted single-user editors
  # (#2772). Their text is in this session's form and nowhere else, so this
  # session must save it itself rather than stand down for a persister that
  # reads the room. It changes only how this session saves its own form, so
  # there is nothing to authorize beyond the mount's own editor gate.
  #
  # Idempotent: every collab-bound block that falls back sends it. The first
  # one marks this tab solo in presence too (#3387), so the other sessions
  # leave it out of their persister election: its form holds none of the
  # room's text.
  def handle_event("collab_unavailable", _params, %{assigns: %{collab_solo?: true}} = socket),
    do: {:noreply, socket}

  def handle_event("collab_unavailable", _params, socket) do
    %{kind: kind, record: record, actor: actor} = socket.assigns
    if record, do: Presence.mark_solo(self(), kind, record.id, actor.id)
    socket = assign(socket, :collab_solo?, true)

    # What this session left to the persister is its own to save now (#3941): a
    # title typed before has no autosave scheduled, and nothing else would
    # schedule one. If someone saved since, the save meets the lock and the
    # conflict banner says so.
    {:noreply, if(socket.assigns.save_state == :synced, do: mark_dirty(socket), else: socket)}
  end

  # Somebody published this document while a collab room was open (#1061). The
  # publish carried the room's converged prose into its own write, so nothing
  # typed up to that point is lost — but from here nothing persists: this
  # client stops autosaving on a non-draft (`mark_dirty/1`), and the server
  # checkpoint is refused by `:autosave`'s draft-only filter. So reload onto the
  # published record and say what happened, rather than leaving the editor
  # typing into a doc that is going nowhere.
  #
  # Unless that would lose something (#3771): a record card with unsaved edits
  # whose row the published record does not have, or the text a running Save
  # cascade is waiting to write. Then the form is held behind the conflict
  # banner (`adopt_published/3`).
  #
  # Idempotent: every rich-text block on the page hears the browser event, so
  # this arrives once per block. A form already held stays held: a second
  # event must not rebuild what the first one kept.
  def handle_event("collab_published", _params, socket) do
    if socket.assigns.record.state == :published or socket.assigns.conflict do
      {:noreply, socket}
    else
      case fetch(
             socket.assigns.kind,
             socket.assigns.record.id,
             socket.assigns.actor,
             socket.assigns.current_org
           ) do
        {:ok, record} ->
          {:noreply, adopt_published(socket, record, dirty_cards_lost(socket, record))}

        # Published, then trashed before this arrived (#2332).
        :gone ->
          {:noreply, flag_gone(socket)}

        {:error, error} ->
          raise Ash.Error.to_error_class(error)
      end
    end
  end

  def handle_event("workflow", %{"action" => action}, socket) when is_binary(action) do
    case begin_cascade(socket, {:workflow, action}) do
      {:started, socket} -> {:noreply, socket}
      {:none, socket} -> {:noreply, run_workflow(socket, action)}
    end
  end

  # The lost-update guard's panel (#1815): one choice per field, or one for
  # all, then publish. Only keys the panel was opened with can be chosen.
  def handle_event("conflict_choose", %{"key" => key, "choice" => choice}, socket)
      when is_binary(key) and choice in ["mine", "theirs"] do
    if key in (socket.assigns.publish_conflicts || []) do
      {:noreply, update(socket, :conflict_choices, &Map.put(&1, key, choice))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("conflict_choose_all", %{"choice" => choice}, socket)
      when choice in ["mine", "theirs"] do
    choices = Map.new(socket.assigns.publish_conflicts || [], &{&1, choice})
    {:noreply, assign(socket, :conflict_choices, choices)}
  end

  def handle_event("conflict_cancel", _params, socket), do: {:noreply, close_conflicts(socket)}

  # The change-severity question (`KilnCMS.CMS.Severity`). Choosing only records
  # the answer; the action is the judge of whether it was needed, so a forged
  # choice buys nothing. Only the three severities are taken, and only while the
  # question is open.
  def handle_event("change_note", %{"_kiln_change_note" => note}, socket) when is_binary(note) do
    socket = assign(socket, :change_note, note)

    if ChangeNotes.normalize(note),
      do: {:noreply, assign(socket, :change_note_error?, false)},
      else: {:noreply, socket}
  end

  def handle_event("change_note", _params, socket), do: {:noreply, socket}

  def handle_event("severity_choose", %{"severity" => severity}, socket)
      when is_binary(severity) do
    chosen = Enum.find(Severity.severities(), &(Atom.to_string(&1) == severity))

    if socket.assigns.may_write? and socket.assigns.severity_ask != nil and chosen != nil do
      {:noreply, socket |> assign(:severity_choice, severity) |> assign(:severity_error?, false)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("severity_choose", _params, socket), do: {:noreply, socket}

  def handle_event("severity_cancel", _params, socket), do: {:noreply, close_severity(socket)}

  def handle_event("severity_confirm", _params, socket) do
    case socket.assigns do
      %{may_write?: true, severity_ask: %{} = ask, severity_choice: choice} when choice != nil ->
        case begin_cascade(socket, {:publish_asked, ask}) do
          {:started, socket} -> {:noreply, socket}
          {:none, socket} -> {:noreply, publish_asked(socket, ask)}
        end

      %{severity_ask: %{}} ->
        {:noreply, assign(socket, :severity_error?, true)}

      _closed ->
        {:noreply, socket}
    end
  end

  def handle_event("conflict_publish", _params, socket) do
    keys = socket.assigns.publish_conflicts || []
    choices = Map.take(socket.assigns.conflict_choices, keys)

    if map_size(choices) == length(keys) do
      case begin_cascade(socket, {:publish_changes, choices}) do
        {:started, socket} -> {:noreply, socket}
        {:none, socket} -> {:noreply, publish_changes(socket, choices)}
      end
    else
      {:noreply,
       put_flash(socket, :error, gettext("Choose which version to keep for each field first."))}
    end
  end

  # A human attests the content is still correct (docs/content-lifecycles.md).
  # Its own event rather than a `workflow` action, because it is not one: `state`
  # does not move, and `run_workflow`'s flash ("Updated to published") would be
  # a lie about what just happened.
  #
  # The form is rebuilt from the record afterwards, so it settles first, the
  # way a transition does (#2777): pending text is saved, and unsaved
  # Settings stop it rather than vanishing.
  def handle_event("mark_reviewed", _params, socket) do
    with true <- socket.assigns.may_write?,
         {:ok, socket} <- settle_before_edit(socket) do
      {:noreply, mark_reviewed(socket)}
    else
      false -> {:noreply, socket}
      {:error, socket} -> {:noreply, socket}
    end
  end

  # One-click translation: duplicate this record's content into a new draft in
  # the target locale and jump to its editor.
  #
  # Gated on `may_write?` for the reason the Duplicate handler below is (#922):
  # this is the same shape — forking the record's payload into a new draft —
  # and it was the other affordance in this file offered to an actor who may
  # only read this record.
  def handle_event("create_translation", %{"locale" => locale}, socket) when is_binary(locale) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    if socket.assigns.may_write? do
      {translation, withheld} =
        KilnCMS.CMS.Translations.create_translation_with_notes!(kind, record, locale,
          actor: actor,
          tenant: record.org_id
        )

      {:noreply,
       socket
       |> put_flash(:info, translation_flash(locale, withheld))
       |> push_navigate(to: ~p"/editor/content/#{kind}/#{translation.id}")}
    else
      {:noreply, socket}
    end
  rescue
    # Distinguished from a generic failure because it is not one: the refusal is
    # a permission boundary the editor can act on (ask for the grant), and
    # "couldn't create that translation" would read as a broken feature (#1157).
    _error in KilnCMS.CMS.Translations.BlocksWithheldError ->
      {:noreply,
       put_flash(
         socket,
         :error,
         gettext("Your role cannot copy this content's blocks, so it cannot be translated.")
       )}

    error ->
      AccessHold.raise_unreadable(error)
      {:noreply, put_flash(socket, :error, gettext("Couldn't create that translation."))}
  end

  # One-click duplicate (#471): clone this record's saved payload into a new
  # draft of the same locale and jump to it. Unsaved edits don't travel — the
  # copy is made from the row, so the autosave that just ran is the boundary.
  #
  # Refused server-side too (#922), for the reason `seo_suggest` states: the
  # hidden button is not the boundary, a replayed or forged event arrives here
  # regardless. It closes no hole today — `Checks.EditableContentType` gates
  # authoring and updating alike, so `may_write?` and "may create one of these"
  # are the same question and the create refuses this actor anyway. What shipped
  # was a button whose only possible outcome was an error flash.
  #
  # Be precise about what this gate can see, because the obvious claim for it is
  # wrong: `may_write?` is `Ash.can?`, which evaluates the POLICY chain only.
  # `:autosave` already carries a per-record condition — `change filter(state ==
  # :draft)` — and `Ash.can?` is blind to it. That blindness is load-bearing
  # here (a published record stays duplicable, which is right), but it also
  # means a future per-record rule written as a change or a validation would be
  # just as invisible; only one written as a policy check would reach this gate.
  # So the reason to refuse here is not "it catches whatever comes next" — it is
  # that a forged event now gets the same answer the UI gave.
  def handle_event("duplicate", _params, socket) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    if socket.assigns.may_write? do
      case KilnCMS.CMS.Duplication.duplicate(kind, record, actor: actor, tenant: record.org_id) do
        {:ok, copy, []} ->
          {:noreply,
           socket
           |> put_flash(:info, gettext("Duplicated as a new draft."))
           |> push_navigate(to: ~p"/editor/content/#{kind}/#{copy.id}")}

        # Some of the source did not travel — a field grant dropped attributes, or
        # the block policy reset values this editor could not have set. Saying so
        # is the difference between "duplication is broken" and "your role cannot
        # copy those fields" (#929).
        {:ok, copy, withheld} ->
          {:noreply,
           socket
           |> put_flash(
             :info,
             gettext(
               "Duplicated as a new draft. Not copied, because your role cannot set them: %{fields}.",
               fields: Enum.join(withheld, ", ")
             )
           )
           |> push_navigate(to: ~p"/editor/content/#{kind}/#{copy.id}")}

        {:error, reason} ->
          AccessHold.raise_unreadable(reason)
          {:noreply, put_flash(socket, :error, gettext("Couldn't duplicate that content."))}
      end
    else
      {:noreply, socket}
    end
  end

  # "Move to trash" from the Settings tab (#2137). The section is drawn only
  # for `@may_trash?`, and the policy is asked again here, so a forged event
  # from someone the section was never offered to is refused before any
  # write. Edits still waiting for the autosave debounce are saved first, the
  # way a workflow transition settles them (`settle_before_workflow/1`): the
  # trash is restorable, and what comes back should be what was on screen. A
  # save that fails stops the trash and says why.
  #
  # An editor already in the gone state (#2529: told by the broadcast, or by a
  # refused write) has `save_state: :unsaved`, so settling would refuse with
  # "Save your changes…". What was asked for is done; say so and leave, as the
  # stale branch of `move_to_trash/1` does. No write, so no policy to ask.
  def handle_event("move_to_trash", _params, %{assigns: %{gone: true}} = socket) do
    {:noreply,
     socket
     |> put_flash(:info, gettext("Someone else already moved this to the trash or deleted it."))
     |> push_navigate(to: ~p"/editor")}
  end

  def handle_event("move_to_trash", _params, socket) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    if socket.assigns.may_trash? and
         ContentTypes.can_destroy?(kind, record, actor, tenant: record.org_id) do
      case begin_cascade(socket, :trash) do
        {:started, socket} -> {:noreply, socket}
        {:none, socket} -> {:noreply, settle_then_trash(socket)}
      end
    else
      {:noreply,
       put_flash(
         socket,
         :error,
         KilnCMSWeb.WorkflowMessages.forbidden("trash", refusal_context(socket))
       )}
    end
  end

  # ── Version compare (#467) ─────────────────────────────────────────────────

  def handle_event("toggle_compare", %{"version_id" => version_id}, socket)
      when is_binary(version_id) do
    picks = socket.assigns.compare_pick

    picks =
      cond do
        version_id in picks -> List.delete(picks, version_id)
        length(picks) < 2 -> picks ++ [version_id]
        # Two is the comparison. Picking a third retires the older choice rather
        # than making the editor clear the selection first.
        true -> tl(picks) ++ [version_id]
      end

    {:noreply, assign(socket, :compare_pick, picks)}
  end

  def handle_event("open_compare", _params, socket) do
    case build_compare(socket, socket.assigns.compare_pick) do
      {:ok, compare} ->
        {:noreply, assign(socket, :compare, compare)}

      :error ->
        {:noreply,
         socket
         |> assign(:compare, nil)
         |> put_flash(:error, gettext("Couldn't compare those versions."))}
    end
  end

  def handle_event("close_compare", _params, socket) do
    {:noreply, assign(socket, :compare, nil)}
  end

  # Preview the blocks as one listed save left them. Read-only.
  #
  # The seq is client-sent, so it is looked up in the list, read again here:
  # that asks `changes_visible?/1` again (a forged event arrives whatever is
  # rendered), and admits only a save's last event. Any other number is a cut
  # inside a save, a state the document never held, or no event of this
  # document at all, and is ignored. A list held since before a retention
  # prune could also name a save the log can no longer replay.
  def handle_event("preview_change", %{"seq" => seq}, socket) when is_binary(seq) do
    socket = assign(socket, :changes, read_changes(socket))
    record = socket.assigns.record

    with %{saves: saves} <- socket.assigns.changes,
         {seq, ""} <- Integer.parse(seq),
         %{} = save <- Enum.find(saves, &(&1.seq == seq)) do
      blocks =
        History.replay(RecordBlockEvents.document_type(record.__struct__), record.id,
          upto_seq: seq,
          org_id: Accounts.org_id(socket.assigns.current_org)
        )

      {:noreply,
       assign(socket, :change_preview, %{
         at: save.at,
         who: save.who,
         html: past_state_html(blocks)
       })}
    else
      _not_a_listed_save -> {:noreply, socket}
    end
  end

  def handle_event("preview_change", _params, socket), do: {:noreply, socket}

  def handle_event("close_change_preview", _params, socket) do
    {:noreply, assign(socket, :change_preview, nil)}
  end

  # Restore is two steps (#2294): "restore" (both buttons, the compare modal's
  # and the history list's) only PREVIEWS; "confirm_restore" writes. The gate is
  # here rather than on the buttons because a forged event arrives regardless of
  # what is rendered. A preview is offered only to someone whose restore could
  # succeed: `Ash.can?` is blind to the field-grant refusal (it lives in a
  # change, not a policy), so that is checked by hand in `restore_refusal/1`.
  #
  # Both steps save the text still waiting for autosave first
  # (`settle_before_restore/1`, #3969): it is then in the history, and what the
  # preview compares with is what is on screen.
  def handle_event("restore", %{"version_id" => version_id}, socket) when is_binary(version_id) do
    with :ok <- restore_refusal(socket),
         {:ok, socket} <- settle_before_restore(socket) do
      {:noreply, preview_restore(socket, version_id)}
    else
      {:refused, message} -> {:noreply, put_flash(socket, :error, message)}
      {:error, socket} -> {:noreply, socket}
    end
  end

  def handle_event("cancel_restore", _params, socket) do
    {:noreply, assign(socket, :restore_preview, nil)}
  end

  def handle_event("confirm_restore", %{"version_id" => version_id}, socket)
      when is_binary(version_id) do
    with :ok <- restore_refusal(socket),
         %{version_id: ^version_id, error: nil} = shown <- socket.assigns.restore_preview,
         {:ok, socket} <- settle_before_restore(socket) do
      {:noreply, confirm_restore(socket, version_id, shown)}
    else
      {:refused, message} -> {:noreply, put_flash(socket, :error, message)}
      {:error, socket} -> {:noreply, assign(socket, :restore_preview, nil)}
      # No preview for this version (a forged or stale confirm): nothing to do.
      _no_preview -> {:noreply, socket}
    end
  end

  defp preview_restore(socket, version_id) do
    case restorable_preview(socket, version_id) do
      {:ok, preview} -> assign(socket, :restore_preview, preview)
      {:error, socket} -> socket
    end
  end

  # Asked again: a card or a setting may have been edited since the preview.
  defp confirm_restore(socket, version_id, shown) do
    case restorable_preview(socket, version_id) do
      {:ok, fresh} ->
        if same_restore?(shown, fresh) do
          run_restore(socket, version_id)
        else
          # The document or the schema moved since the preview was drawn: what
          # would be restored is no longer what the editor agreed to.
          socket
          |> assign(:restore_preview, fresh)
          |> put_flash(:info, gettext("That version changed since the preview. Review it again."))
        end

      {:error, socket} ->
        socket
    end
  end

  # The preview, or the socket saying why this version can't be restored over
  # what this session holds.
  defp restorable_preview(socket, version_id) do
    with {:ok, preview} <- build_restore_preview(socket, version_id),
         [] <- restore_cards_lost(socket, preview),
         false <- restore_reverts_settings?(socket, preview) do
      {:ok, preview}
    else
      [_ | _] = lost ->
        {:error, refuse_restore_for_cards(socket, lost)}

      true ->
        {:error,
         socket
         |> assign(:restore_preview, nil)
         |> put_flash(
           :error,
           gettext(
             "That version would change settings, and you have settings that aren't saved. Save them first, then restore again."
           )
         )}

      :version_gone ->
        {:error,
         socket
         |> assign(:restore_preview, nil)
         |> load_versions()
         |> put_flash(
           :error,
           gettext(
             "That version is no longer in the history: a newer autosave replaced it. Pick a version from the updated list."
           )
         )}

      :error ->
        {:error, put_flash(socket, :error, gettext("Couldn't restore that version."))}
    end
  end

  # A restore rebuilds the form, so text only this form holds is saved first
  # (#3969). Where there is no autosave to do it (in review, scheduled, archived)
  # or another editor's session saves the shared text (`:synced`, which leaves a
  # title typed here unsaved, and whose form here can be behind theirs), the
  # person saves it.
  # Gone: the banner's own message says so, and there is nothing to reload.
  defp settle_before_restore(%{assigns: %{gone: true}} = socket), do: {:error, socket}

  defp settle_before_restore(%{assigns: %{conflict: true}} = socket),
    do: {:error, put_flash(socket, :error, restore_conflict_message())}

  defp settle_before_restore(%{assigns: %{save_state: :saved}} = socket), do: {:ok, socket}

  defp settle_before_restore(
         %{assigns: %{save_state: state, form_version: form_version}} = socket
       )
       when state in [:pending, :error] do
    socket = socket |> cancel_autosave_timer() |> do_autosave()

    cond do
      # The message for a refused save, unless the record is gone, says "before
      # saving". This person was restoring.
      socket.assigns.conflict ->
        settle_before_restore(socket)

      socket.assigns.save_state != :saved ->
        {:error,
         put_flash(
           socket,
           :error,
           gettext("Couldn't save your latest changes — fix the errors below, then try again.")
         )}

      # A peer's save came in right behind it, and the form is now theirs.
      socket.assigns.form_version != form_version ->
        {:error,
         put_flash(
           socket,
           :error,
           gettext("Someone else's changes were just loaded. Check them, then restore again.")
         )}

      true ->
        {:ok, socket}
    end
  end

  defp settle_before_restore(socket),
    do: {:error, put_flash(socket, :error, gettext("Save your changes first."))}

  defp restore_conflict_message do
    gettext(
      "Someone changed this content after you opened it, so the version wasn't restored. Reload latest, then restore again."
    )
  end

  # Unsaved Settings go back on the restored form (`keep_settings_edits/3`),
  # which posts every setting. Over a version with other settings that would
  # undo the restore at the next Save.
  defp restore_reverts_settings?(%{assigns: %{settings_dirty?: true}} = socket, %{
         error: nil,
         restored: restored
       }) do
    %{record: record, field_definitions: definitions} = socket.assigns
    # Derived from the text as well, and no one's edit.
    computed = for %{field_type: :computed, name: name} <- definitions, do: name

    restored_settings(record, computed) != restored_settings(restored, computed)
  end

  defp restore_reverts_settings?(_socket, _preview), do: false

  # `restored` is a plan: the tags and related content a restored working copy
  # holds are in its `working_fields` only.
  defp restored_settings(record, computed) do
    {settings, _links, _passphrase} = settings_side(record)

    held =
      for {argument, _relationship} <- WorkingCopy.held_relationships(record.__struct__),
          do: Map.get(WorkingCopy.held_fields(record), to_string(argument))

    {Map.update(settings, :custom_fields, %{}, &Map.drop(&1 || %{}, computed)), held}
  end

  defp run_restore(%{assigns: previous} = socket, version_id) do
    result =
      restore_version(
        socket.assigns.kind,
        socket.assigns.record,
        version_id,
        socket.assigns.actor
      )

    socket = assign(socket, :restore_preview, nil)

    case result do
      {:ok, record} ->
        # Re-read rather than adopted: a restore can bring back a working
        # copy's held tags and related content (#1815), and the pickers show
        # those from what `fetch!/4` loads, not from the action's result.
        # What was left out is on that result alone.
        left_out = RestoreVersion.left_out(record)
        record = fetch!(socket.assigns.kind, record.id, socket.assigns.actor, record.org_id)

        socket
        |> assign_record(record)
        |> broadcast_saved()
        |> reset_editors()
        |> mark_saved()
        # Restore can be fired from inside the compare modal; the diff it was
        # showing describes a document that no longer exists.
        |> assign(:compare, nil)
        |> assign(:compare_pick, [])
        |> assign(:card_notice, nil)
        |> keep_settings_edits(previous.form, previous.settings_dirty?)
        |> put_flash(:info, restored_message(socket, left_out))

      # `:restore_version` carries the optimistic lock (#2532): a page changed
      # since this session loaded it is refused rather than restored onto a
      # copy the row no longer matches. `flag_conflict/2` also tells a page
      # moved to the trash meanwhile apart (#2332), with its own message; a
      # page still there gets a restore-specific one (#2618).
      {:error, error} ->
        if stale_conflict?(error),
          do: flag_conflict(socket, restore_conflict_message()),
          else: put_flash(socket, :error, restore_error_message(error))

      _ ->
        put_flash(socket, :error, gettext("Couldn't restore that version."))
    end
  end

  defp restored_message(_socket, []), do: gettext("Restored that version.")

  defp restored_message(socket, left_out) do
    ngettext(
      "Restored that version, without %{count} field's value: %{names}.",
      "Restored that version, without the values of %{count} fields: %{names}.",
      length(left_out),
      names: Enum.map_join(left_out, ", ", &left_out_label(socket, &1.field))
    )
  end

  defp left_out_label(_socket, "category_id"), do: gettext("Category")
  defp left_out_label(_socket, "featured_image_id"), do: gettext("Featured image")
  defp left_out_label(socket, name), do: custom_field_label(socket, name)

  # Whether this actor may restore a version of this record, or the message to
  # show instead. Mirrors what the action will do: the policy chain (`Ash.can?`)
  # and `Changes.EnforceFieldGrants`, which refuses `:restore_version` outright
  # to an effective editor with a field grant for this type.
  #
  # The handlers also refuse while a Save cascade runs: the parent's write
  # waits on it and would put the form back over the restored version. Only
  # here, not in `restore_refusal_for/2`: the Restore buttons stay offered.
  # Record cards with unsaved edits (#3254) are judged per version, once the
  # preview says what it would bring (`restore_cards_lost/2`).
  defp restore_refusal(%{assigns: %{cascade: %{}}}), do: {:refused, cascade_running_message()}

  defp restore_refusal(socket) do
    %{record: record, actor: actor} = socket.assigns
    restore_refusal_for(record, actor)
  end

  # The dirty cards the previewed restore would take away. A preview that only
  # carries an error restores nothing.
  defp restore_cards_lost(socket, %{error: nil, restored: restored}),
    do: dirty_cards_lost(socket, restored)

  defp restore_cards_lost(_socket, _preview), do: []

  # The preview and the compare modal would cover the strip, so they close; the
  # versions picked for the comparison stay picked.
  defp refuse_restore_for_cards(socket, lost) do
    socket
    |> assign(:restore_preview, nil)
    |> assign(:compare, nil)
    |> refuse_for_cards(:restore, lost)
  end

  # ── Replacing the form under record cards with unsaved edits ─────────────
  #
  # One rule for every site that puts other data in the form (#3770, #3771): a
  # card whose row the new data still has keeps its edits, so only a card whose
  # row would go stops it (`dirty_cards_lost/2`). The form is then held, and a
  # strip names the fields and offers to discard those edits (`CardNotice`).

  # The dirty cards `record`, adopted now, would take away.
  defp dirty_cards_lost(socket, record) do
    CardNotice.lost(
      mounted_dirty(socket),
      socket.assigns.field_definitions,
      WorkingCopy.view(record).custom_fields
    )
  end

  # Something the person asked for, refused before anything changed.
  defp refuse_for_cards(socket, reason, lost) do
    socket
    |> raise_card_notice(reason, lost)
    |> put_flash(:error, gettext("Save or discard the changes to the related records first."))
  end

  # Newer content arrived that this session cannot take in: the form and the
  # cards stay, and saving pauses until "Reload latest". With no card to name,
  # the conflict banner alone.
  defp hold_for_cards(socket, lost),
    do: socket |> raise_card_notice(:reload, lost) |> flag_conflict()

  defp raise_card_notice(socket, reason, cards),
    do:
      assign(
        socket,
        :card_notice,
        CardNotice.build(reason, cards, socket.assigns.field_definitions)
      )

  # The record after a write of this session's own. A move and Mark reviewed
  # do not take the lock and are re-read, and Unpublish folds in the working
  # copy on the row, so each can carry a peer's save this session had held
  # off, and with it the loss of a dirty card's row. A discard or publish of
  # the working copy can drop a row too, under a card edited again after the
  # cascade saved it.
  defp adopt_own_write(socket, record, adopted) do
    case dirty_cards_lost(socket, record) do
      [] -> socket |> assign_record(record) |> broadcast_saved() |> adopted.()
      lost -> socket |> broadcast_saved() |> hold_for_cards(lost)
    end
  end

  # For a write that does not take the lock (a move, Mark reviewed, a
  # transition): the row it leaves can carry a peer's save this session had not
  # taken in. What the browser then holds is as old as after a rebuild (#3877).
  # Dates on their own remount no text editor, and are only a peer's when the
  # lock moved too: publishing itself clears a proposed date.
  defp carry_peer_changes(socket, %{record: before} = previous) do
    record = socket.assigns.record

    cond do
      undated(content_side(before)) != undated(content_side(record)) ->
        carry_rich_text(socket, previous)

      before.lock_version != record.lock_version and content_side(before) != content_side(record) ->
        socket
        |> update(:form_version, &(&1 + 1))
        |> note_rebuilt(previous)
        |> rekey_dates(before)

      true ->
        rekey_dates(socket, before)
    end
  end

  defp undated({title, blocks, {settings, links, passphrase}}),
    do: {title, blocks, {Map.drop(settings, @schedule_fields), links, passphrase}}

  defp content_side(record) do
    view = WorkingCopy.view(record)
    {view.title, view.blocks, settings_side(record)}
  end

  # A running cascade is let go. The text its Save had taken is in this form
  # and nowhere else, so the form is held rather than rebuilt over it, and the
  # cards the cascade had not reached keep their edits.
  defp adopt_published(%{assigns: %{cascade: %{}}} = socket, _record, lost),
    do: socket |> assign(:cascade, nil) |> hold_for_cards(lost)

  defp adopt_published(socket, record, []) do
    socket
    |> assign_record(record)
    |> reset_editors()
    |> mark_saved()
    |> put_flash(
      :info,
      gettext("This was published. Your collaborative edits were saved with it.")
    )
  end

  defp adopt_published(socket, _record, lost), do: hold_for_cards(socket, lost)

  # A Save sent while saving is paused, with the reason it is. The record is
  # looked for again, so one trashed since is told apart (`flag_conflict/1`).
  defp refuse_conflicted_save(%{assigns: %{restored: true}} = socket) do
    put_flash(
      socket,
      :error,
      gettext("Reload to keep editing; saving is paused after a restore.")
    )
  end

  defp refuse_conflicted_save(socket), do: flag_conflict(socket)

  defp restore_refusal_for(record, actor) do
    org = record.org_id

    cond do
      not Ash.can?({record, :restore_version}, actor, tenant: org) ->
        {:refused, gettext("You can't restore versions of this content.")}

      restore_field_grant?(record, actor, org) ->
        {:refused,
         gettext("Restoring a version requires full field access for this content type.")}

      true ->
        :ok
    end
  end

  # Computed once per record change (not per render) for the Restore buttons:
  # `restore_refusal` is the refusal message, `can_restore?` its absence. The
  # buttons only reflect it; the `restore` / `confirm_restore` handlers still
  # call `restore_refusal/1` afresh, so a forged event is refused regardless.
  defp assign_restore_refusal(socket) do
    case restore_refusal_for(socket.assigns.record, socket.assigns.actor) do
      :ok ->
        socket |> assign(:can_restore?, true) |> assign(:restore_refusal, nil)

      {:refused, message} ->
        socket |> assign(:can_restore?, false) |> assign(:restore_refusal, message)
    end
  end

  defp restore_field_grant?(record, actor, org) do
    Scoping.effective_tier(actor, org) == :editor and
      Scoping.field_grant(actor, org, ContentTypes.grant_key(record)) != nil
  end

  # What the restore would do, as the same `RestoreVersion.plan/3` the action
  # runs, rendered with the compare modal's diff. A failing plan still yields a
  # preview, carrying the reason and no confirm.
  defp build_restore_preview(socket, version_id) do
    %{record: record, actor: actor} = socket.assigns
    opts = [actor: actor, tenant: record.org_id]
    plan = RestoreVersion.preview(record, version_id, opts)
    label = restore_version_label(socket.assigns.versions, version_id)

    cond do
      plan.errors == [] -> {:ok, restore_preview_of(socket, plan, version_id, label)}
      RestoreVersion.version_gone?(plan) -> :version_gone
      true -> {:ok, failed_restore_preview(plan, version_id, label)}
    end
  rescue
    error ->
      AccessHold.raise_unreadable(error)

      # A forbidden history read raises rather than previewing a partial one
      # (see `RestoreVersion`, "As the caller"); same logging as `build_compare/2`.
      Logger.error("restore preview failed: #{Exception.format(:error, error, __STACKTRACE__)}")

      :error
  end

  defp restore_preview_of(socket, plan, version_id, label) do
    %{record: record, actor: actor, field_definitions: definitions} = socket.assigns
    planned = struct(record, plan.values)

    diff =
      VersionDiff.between(
        VersionSnapshot.current(record),
        VersionSnapshot.current(planned),
        record.__struct__
      )

    %{
      version_id: version_id,
      label: label,
      # The record as the restore would leave it (`restore_cards_lost/2`).
      restored: planned,
      diff: diff,
      definitions: Map.new(definitions, &{&1.name, &1}),
      display: FieldDisplay.context(definitions, diff, actor, record.org_id),
      dropped: plan.dropped,
      left_out: plan.left_out,
      error: nil
    }
  end

  defp failed_restore_preview(plan, version_id, label) do
    %{
      version_id: version_id,
      label: label,
      restored: nil,
      diff: nil,
      definitions: %{},
      display: nil,
      dropped: [],
      left_out: [],
      error: restore_error_message(plan.errors)
    }
  end

  defp restore_version_label(versions, version_id) do
    case Enum.find(versions, &(&1.id == version_id)) do
      nil -> gettext("Selected version")
      version -> version_label(version)
    end
  end

  defp same_restore?(shown, fresh),
    do:
      Map.take(shown, [:diff, :dropped, :left_out]) ==
        Map.take(fresh, [:diff, :dropped, :left_out]) and is_nil(fresh.error)

  # Apply a picked media item to whatever the picker was opened for. Shared by
  # the "pick_image" handlers above and `route_picked_item/2` below (an
  # Unsplash import landing on the same target), so there is exactly one place
  # that knows how a pick reaches the form/blocks.
  # --- body image uploads (paste / drop into a rich-text block) --------------

  # `auto_upload: true` starts each file the moment the hook hands it over, and
  # this fires on every progress tick; the work happens once the bytes are all
  # here. The file goes through the same `Ingest` pipeline as the media
  # library's own uploads (sniff, size cap, metadata strip, store, derive),
  # under this session's actor and tenant, and the item it yields becomes an
  # image block right after the block it was dropped on. The read-only viewer
  # never sees a drop target, but an entry that reaches here anyway is refused.
  defp handle_body_image_progress(:body_images, %{done?: false}, socket),
    do: {:noreply, socket}

  defp handle_body_image_progress(:body_images, entry, socket) do
    if RoleExpiry.ended?(),
      do: hold_upload(:body_images, entry, socket),
      else:
        AccessHold.upload(socket, {:upload_done, :body_images, entry.ref}, fn ->
          take_body_image(entry, socket)
        end)
  end

  # No hook of `RoleExpiry` sees an upload's progress, but it sees a message:
  # it reaches `handle_info/2` once the person may stay.
  defp hold_upload(upload, entry, socket) do
    send(self(), {:upload_done, upload, entry.ref})
    {:noreply, socket}
  end

  defp take_body_image(entry, socket) do
    name = entry.client_name

    if socket.assigns.may_write? do
      after_id = socket.assigns.body_upload_anchors[name]

      result =
        AccessHold.consume_upload(socket, entry, fn path ->
          Ingest.store_file(path, name,
            actor: socket.assigns.actor,
            tenant: socket.assigns.current_org
          )
        end)

      case result do
        {:ok, item} ->
          block_id = Ash.UUID.generate()

          {:noreply,
           socket
           |> assign(:media, [media_row(item) | socket.assigns.media])
           |> insert_image_block(block_id, after_id, item)
           |> shift_anchors(name, after_id, block_id)}

        {:error, reason} ->
          {:noreply,
           socket
           |> drop_anchor(name)
           |> put_flash(
             :error,
             gettext("Couldn't upload %{name}: %{reason}",
               name: name,
               reason: ingest_failure_reason(reason)
             )
           )}
      end
    else
      {:noreply,
       socket
       |> cancel_upload(:body_images, entry.ref)
       |> drop_anchor(name)
       |> put_flash(:error, gettext("You don't have permission to add images here."))}
    end
  end

  # --- uploads from the image picker's dropzone --------------------------------

  # The same `Ingest` pipeline and gate as a body upload, but a finished file
  # is routed like an Unsplash import (`route_picked_item/2`): onto the field
  # or block the drawer was opened for, or into a gallery's selection. Only an
  # image is accepted — the client-side `accept` is a hint, not a check, and a
  # PDF renamed `.png` must not become a featured image — so the file is
  # sniffed before anything is stored.
  defp handle_picker_image_progress(:picker_images, %{done?: false}, socket),
    do: {:noreply, socket}

  defp handle_picker_image_progress(:picker_images, entry, socket) do
    if RoleExpiry.ended?(),
      do: hold_upload(:picker_images, entry, socket),
      else:
        AccessHold.upload(socket, {:upload_done, :picker_images, entry.ref}, fn ->
          take_picker_image(entry, socket)
        end)
  end

  defp take_picker_image(entry, socket) do
    name = entry.client_name

    if socket.assigns.may_write? do
      result =
        AccessHold.consume_upload(socket, entry, &ingest_picker_image(&1, name, socket))

      case result do
        {:ok, item} ->
          {:noreply,
           socket
           |> assign(:media, [media_row(item) | socket.assigns.media])
           |> route_uploaded_item(item)}

        {:error, reason} ->
          {:noreply,
           put_flash(
             socket,
             :error,
             gettext("Couldn't upload %{name}: %{reason}",
               name: name,
               reason: ingest_failure_reason(reason)
             )
           )}
      end
    else
      {:noreply,
       socket
       |> cancel_upload(:picker_images, entry.ref)
       |> put_flash(:error, gettext("You don't have permission to add images here."))}
    end
  end

  # The drawer was closed while the file travelled: it is in the library, but
  # there is nothing left to put it on.
  defp route_uploaded_item(%{assigns: %{picking: nil}} = socket, _item), do: socket
  defp route_uploaded_item(socket, item), do: route_picked_item(socket, item)

  defp ingest_picker_image(path, name, socket) do
    case KilnCMS.ImageProcessor.validate_upload(path) do
      {:ok, _image} ->
        Ingest.store_file(path, name,
          actor: socket.assigns.actor,
          tenant: socket.assigns.current_org
        )

      {:error, :too_many_pixels} ->
        {:error, :too_many_pixels}

      {:error, _reason} ->
        {:error, :unsupported_format}
    end
  end

  # Where the block for an uploaded file lands: after the block named in the
  # anchor event, or at the end of the list when the anchor is missing.
  defp anchor_id(id) when is_binary(id) and id != "", do: id
  defp anchor_id(_other), do: nil

  defp drop_anchor(socket, nil), do: socket

  defp drop_anchor(socket, name),
    do: update(socket, :body_upload_anchors, &Map.delete(&1, name))

  # The finished file's block becomes the anchor for the files that were
  # pasted with it, so a multi-file paste lands in the order it was pasted
  # rather than each new block pushing the earlier ones down.
  defp shift_anchors(socket, done_name, after_id, block_id) do
    anchors =
      socket.assigns.body_upload_anchors
      |> Map.delete(done_name)
      |> Map.new(fn
        {name, ^after_id} -> {name, block_id}
        other -> other
      end)

    assign(socket, :body_upload_anchors, anchors)
  end

  # The same shape `apply_pick(:new, ...)` builds for a library pick, plus the
  # item's alt text, positioned by the anchor the way the inline "+" does.
  defp insert_image_block(socket, block_id, after_id, item) do
    form =
      AshPhoenix.Form.add_form(socket.assigns.form, socket.assigns.form.name <> "[blocks]",
        params: %{
          "_union_type" => "image",
          "id" => block_id,
          "url" => item.url,
          "media_id" => item.id,
          "alt" => item.alt || ""
        }
      )
      |> position_new_block(after_id)

    socket = assign(socket, :form, form)
    broadcast_preview(socket)
    socket |> refresh_preview() |> mark_dirty()
  end

  # The uploads standing in for a block that does not exist yet, rendered in
  # the block list right after their anchor (`nil` — no anchor — is the end of
  # the list). An entry that failed the client-side checks stays here with its
  # error and a Dismiss, so the list says what happened to the file.
  defp pending_body_images(uploads, anchors, after_id) do
    Enum.filter(uploads.body_images.entries, &(anchors[&1.client_name] == after_id))
  end

  # The same vocabulary `KilnCMSWeb.MediaLive` uses for its own upload failures.
  defp ingest_failure_reason(:too_many_pixels), do: gettext("image dimensions are too large")
  defp ingest_failure_reason(:unsupported_format), do: gettext("unsupported file format")
  defp ingest_failure_reason(:too_large), do: gettext("file is too large for its type")
  defp ingest_failure_reason(:storage_failed), do: gettext("couldn't be stored")
  defp ingest_failure_reason(:create_failed), do: gettext("couldn't be saved")

  defp ingest_failure_reason({:site_storage, _reason}),
    do:
      gettext(
        "wasn't stored — this site's own object storage can't be used right now. An admin can check it under Integrations → Object storage."
      )

  defp ingest_failure_reason(_other), do: gettext("upload failed")

  defp upload_error_text(:too_large),
    do: gettext("too large (max %{mb} MB)", mb: div(Ingest.max_image_size(), 1_000_000))

  defp upload_error_text(:not_accepted), do: gettext("not an image type this editor accepts")

  defp upload_error_text(:too_many_files),
    do: gettext("too many files at once (max %{count})", count: @body_image_max_entries)

  defp upload_error_text(_other), do: gettext("upload failed")

  attr :entry, :map, required: true
  attr :errors, :list, required: true

  defp body_image_placeholder(assigns) do
    ~H"""
    <div
      id={"body-upload-#{@entry.ref}"}
      role="status"
      class={[
        "mt-3 rounded-lg border p-3 text-sm",
        (@errors == [] && "border-base-content/10 bg-base-100") || "border-error/40 bg-error/5"
      ]}
    >
      <div class="flex items-center gap-2">
        <.icon name="hero-photo" class="size-4 shrink-0 text-base-content/60" />
        <span class="min-w-0 truncate">
          <%= if @errors == [] do %>
            {gettext("Uploading %{name}… %{pct}%", name: @entry.client_name, pct: @entry.progress)}
          <% else %>
            {gettext("%{name} couldn't be uploaded: %{reason}",
              name: @entry.client_name,
              reason: Enum.map_join(@errors, ", ", &upload_error_text/1)
            )}
          <% end %>
        </span>
        <button
          type="button"
          phx-click="cancel_body_image"
          phx-value-ref={@entry.ref}
          class="ml-auto shrink-0 text-xs text-base-content/70 hover:text-base-content"
        >
          {if @errors == [], do: gettext("Cancel"), else: gettext("Dismiss")}
        </button>
      </div>
      <progress :if={@errors == []} value={@entry.progress} max="100" class="mt-2 h-1 w-full"></progress>
    </div>
    """
  end

  defp apply_pick(socket, :seo_image, _media_id, url), do: put_seo_image(socket, url)

  defp apply_pick(socket, {:field_media, name}, media_id, _url),
    do: put_field_media(socket, name, media_id)

  defp apply_pick(socket, {:item_media, at, sub}, media_id, _url),
    do: put_item_value(socket, at, sub, :media, media_id)

  # Not on a translation whose type shares the featured image (#1860).
  defp apply_pick(socket, :featured, media_id, _url) do
    if shared_locked?(socket, :featured_image_id) do
      socket
    else
      params =
        AshPhoenix.Form.params(socket.assigns.form) |> Map.put("featured_image_id", media_id)

      socket
      |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
      |> refresh_featured_media()
      |> mark_dirty(:settings)
    end
  end

  # A library pick carries the item's alt text, the same as a paste or upload
  # does through `insert_image_block/4` (#1782) — the editor wrote that
  # description once, in the library, and dropping it here made the publish
  # gate ask for it again.
  defp apply_pick(socket, :new, media_id, url) do
    form =
      AshPhoenix.Form.add_form(socket.assigns.form, socket.assigns.form.name <> "[blocks]",
        params: %{
          "_union_type" => "image",
          "id" => Ash.UUID.generate(),
          "url" => url,
          "media_id" => media_id,
          "alt" => library_alt(socket, media_id)
        }
      )

    socket = assign(socket, :form, form)
    broadcast_preview(socket)
    mark_dirty(socket)
  end

  # Not into a block whose image is shared across locales, on a translation
  # (#2270): the save would be refused, so the pick is not staged.
  defp apply_pick(socket, {:block, bid} = target, media_id, url) do
    if block_fields_locked?(socket, bid, [:media_id, :url]),
      do: socket,
      else: apply_block_pick(socket, target, media_id, url)
  end

  defp apply_block_pick(socket, {:block, bid}, media_id, url) do
    case block_index_by_id(socket.assigns.form, bid) do
      # The target block is gone (removed by a co-editor) — drop the pick.
      nil ->
        socket

      index ->
        # Rebuild the FULL block set from the live form (each block as an input
        # map keyed by its stable id), then merge the image into the target. A
        # pristine form's `params` carries no blocks at all, so a partial update
        # would drop every other block — this carries them all through, ids intact
        # (the same full-set pattern the inline preview + in-context editor use).
        blocks =
          socket.assigns.form
          |> full_blocks_input()
          |> List.update_at(index, &fill_picked_image(&1, socket, media_id, url))

        params =
          socket.assigns.form
          |> AshPhoenix.Form.params()
          |> Map.put("blocks", blocks)

        socket = revalidate(socket, params)
        broadcast_preview(socket)
        mark_dirty(socket)
    end
  end

  # The block's own alt wins: one the editor already typed is a per-placement
  # description and is never overwritten by the library's. Only a blank alt is
  # seeded from `MediaItem.alt`, the rule `insert_image_block/4` applies to a
  # paste or upload (#1782).
  defp fill_picked_image(block, socket, media_id, url) do
    block = Map.merge(block, %{"url" => url, "media_id" => media_id})

    if blank_alt?(block["alt"]),
      do: Map.put(block, "alt", library_alt(socket, media_id)),
      else: block
  end

  defp blank_alt?(alt), do: not is_binary(alt) or String.trim(alt) == ""

  # The picked item's library alt text, read server-side from the
  # actor-authorized `MediaItem` rather than trusted from the click payload —
  # the same reasoning as `pick_file`. An item the actor cannot read (or one
  # deleted since the grid rendered) contributes nothing, not an error.
  defp library_alt(_socket, media_id) when not is_binary(media_id), do: ""

  defp library_alt(socket, media_id) do
    case CMS.get_media_item(media_id,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, %{alt: alt}} when is_binary(alt) -> alt
      _ -> ""
    end
  end

  # Land a freshly-imported Unsplash `MediaItem` exactly where clicking it in
  # the library grid would have: the gallery's multi-select just appends to
  # `@picked` (same as `toggle_pick`) and leaves the drawer open for more
  # picks, while every single-select target goes through `apply_pick/4` and
  # then closes the picker, matching `pick_image`'s own behavior.
  # An import that finishes after its drawer closed — or after it was closed
  # and reopened, perhaps for another field or block — has nothing left to
  # land on (#2784): the item is in the library, and the editor says so
  # rather than putting it somewhere the author did not pick it for.
  defp route_imported_item(
         %{assigns: %{picker_session: session, picking: picking}} = socket,
         {session, picking},
         item
       )
       when not is_nil(picking),
       do: route_picked_item(socket, item)

  defp route_imported_item(socket, _target, _item),
    do: put_flash(socket, :info, gettext("The Unsplash photo was added to the media library."))

  defp route_picked_item(socket, item) do
    case socket.assigns.picking do
      {kind, _target} when kind in [:gallery, :field_gallery] ->
        assign(socket, :picked, socket.assigns.picked ++ [%{id: item.id, url: item.url}])

      picking ->
        socket |> apply_pick(picking, item.id, item.url) |> reset_picker()
    end
  end

  # Whether `name` is a gallery custom field on this record that this view may
  # change: a writer (`may_write?`), a definition the editor loaded, with
  # `multiple` set, and not a shared field locked on a translation (#1327) —
  # the disabled fieldset hides the controls, but a hidden control is not a
  # boundary.
  #
  # Any list field qualifies — a gallery or a list of references; the drawer
  # opens only for a gallery (`field_list_of?/3`).
  defp field_gallery_editable?(socket, name) do
    custom_field_editable?(
      socket,
      name,
      &match?(%{field_type: type, multiple: true} when type in [:media, :reference], &1)
    )
  end

  # Which slider a "Set a value" or "Clear" button belongs to (#3944):
  #
  #   * `{:item, address, sub}`: a sub-field of the flexible item at an `_id`
  #     address, nested or not;
  #   * `{:cell, group, index, sub}`: a sub-field of a group, in the row at
  #     `index`, or `nil` for a group that holds one object;
  #   * `{:field, name}`: a field of the record.
  #
  # A payload that names a cell badly is `:error`, never read as the top-level
  # field that happens to share the name.
  defp slider_target(%{"at" => at, "field" => sub}) when is_binary(at) and is_binary(sub),
    do: {:item, at, sub}

  defp slider_target(%{"at" => _at}), do: :error

  defp slider_target(%{"field" => group, "sub" => sub, "index" => index})
       when is_binary(group) and is_binary(sub) and is_binary(index) do
    case Integer.parse(index) do
      {index, ""} when index >= 0 -> {:cell, group, index, sub}
      _other -> :error
    end
  end

  defp slider_target(%{"index" => _index}), do: :error

  defp slider_target(%{"field" => group, "sub" => sub}) when is_binary(group) and is_binary(sub),
    do: {:cell, group, nil, sub}

  defp slider_target(%{"sub" => _sub}), do: :error
  defp slider_target(%{"field" => name}) when is_binary(name), do: {:field, name}
  defp slider_target(_params), do: :error

  # Every target is looked up in the live form and definitions now, behind the
  # same gate as any other edit of the field (`custom_field_editable?/3`, asked
  # of the top-level field that holds the cell). One that is not there, or is
  # no slider, changes nothing.
  defp put_slider(socket, target, op) do
    top_level? = match?({:field, _name}, target)

    put_cell(socket, target, fn definition, _now ->
      if top_level? and op == :clear and definition.required,
        do: :error,
        else: slider_value(definition, op)
    end)
  end

  defp put_hours(socket, target, op) do
    put_cell(socket, target, fn
      %{field_type: :business_hours}, now -> hours_value(now, op)
      _definition, _now -> :error
    end)
  end

  defp open_special_date(socket, places) do
    state = %{places: places, step: :form, results: nil, notice: nil}
    assign(socket, :special_date, state)
  end

  defp special_date_moved(socket, places) do
    notice = gettext("The locations changed while this was open. Check them and try again.")
    socket |> open_special_date(places) |> update(:special_date, &%{&1 | notice: notice})
  end

  defp put_custom_fields(socket, before, changed) do
    for {name, value} <- changed, value != before[name], reduce: socket do
      socket -> put_custom_field_param(socket, name, value)
    end
  end

  # The business hours this view may change, as the form holds them now. Every
  # field is looked at: one that can't be changed may still show or hide another.
  defp special_date_places(socket) do
    definitions = socket.assigns.field_definitions
    {values, places} = CustomFieldsPanel.hours_places(socket.assigns.form, definitions)
    editable? = &custom_field_editable?(socket, &1.field, fn _definition -> true end)
    {values, definitions, Enum.filter(places, editable?)}
  end

  # A Monday with no times is not copied: that would only clear the other days.
  defp hours_value(now, {:copy, to}) do
    days = if to == "weekdays", do: ~w(tue wed thu fri), else: BusinessHours.days() -- ["mon"]

    if BusinessHours.day_state(now, "mon") == :closed,
      do: :error,
      else: {:ok, BusinessHours.copy_day(now, "mon", days)}
  end

  defp hours_value(now, {:clear, day}) do
    if day in BusinessHours.days(),
      do: {:ok, BusinessHours.clear_day(now, day)},
      else: :error
  end

  # Text that says nothing new changes nothing, and leaves the draft clean.
  defp hours_value(now, {:paste, read, replace}) do
    case BusinessHours.Parser.fill(now, read, replace) do
      {^now, _kept} -> :error
      {value, _kept} when value == %{} -> :error
      {value, _kept} -> {:ok, value}
    end
  end

  defp hours_value(now, :add_special), do: BusinessHours.add_special(now)

  defp hours_value(now, {:remove_special, entry}) do
    case Integer.parse(entry) do
      {index, ""} -> BusinessHours.remove_special(now, index)
      _other -> :error
    end
  end

  defp hours_value(now, {:add_through, index}), do: BusinessHours.add_through(now, index)
  defp hours_value(now, {:remove_through, index}), do: BusinessHours.remove_through(now, index)

  # A special date holds one day's times, under keys with no day in them.
  defp hours_value(now, {op, {:special, index}, number}) do
    with %{} = entry <- now |> BusinessHours.special() |> Enum.at(index),
         {:ok, entry} <- change_break(entry, nil, op, number) do
      BusinessHours.update_special(now, index, fn _old -> entry end)
    else
      _no_such_entry -> :error
    end
  end

  defp hours_value(now, {op, day, number}) when op in [:add_break, :remove_break] do
    if day in BusinessHours.days(), do: change_break(now, day, op, number), else: :error
  end

  defp change_break(value, day, :add_break, number) do
    if BusinessHours.day_state(value, day) != :closed and
         length(BusinessHours.break_numbers(value, day)) == number - 1,
       do: {:ok, BusinessHours.add_break(value, day)},
       else: :error
  end

  defp change_break(value, day, :remove_break, number) do
    if number in BusinessHours.break_numbers(value, day),
      do: {:ok, BusinessHours.remove_break(value, day, number)},
      else: :error
  end

  # The button pressed is gone afterwards, so the caret goes to what took its place.
  defp change_through(socket, params, op, part) do
    target = slider_target(params)

    case hours_day(params) do
      {:special, index} ->
        socket
        |> put_hours(target, {op, index})
        |> focus_hours_part(target, "special-#{index}-#{part}")

      _no_entry ->
        socket
    end
  end

  # Whose break an event is about.
  defp hours_day(%{"entry" => entry}) when is_binary(entry) do
    case Integer.parse(entry) do
      {index, ""} when index >= 0 -> {:special, index}
      _other -> :error
    end
  end

  defp hours_day(%{"day" => day}) when is_binary(day), do: day
  defp hours_day(_params), do: :error

  # The caret in a business hours input, by the id it has on the page
  # (`InspectorComponents.group_cell_input/1`); an id that is not there does
  # nothing.
  defp focus_hours_part(socket, target, part) do
    field =
      case target do
        {:field, name} -> name
        {:cell, group, nil, sub} -> "#{group}-#{sub}"
        {:cell, group, index, sub} -> "#{group}-#{index}-#{sub}"
        {:item, address, sub} -> "#{FlexibleItems.dom_key(address)}-#{sub}"
        :error -> nil
      end

    if field,
      do: push_event(socket, "kiln:focus-field", %{field: "#{field}-#{part}"}),
      else: socket
  end

  # What `fun` answers for the field or cell `target` names, given its
  # definition and its value in the form now.
  defp put_cell(socket, {:field, name}, fun) do
    definition = Enum.find(socket.assigns.field_definitions, &(&1.name == name))

    with %{} <- definition,
         true <- custom_field_editable?(socket, name, &(&1 == definition)),
         {:ok, value} <- fun.(definition, GroupRows.posted(socket.assigns.form, name)) do
      put_custom_field_param(socket, name, value)
    else
      _unchanged -> socket
    end
  end

  defp put_cell(socket, {:cell, name, index, sub}, fun) do
    with true <- custom_field_editable?(socket, name, &(&1.field_type == :group)),
         %{} = definition <- Enum.find(socket.assigns.field_definitions, &(&1.name == name)),
         posted = GroupRows.posted(socket.assigns.form, name),
         {:ok, updated} <- GroupRows.update_cell(posted, definition, index, sub, fun) do
      put_custom_field_param(socket, name, updated)
    else
      _unchanged -> socket
    end
  end

  defp put_cell(socket, {:item, address, sub}, fun) do
    update_flexible_item(socket, address, fn items, definition, id ->
      FlexibleItems.update_value(items, definition, id, sub, fun)
    end)
  end

  defp put_cell(socket, :error, _fun), do: socket

  # What a slider's button stores: the field's minimum, or nothing. A cell is
  # cleared even when its sub-field is required, as its number box could be:
  # a blank row is dropped on save, and the save names what a filled one lacks.
  defp slider_value(%{field_type: type} = definition, op) when type in [:integer, :float] do
    with "slider" <- FieldWidgets.effective(definition),
         %{"min" => min} <- FieldConstraints.normalize(definition.validation) do
      {:ok, if(op == :set, do: min, else: "")}
    else
      _not_a_slider -> :error
    end
  end

  defp slider_value(_definition, _op), do: :error

  # The same gate for a single media field (#2054).
  defp field_media_editable?(socket, name) do
    custom_field_editable?(socket, name, &match?(%{field_type: :media, multiple: false}, &1))
  end

  # Set (or, with `""`, clear) a single media field and re-validate, as the
  # featured image does; `ApplyCustomFields` resolves the id to its snapshot.
  defp put_field_media(socket, name, media_id) do
    if field_media_editable?(socket, name),
      do: put_custom_field_param(socket, name, media_id),
      else: socket
  end

  # The same gate for any custom field whose definition passes `pred`. A
  # field the editor's write grant leaves out (`read_only_fields`, #2281)
  # renders disabled, and a forged event on it changes nothing either.
  defp custom_field_editable?(socket, name, pred) do
    socket.assigns.may_write? and
      Enum.any?(socket.assigns.field_definitions, &(&1.name == name and pred.(&1))) and
      name not in Map.get(socket.assigns, :read_only_fields, []) and
      not (socket.assigns[:localization] &&
             KilnCMSWeb.ContentEditor.Localization.locked?(
               socket.assigns.localization,
               {:custom, name}
             ))
  end

  defp polymorphic_field?(socket, name),
    do:
      Enum.any?(
        socket.assigns.field_definitions,
        &(&1.name == name and ReferenceValues.polymorphic?(&1))
      )

  defp field_list_of?(socket, name, type) do
    Enum.any?(
      socket.assigns.field_definitions,
      &match?(%{name: ^name, field_type: ^type, multiple: true}, &1)
    )
  end

  # Rewrite a gallery custom field's ids through `fun` and re-validate — the
  # same params-then-validate path `clear_featured` takes, so the form is the
  # only holder of the gallery's state. The leading `""` keeps an emptied
  # gallery present in the params (see `custom_field_input/1`).
  defp update_field_gallery(socket, name, fun) do
    if field_gallery_editable?(socket, name) do
      # Keys as the field's inputs post them: bare ids, or `"type:id"` tokens on
      # a reference field that allows several types (R2), so an item keeps its
      # type through a move or a remove.
      entries =
        socket.assigns.form
        |> custom_field_value(name)
        |> ReferenceValues.entries(polymorphic_field?(socket, name))

      ids = Enum.map(entries, &elem(&1, 0))

      # A list of references keeps each kept item whole, so its link values
      # (R3) move and stay with it; a new key is the bare id it was picked as.
      # A gallery posts ids only, as it always has.
      items =
        if field_list_of?(socket, name, :reference) do
          by_key = Map.new(entries)
          Enum.map(fun.(ids), &Map.get(by_key, &1, &1))
        else
          fun.(ids)
        end

      put_custom_field_param(socket, name, ["" | items])
    else
      socket
    end
  end

  # Rewrite a list field's items through `fun` — given the items as posted
  # (or stored) less the leading blank sentinel, and the definition — and
  # re-validate. A tag picker posts no other blank; a scalar list keeps an
  # item emptied in place, so its indexes match the rows on screen. Only a
  # field this view may change (`custom_field_editable?/3`), as for a gallery.
  # The leading `""` keeps an emptied field present in the params.
  defp update_list_items(socket, name, fun) do
    editable? =
      custom_field_editable?(
        socket,
        name,
        &match?(%{field_type: type, multiple: true} when type in @list_item_types, &1)
      )

    if editable? do
      definition = Enum.find(socket.assigns.field_definitions, &(&1.name == name))

      # As posted, not cleaned: the cleaned value has dropped a scalar list's
      # emptied item, so its indexes would not be the rows on screen. A
      # stored item that is no scalar (a snapshot left by a retype) has no row
      # on screen either (`InspectorComponents`' `list_items/1`).
      terms =
        socket.assigns.form
        |> GroupRows.posted(name)
        |> List.wrap()
        |> Enum.flat_map(fn
          item when is_binary(item) or is_number(item) -> [to_string(item)]
          _not_scalar -> []
        end)
        |> drop_sentinel()
        |> drop_unpicked(definition)

      put_custom_field_param(socket, name, ["" | fun.(terms, definition)])
    else
      socket
    end
  end

  defp drop_sentinel(["" | items]), do: items
  defp drop_sentinel(items), do: items

  # A list of people (#2681) posts its "Add a person" select after the rows,
  # blank until someone is picked; it is no row, so it has no index.
  defp drop_unpicked(items, %{field_type: :user}), do: Enum.reject(items, &(&1 == ""))
  defp drop_unpicked(items, _definition), do: items

  # A blank item, a repeat, or one past `max_items` adds nothing; a term
  # outside a fixed vocabulary is added, and the field's validation names it.
  # A repeat is judged as the list stores it (`same_item?/3`), and only where
  # the list drops repeats: numbers keep them.
  defp add_item(items, item, definition) do
    cond do
      item == "" ->
        items

      ScalarLists.distinct?(definition.field_type) and
          Enum.any?(items, &same_item?(definition, &1, item)) ->
        items

      is_integer(definition.max_items) and length(items) >= definition.max_items ->
        items

      true ->
        items ++ [item]
    end
  end

  # Whether two items are the same once each is coerced as the field stores
  # it — a date-time picked as `T10:00` is the stored `T10:00:00`, `#FFF` is
  # `#ffffff`. An item that does not coerce is compared as typed; saving
  # names it.
  defp same_item?(definition, a, b),
    do: a == b or stored_item(definition, a) == stored_item(definition, b)

  defp stored_item(definition, item) do
    case ApplyCustomFields.coerce_item(definition, item) do
      {:ok, value} -> {:ok, value}
      _error -> {:raw, item}
    end
  end

  defp reorder_items(terms, order, _definition) do
    indexes =
      Enum.flat_map(order, fn
        index when is_integer(index) ->
          [index]

        index when is_binary(index) ->
          case Integer.parse(index) do
            {index, ""} -> [index]
            _other -> []
          end

        _other ->
          []
      end)

    if Enum.sort(indexes) == Enum.to_list(0..(length(terms) - 1)//1),
      do: Enum.map(indexes, &Enum.at(terms, &1)),
      else: terms
  end

  # Rewrite a repeating group's rows through `fun` — given the rows as posted
  # (blank ones included) and the definition — and re-validate. Only a group
  # this view may change (`custom_field_editable?/3`), as for a gallery.
  defp update_group_rows(socket, name, fun) do
    editable? =
      custom_field_editable?(socket, name, &match?(%{field_type: :group, multiple: true}, &1))

    if editable? do
      definition = Enum.find(socket.assigns.field_definitions, &(&1.name == name))
      rows = socket.assigns.form |> GroupRows.posted(name) |> GroupRows.rows()
      put_custom_field_param(socket, name, fun.(rows, definition))
    else
      socket
    end
  end

  # The rows of `name` are about to change places. An open "Paste opening hours"
  # is named by its row's position, so it would stay behind with another
  # location's text and another location's times to replace.
  defp reset_hours_pastes(socket, name) do
    definition = Enum.find(socket.assigns.field_definitions, &(&1.name == name))
    reset_hours_pastes(definition, name, posted_rows(socket.assigns.form, name))
    socket
  end

  # A save drops the blank rows, and the ones after them move up. The form of a
  # new draft nobody has saved yet holds a title and no rows.
  defp reset_shifted_hours_pastes(socket, %{source: %AshPhoenix.Form{}} = previous) do
    for %{field_type: :group, name: name} = definition <- socket.assigns.field_definitions,
        rows = posted_rows(previous, name),
        length(rows) != length(posted_rows(socket.assigns.form, name)),
        do: reset_hours_pastes(definition, name, rows)
  end

  defp reset_shifted_hours_pastes(_socket, _new_draft), do: []

  defp posted_rows(form, name), do: form |> GroupRows.posted(name) |> GroupRows.rows()

  defp reset_hours_pastes(definition, name, rows) do
    for %{field_type: :group} <- [definition],
        %{field_type: :business_hours, name: sub} <- FieldDefinition.group_fields(definition),
        {_row, index} <- Enum.with_index(rows) do
      send_update(HoursPaste,
        id: HoursPaste.id("custom-field-#{name}-#{index}-#{sub}"),
        reset: true
      )
    end
  end

  defp update_group_rows(socket, name, index, fun) do
    case Integer.parse(index) do
      {index, ""} -> update_group_rows(socket, name, fn rows, _def -> fun.(rows, index) end)
      _other -> socket
    end
  end

  # Rewrite the flexible list at `address` through `fun` — given the items as
  # posted (blank cards included) and the definition that governs that list —
  # and re-validate. Only a flexible field this view may change
  # (`custom_field_editable?/3`, which carries the write grant of #2281), as
  # for a group. An address that names no list, or a `fun` that refuses
  # (`:error`: full, unknown type, not a permutation), changes nothing.
  defp update_flexible(socket, address, fun) do
    case rewrite_flexible(socket, address, fun) do
      {:ok, name, updated} -> put_custom_field_param(socket, name, updated)
      :error -> socket
    end
  end

  # What `update_flexible/3` would write, without writing it: `{:ok, field,
  # items}`, or `:error` for a field this view may not change, an address that
  # names no list, or a `fun` that refuses.
  defp rewrite_flexible(socket, address, fun) do
    {name, segments} = FlexibleItems.parse(address)

    editable? =
      custom_field_editable?(socket, name, &match?(%{field_type: :flexible}, &1))

    with true <- editable?,
         %{} = definition <- Enum.find(socket.assigns.field_definitions, &(&1.name == name)),
         items = FlexibleItems.posted(socket.assigns.form, name),
         {:ok, updated} <- FlexibleItems.update_list(items, definition, segments, fun) do
      {:ok, name, updated}
    else
      _unchanged -> :error
    end
  end

  # The same for one item: `address` ends in the item's `_id`, and `fun`
  # also gets that id.
  defp update_flexible_item(socket, address, fun) do
    case item_list_address(address) do
      {:ok, list_address, id} ->
        update_flexible(socket, list_address, fn items, def -> fun.(items, def, id) end)

      :error ->
        socket
    end
  end

  defp item_list_address(address) do
    {name, segments} = FlexibleItems.parse(address)

    case Enum.split(segments, -1) do
      {list_segments, [id]} when rem(length(list_segments), 2) == 0 ->
        {:ok, Enum.join([name | list_segments], "/"), id}

      _not_an_item ->
        :error
    end
  end

  # Set (or, with `""`, clear) the media or reference sub-field `sub` of the
  # item at `address`, through the same params-then-validate path. Resolved
  # against the live form: an item that has moved keeps its value, one that is
  # gone, a sub-field the item's type does not have or one of another type
  # changes nothing.
  defp put_item_value(socket, address, sub, type, value) do
    with {:ok, list_address, id} <- item_list_address(address),
         {:ok, name, updated} <-
           rewrite_flexible(socket, list_address, fn items, def ->
             FlexibleItems.put_value(items, def, id, sub, type, value)
           end) do
      put_custom_field_param(socket, name, updated)
    else
      _unchanged -> socket
    end
  end

  # Whether `put_item_value/5` would find that sub-field now: what opening a
  # drawer for it is gated on.
  defp item_value_editable?(socket, address, sub, type) do
    with {:ok, list_address, id} <- item_list_address(address),
         {:ok, _name, _items} <-
           rewrite_flexible(socket, list_address, fn items, def ->
             FlexibleItems.put_value(items, def, id, sub, type, "")
           end) do
      true
    else
      _no -> false
    end
  end

  # An autosave rebuilds the form from the saved record, and the save dropped
  # every blank row (`ApplyCustomFields`) — so a row added a moment ago, and
  # not typed into yet, would vanish. Each repeating group that posted a
  # blank row has its rows validated back onto the rebuilt form, which is
  # the same value the save just stored, plus the rows on screen. So is a
  # business hours field whose breaks or special dates the save dropped or put
  # in order (`CompositeParams.pending/2`).
  defp keep_blank_group_rows(socket, previous_form) do
    params = AshPhoenix.Form.params(previous_form)
    definitions = socket.assigns.field_definitions

    # A field two of these name is the same posted value in each.
    pending =
      params
      |> GroupRows.pending(definitions)
      |> Map.merge(FlexibleItems.pending(params, definitions))
      |> Map.merge(CompositeParams.pending(params, definitions))

    case pending do
      pending when map_size(pending) == 0 ->
        socket

      pending ->
        assign(
          socket,
          :form,
          AshPhoenix.Form.validate(socket.assigns.form, %{"custom_fields" => pending})
        )
    end
  end

  # A write that rebuilt the form from the record (`assign_record/2`) while a
  # live document's Settings edits were still unsaved (#2776): the edits go
  # back onto the new form and the flag stays set, so they stay on screen and
  # the next Save posts them. `title` and `blocks` are left out — they are the
  # text side (`dirty_scope/1`), the rebuilt form already holds them as saved,
  # and `Form.params/1` does not carry the rich-text bodies, so re-sending
  # `blocks` would blank them. The params were normalized by the `validate`
  # that put them on the old form, so they go straight back in.
  defp keep_settings_edits(socket, _previous_form, false), do: socket

  defp keep_settings_edits(socket, previous_form, true) do
    params = previous_form |> AshPhoenix.Form.params() |> Map.drop(["title", "blocks"])

    socket
    |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
    |> assign(:settings_dirty?, true)
    # The picked featured image's row is resolved from the form's value, which
    # the rebuild had reset to the record's.
    |> refresh_featured_media()
    |> refresh_preview()
  end

  defp put_custom_field_param(socket, name, value) do
    params = AshPhoenix.Form.params(socket.assigns.form)

    custom =
      case params["custom_fields"] do
        %{} = map -> map
        _other -> %{}
      end

    # A reference field allowing several types (R2) posts `"type:id"` keys;
    # the form gets them as the `%{"id", "type"}` a write needs.
    params =
      params
      |> Map.put("custom_fields", Map.put(custom, name, value))
      |> ReferenceValues.normalize(socket.assigns.field_definitions)

    socket = assign(socket, :form, AshPhoenix.Form.validate(socket.assigns.form, params))
    broadcast_preview(socket)
    mark_dirty(socket, :settings)
  end

  # A reference picker's edit (R9). A list of references is rewritten through
  # `update_field_gallery/3`, keeping its order; a single reference is set to
  # the picked id, or to `""` to clear it — which `ApplyCustomFields` stores as
  # no reference, as the old select's "None" did.
  defp apply_reference_edit(socket, op, @related_picker, arg), do: edit_related(socket, op, arg)

  defp apply_reference_edit(socket, op, name, arg) do
    if field_list_of?(socket, name, :reference),
      do: update_field_gallery(socket, name, &edit_reference_list(&1, op, arg)),
      else: edit_single_reference(socket, op, name, arg)
  end

  defp edit_reference_list(ids, :add, id), do: Enum.uniq(ids ++ [id])
  defp edit_reference_list(ids, :remove, id), do: List.delete(ids, id)
  defp edit_reference_list(ids, :move, {id, dir}), do: move_id(ids, id, dir)

  # A dragged order names the list's own ids; anything else in it is dropped,
  # and an id it leaves out keeps its place at the end, so a stale or partial
  # drag can reorder the list but never add to or shorten it.
  defp edit_reference_list(ids, :reorder, order) do
    kept = Enum.filter(Enum.uniq(order), &(&1 in ids))
    kept ++ (ids -- kept)
  end

  defp edit_reference_list(ids, _op, _arg), do: ids

  defp edit_single_reference(socket, op, name, arg) when op in [:put, :remove] do
    editable? =
      custom_field_editable?(
        socket,
        name,
        &match?(%{field_type: :reference, multiple: multiple} when multiple != true, &1)
      )

    if editable?,
      do: put_custom_field_param(socket, name, if(op == :put, do: arg, else: "")),
      else: refuse_reference(socket, name, name)
  end

  defp edit_single_reference(socket, _op, _name, _arg), do: socket

  # Nothing was written, so nothing would re-render the picker keyed `key` and
  # its dropdown would keep the refused option: it is told, and says why
  # (#4033). One that has left the page hears nothing.
  defp refuse_reference(socket, name, key) do
    readable_only? =
      not socket.assigns.may_write? or name in Map.get(socket.assigns, :read_only_fields, [])

    send_update(KilnCMSWeb.ContentEditor.ReferencePicker,
      id: "reference-picker-" <> key,
      refused: if(readable_only?, do: :forbidden, else: :locked)
    )

    socket
  end

  # Swap `id` with its neighbour; at either end it stays where it is.
  defp move_id(ids, id, dir) do
    case Enum.find_index(ids, &(&1 == id)) do
      nil ->
        ids

      index ->
        other = if dir == "up", do: index - 1, else: index + 1

        if other < 0 or other >= length(ids), do: ids, else: swap_at(ids, index, other)
    end
  end

  # The row shape `@media` carries (see the mount-time `select:` in `mount/3`),
  # built from a just-created `MediaItem` so an imported photo shows up in the
  # browse grid too if the picker stays open (gallery multi-select).
  defp media_row(item) do
    %{id: item.id, url: item.url, alt: item.alt, caption: item.caption, filename: item.filename}
  end

  defp move_parent(socket, parent_id) do
    %{kind: kind, record: record, actor: actor} = socket.assigns
    attrs = %{parent_id: if(parent_id == "", do: nil, else: parent_id)}

    case ContentTypes.move(kind, record, attrs, actor: actor, tenant: socket.assigns.current_org) do
      # Re-fetched, as Mark reviewed is: the action's result has no `health`
      # or `due_at`, and on a live document with a working copy it carries
      # the row's tags and related content rather than the held ones.
      # Told to the other open editors too (#3285), as a Save is: their
      # parent picker and version list are as stale as this tab's was.
      {:ok, moved} ->
        socket
        |> adopt_own_write(
          fetch!(kind, moved.id, actor, record.org_id),
          &carry_peer_changes(&1, socket.assigns)
        )
        |> put_flash(:info, gettext("Moved."))

      {:error, error} ->
        put_flash(socket, :error, move_error(error))
    end
  end

  # A refused move is worth its reason: "would nest deeper than 5 levels" and
  # "can't be one of this document's own children" are both things the editor
  # can act on, and both mean the tree moved under them since the options were
  # built (the picker offers only what the write accepts).
  defp move_error(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.map_join(" ", &"#{Map.get(&1, :message, "")}.")
    |> String.trim()
    |> case do
      "" -> gettext("Couldn't move that document.")
      message -> message
    end
  end

  # A restore can fail for a reason the editor can act on — blocks that no longer
  # pass a check a save would run — and collapsing
  # every failure into one flash left them with a dead end instead of a fix.
  defp restore_error_message(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.filter(&match?(%{field: field} when not is_nil(field), &1))
    |> Enum.map_join(" ", &"#{VersionDiffComponents.field_label(&1.field)} #{&1.message}.")
    |> case do
      "" -> gettext("Couldn't restore that version.")
      message -> message
    end
  end

  # Force rich-text blocks to remount (new element id) so TipTap reloads from the
  # replaced form rather than keeping its `phx-update="ignore"` content (#135).
  # Bump the editor generation (remounts rich-text hooks) and drop everything
  # derived from the content the author is walking away from.
  #
  # AI suggestions must go with it: every caller — a conflict reload, a
  # version restore, a publish or discard of the working copy, a peer's save
  # adopted by an idle session — replaces the form wholesale, and
  # `reload_conflict` also clears `:conflict`, which is what
  # `accept_suggestion/2` guards on. Left in
  # place, a proposal generated from the *discarded* content stays clickable
  # and would overwrite the record that was just reloaded.
  defp reset_editors(socket),
    do:
      socket
      |> update(:dates_version, &Map.new(&1, fn {field, version} -> {field, version + 1} end))
      |> assign(:rebuilt_from, nil)
      |> remount_editors()

  # `reset_editors/1` without the schedule inputs, for content this session
  # did not ask for: those follow their own dates (`rekey_dates/2`).
  defp remount_editors(socket) do
    socket
    |> update(:editor_version, &(&1 + 1))
    |> update(:form_version, &(&1 + 1))
    |> clear_seo_suggestions()
    |> close_assist()
    |> assign(:seo_links, nil)
    # Same rule for the intelligence panel: its tag suggestions are computed
    # against the content being discarded, and "Add" writes into the form that
    # is about to be replaced.
    |> assign(:intel_duplicates, nil)
    |> assign(:intel_tags, nil)
    |> assign(:intel_tags_unindexed, 0)
    # The Markdown view's text and placeholders were written from the blocks
    # being replaced; leave it rather than let its next keystroke undo the
    # restore.
    |> assign(:markdown_mode, nil)
  end

  defp clear_seo_suggestions(socket) do
    socket
    |> assign(:seo_drafts, nil)
    |> assign(:seo_dismissed, MapSet.new())
  end

  # Same reasoning as the SEO clear above, one step further: the remount gives
  # every rich-text block a new element id, so a suggestion left on screen would
  # target a hook that no longer exists — the Insert click would silently do
  # nothing.
  defp close_assist(socket) do
    socket
    |> cancel_assist()
    |> assign(:assist_block, nil)
    |> assign(:assist_result, nil)
    |> assign(:assist_instruction, nil)
  end

  # `assist_running?` is one flag for the whole view, so an abandoned run would
  # otherwise refuse every other block's Generate click for the length of the
  # timeout — 45s by default — with no message and a spinner the author never
  # started. Closing the panel means the result has nowhere to land, so drop
  # the task rather than wait it out.
  defp cancel_assist(%{assigns: %{assist_running?: true}} = socket),
    do: socket |> cancel_async(:assist) |> assign(:assist_running?, false)

  defp cancel_assist(socket), do: socket

  # ── Block-level editorial comments (#404): handle_event helpers ────────────

  defp resolve_comment_thread(socket, id, action) do
    case Enum.find(socket.assigns.comments, &(&1.id == id)) do
      nil ->
        {:noreply, socket}

      comment ->
        case apply(CMS, action, [
               comment,
               %{},
               [actor: socket.assigns.actor, tenant: socket.assigns.current_org]
             ]) do
          {:ok, _} ->
            {:noreply, reload_comments(socket)}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Couldn't update that comment thread."))}
        end
    end
  end

  defp reload_comments(socket) do
    comments =
      load_comments(
        socket.assigns.kind,
        socket.assigns.record.id,
        socket.assigns.actor,
        socket.assigns.current_org
      )

    assign(socket, :comments, comments)
  end

  # ── Mentions in the composer (#801) ─────────────────────────────────────────

  # Suggestions for the `@…` the cursor is *in*, or none.
  #
  # Keyed on the trailing partial handle rather than every `@` in the body:
  # re-opening a dropdown over a mention the author finished three sentences
  # ago would fight the person typing. `Mentions.suggest/3` owns which handle
  # is offered, so what the dropdown inserts is always something
  # `Mentions.resolve/2` will resolve.
  defp suggest_mentions(socket, body) do
    case partial_handle(body) do
      nil ->
        assign(socket, :mention_suggestions, [])

      query ->
        suggestions =
          query
          |> Mentions.suggest(socket.assigns.mention_roster)
          |> Enum.map(&%{name: user_label(&1.user), handle: &1.handle, ambiguous?: &1.ambiguous?})

        assign(socket, :mention_suggestions, suggestions)
    end
  end

  # The handle being typed at the very end of the body, if any. Requires the
  # `@` to start a word (so an email address doesn't open a dropdown) and
  # allows it to be the last character, because that is when the author most
  # wants to be shown the roster.
  defp partial_handle(body) when is_binary(body) do
    case Regex.run(~r/(?<![\w@])@([\p{L}\p{N}._-]*)$/u, body, capture: :all_but_first) do
      [query] -> query
      nil -> nil
    end
  end

  defp partial_handle(_body), do: nil

  # Replace the trailing partial handle with the chosen one, and leave a space
  # so the author keeps typing prose rather than extending the mention.
  defp complete_mention(body, handle) when is_binary(body),
    do: String.replace(body, ~r/(?<![\w@])@[\p{L}\p{N}._-]*$/u, "@#{handle} ")

  defp complete_mention(_body, handle), do: "@#{handle} "

  # ── The unresolved-discussion filter ────────────────────────────────────────

  # `nil` rather than `:all` for "no filter": it is also the `data-thread-filter`
  # attribute's value, and a nil attribute is simply absent, which is what the
  # CSS rule keys on.
  defp thread_filter_param("unresolved"), do: :unresolved
  defp thread_filter_param(_none), do: nil

  # Blocks with an open discussion, counted off the comments already in memory
  # — one row per unresolved thread root, which is what the chip announces.
  defp unresolved_block_count(comments) do
    comments
    |> Enum.count(&(is_nil(&1.thread_id) and is_nil(&1.resolved_at)))
  end

  # ── The comment → task bridge ───────────────────────────────────────────────

  defp put_block_task_draft(socket, key, value) do
    assign(socket, :block_task_draft, Map.put(socket.assigns.block_task_draft || %{}, key, value))
  end

  # What the drawer's task form opens with. The note is the root comment's own
  # words — that is what the task is *about* — truncated to the column's limit
  # so a long thread doesn't fail the write on a length constraint the author
  # never saw.
  defp seed_block_task(socket, block_id) do
    root =
      socket.assigns.comments
      |> Enum.filter(&(&1.block_id == block_id))
      |> Enum.find(&is_nil(&1.thread_id))

    %{
      "assignee_id" => seeded_assignee(socket, root),
      "due_on" => Date.to_iso8601(Date.add(Date.utc_today(), 7)),
      "note" => seeded_note(root),
      "auto_complete" => ""
    }
  end

  # The first person the root comment unambiguously mentions. `resolve/2` is
  # the same call `NotifyComment` makes, against the same roster
  # (`Notifications.mention_roster/2`), so whoever was emailed about the
  # comment is whoever the task is offered to — and an ambiguous `@alice`
  # seeds nobody here for the same reason it notifies nobody there.
  #
  # Only editors can hold a task (`AssigneeIsEditor`), so a mention of a viewer
  # is dropped at the seed rather than offered and rejected on submit.
  defp seeded_assignee(_socket, nil), do: ""

  defp seeded_assignee(socket, %{body: body}) do
    assignable = MapSet.new(socket.assigns.assignable_users, fn {_label, id} -> id end)

    body
    |> Mentions.resolve(socket.assigns.mention_roster)
    |> Enum.map(& &1.id)
    |> Enum.find("", &MapSet.member?(assignable, &1))
  end

  defp seeded_note(nil), do: ""

  defp seeded_note(%{body: body}) when is_binary(body),
    do: String.slice(body, 0, KilnCMS.Limits.paragraph())

  defp seeded_note(_root), do: ""

  # The open tasks on this document that no block has claimed. Anchored ones
  # are deliberately absent: moving a task off the block it already names would
  # empty that block's pin, which is not what "link existing" sounds like.
  defp linkable_tasks(tasks) do
    tasks
    |> Enum.filter(&is_nil(&1.block_id))
    |> Enum.map(&{task_link_label(&1), &1.id})
  end

  defp task_link_label(%{note: note} = task) when is_binary(note) and note != "",
    do: "#{task_assignee_label(task)} — #{String.slice(note, 0, 40)}"

  defp task_link_label(task), do: task_assignee_label(task)

  defp task_assignee_label(%{assignee: %{name: name}}) when is_binary(name) and name != "",
    do: name

  defp task_assignee_label(%{assignee: %{email: email}}) when not is_nil(email),
    do: to_string(email)

  defp task_assignee_label(_task), do: gettext("Unassigned")

  # Blocks that no longer exist in the document but still carry a thread or a
  # task, oldest discussion first.
  #
  # Deleting a block cascades nothing — the anchor is soft (`Task`'s moduledoc
  # says why) — so without this the thread would simply stop being rendered:
  # still in the database, still counted by every org-wide read, invisible to
  # the one person who could act on it. Rendering them under the block tree is
  # what makes "kept" mean something.
  #
  # Read off the form rather than the saved record, so a block deleted in this
  # session shows up here before the save lands.
  defp orphan_block_ids(form, comments, tasks) do
    present =
      form
      |> AshPhoenix.Form.value(:blocks)
      |> List.wrap()
      |> Enum.map(&block_form_id/1)
      |> MapSet.new()

    (Enum.map(comments, & &1.block_id) ++ Enum.map(tasks, & &1.block_id))
    |> Enum.reject(&(is_nil(&1) or MapSet.member?(present, &1)))
    |> Enum.uniq()
  end

  # Batch-loads `:author` on the whole list in one query rather than once per
  # comment at render time (the component reads it back off the struct — no
  # per-row load in the template). The comment list itself is still
  # policy-checked normally.
  defp load_comments(kind, record_id, actor, org) do
    to_string(kind)
    |> CMS.list_comments_for!(record_id, actor: actor, tenant: org)
    # authorize?: false — the `:author` load only: `User`'s read policy is
    # self-only (`id == actor(:id)`), so showing who wrote a comment —
    # ordinary display data, not sensitive — would otherwise fail to load for
    # every author but the viewer themselves.
    |> Ash.load!(:author, authorize?: false, tenant: org)
  end

  # ── Editorial tasks (#501): handle_event helpers ────────────────────────────

  # Pre-flight policy checks for the composer and the task forms, asked of the
  # same create actions the handlers call (`Ash.can?/3` through the code
  # interface), so what is offered is what the write accepts.
  defp can_discuss?(:comment, kind, record, actor, org) do
    CMS.can_add_comment?(actor, %{content_type: to_string(kind), content_id: record.id},
      tenant: org
    )
  end

  defp can_discuss?(:task, kind, record, actor, org) do
    CMS.can_assign_task?(actor, %{content_type: to_string(kind), content_id: record.id},
      tenant: org
    )
  end

  # Open tasks only, filtered in SQL rather than in memory — the same one query
  # feeds the settings panel's task list and every block's discussion pin, so
  # the per-block counts cost nothing beyond this read no matter how many
  # blocks the document has.
  # The task list itself is policy-checked.
  defp load_tasks(kind, record_id, actor, org) do
    to_string(kind)
    |> CMS.list_open_tasks_for!(record_id, actor: actor, tenant: org)
    # authorize?: false — the `:assignee` load only, as for the comment author
    # load: `User`'s read policy is self-only, and the name is display data.
    |> Ash.load!(:assignee, authorize?: false, tenant: org)
  end

  defp reload_tasks(socket) do
    tasks =
      load_tasks(
        socket.assigns.kind,
        socket.assigns.record.id,
        socket.assigns.actor,
        socket.assigns.current_org
      )

    assign(socket, :tasks, tasks)
  end

  defp put_task_draft(socket, key, value),
    do: assign(socket, :task_draft, Map.put(socket.assigns.task_draft, key, value))

  # ── Content releases (#500 / #836) ──────────────────────────────────────────

  # A record sits in at most one unshipped release (the partial unique index on
  # `release_items`), so this is a single row or nothing. The pickable list is
  # the editable releases; adding is refused server-side for a type outside the
  # editor's scope, which is what actually enforces it — the picker just doesn't
  # need to know.
  defp assign_release_state(socket, kind, record_id, actor, org) do
    item =
      to_string(kind)
      |> CMS.list_pending_release_items_for_content!(record_id, actor: actor, tenant: org)
      |> List.first()

    socket
    |> assign(:release_item, item)
    |> assign(:release_of_item, release_of(item, actor, org))
    |> assign(:releases, CMS.list_editable_releases!(actor: actor, tenant: org))
    |> assign(:release_draft, %{})
  end

  defp reload_release_state(socket) do
    assign_release_state(
      socket,
      socket.assigns.kind,
      socket.assigns.record.id,
      socket.assigns.actor,
      socket.assigns.current_org
    )
  end

  defp release_of(nil, _actor, _org), do: nil

  defp release_of(item, actor, org) do
    case CMS.get_release(item.release_id, actor: actor, tenant: org) do
      {:ok, release} -> release
      _ -> nil
    end
  end

  defp put_release_draft(socket, key, value),
    do: assign(socket, :release_draft, Map.put(socket.assigns.release_draft, key, value))

  # The select renders the first release preselected, but a browser that never
  # fires `change` (the editor accepts the default) leaves the draft empty — so
  # the button falls back to what the select is actually showing.
  defp default_release_id(socket) do
    case socket.assigns.releases do
      [%{id: id} | _] -> id
      _ -> nil
    end
  end

  defp release_action("unpublish"), do: :unpublish
  defp release_action(_publish), do: :publish

  # The reason is worth surfacing here — "already in another open release",
  # "outside your content-type scope" and "release is full" are all things the
  # editor can act on, and a generic failure would send them hunting.
  #
  # Read off the error STRUCTS rather than `Exception.message/1`: Ash renders a
  # multi-line breakdown with breadcrumbs and a stacktrace, so splitting that on
  # newlines puts `:gen_server.handle_msg/3` in the flash.
  defp release_error_message(%{errors: errors}) when is_list(errors) do
    errors
    |> Enum.map(&leaf_message/1)
    |> Enum.find(&(is_binary(&1) and &1 != ""))
    |> case do
      nil -> generic_release_error()
      reason -> gettext("Couldn't add it to that release: %{reason}", reason: reason)
    end
  end

  defp release_error_message(_error), do: generic_release_error()

  defp leaf_message(%ReleaseFull{} = error), do: Exception.message(error)
  defp leaf_message(%{message: message}) when is_binary(message), do: message
  defp leaf_message(_error), do: nil

  defp generic_release_error, do: gettext("Couldn't add it to that release.")

  defp close_comment_panel(socket) do
    socket
    |> assign(:comment_block, nil)
    |> assign(:comment_draft, nil)
    # Suggestions belong to the draft that is being discarded — leaving them
    # assigned would reopen the dropdown over the next block's empty composer.
    |> assign(:mention_suggestions, [])
  end

  defp run_workflow(socket, action)
       when action in ~w(submit return publish unpublish archive unarchive) do
    # A transition takes the record as SAVED with it. Edits a draft still holds
    # behind the autosave debounce — including the body a rich-text block just
    # flushed on the button's mousedown — are saved first, so Publish publishes
    # what is on the screen; a non-draft cannot autosave, so its unsaved edits
    # stop the transition instead of being marked saved and thrown away.
    case settle_before_workflow(socket) do
      {:ok, socket} -> transition(socket, action)
      {:error, socket} -> socket
    end
  end

  # "Publish changes" (docs/working-copy.md): flush the text still waiting for
  # the debounce first, so what goes live is what is on screen, then hand the
  # working copy over. Re-fetched rather than adopting the action's result, as
  # `mark_reviewed` does: `health`/`due_at` are calculations the result does
  # not carry.
  # Settings edited but not saved would be left behind by a publish that ships
  # the saved copy — so they are saved first, by the person, on purpose.
  defp run_workflow(%{assigns: %{settings_dirty?: true}} = socket, "publish_changes") do
    put_flash(socket, :error, gettext("Save draft first, then publish your changes."))
  end

  defp run_workflow(socket, "publish_changes") do
    params =
      socket.assigns.form
      |> AshPhoenix.Form.params()
      |> inject_children(socket.assigns.block_children)
      |> inject_rich_bodies(socket.assigns.rich_bodies)

    case flush_working_copy(socket, params) do
      {:ok, socket} -> publish_or_ask(socket)
      {:error, socket} -> socket
    end
  end

  # "Discard the changes": the published text is back, and every rich-text
  # block remounts onto it (`live_transition/3`). Unsaved Settings go with the
  # rest: discarding is deliberate, and the rebuilt form clears the flag.
  #
  # The timer is cancelled so it cannot write the text being discarded. A
  # refused discard (#3285) leaves that text `:pending`, so it gets its timer
  # back (`resume_autosave/1`) rather than waiting for the next keystroke; a
  # discard that landed marked the session saved, and nothing is re-armed.
  defp run_workflow(socket, "discard_changes") do
    socket
    |> cancel_autosave_timer()
    |> live_transition(
      "discard_changes",
      gettext("Discarded the changes — the published text is back.")
    )
    |> resume_autosave()
  end

  defp run_workflow(socket, _action), do: socket

  # The lost-update guard (#1815): publish straight away when nothing on the
  # live page moved under the draft, else ask which version to keep.
  defp publish_or_ask(socket) do
    case WorkingCopy.reconcile(socket.assigns.record).conflicts do
      [] ->
        publish_changes(socket, %{})

      keys ->
        socket
        |> assign(:publish_conflicts, keys)
        |> assign(:custom_conflict_detail, custom_conflict_detail(socket, keys))
        |> assign(:conflict_choices, %{})
    end
  end

  # "Publish changes" with the lost-update guard's decisions (#1815). Through
  # a form on the row, the way Save writes, because the decisions are an
  # argument the shared `transition/4` dispatch does not carry.
  #
  # The unsaved-Settings refusal is repeated here, not only at the button
  # (`run_workflow/2`): the lost-update panel's Publish (`conflict_publish`)
  # and the severity question's answer (`publish_asked/2`) reach this too, and
  # the publish rebuilds the form, so the edits would go without a word.
  defp publish_changes(%{assigns: %{settings_dirty?: true}} = socket, _resolve),
    do: put_flash(socket, :error, gettext("Save draft first, then publish your changes."))

  defp publish_changes(socket, resolve) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    # The marker makes the action itself the judge of whether a safety field
    # changed: it refuses a publish that touches one without a severity, and
    # the editor answers by asking (`severity_asked/3`).
    form =
      AshPhoenix.Form.for_update(record, :publish_changes,
        actor: actor,
        tenant: record.org_id,
        context: %{require_change_severity: true, require_change_note: true}
      )

    params =
      %{"resolve" => resolve}
      |> Map.merge(severity_params(socket))
      |> Map.merge(change_note_params(socket))

    result =
      EditorTelemetry.span(:workflow, %{kind: kind, action: "publish_changes"}, fn ->
        AshPhoenix.Form.submit(form, params: params)
      end)

    case result do
      {:ok, updated} ->
        socket
        |> close_conflicts()
        |> close_severity()
        |> clear_change_note()
        |> adopt_own_write(
          fetch!(kind, updated.id, actor, record.org_id),
          &(&1 |> mark_saved() |> reset_editors())
        )
        |> put_flash(:info, gettext("Published your changes."))

      {:error, form} ->
        raise_unreadable(form)

        cond do
          stale_conflict?(form) ->
            flag_conflict(socket)

          change_note_missing?(form) ->
            socket |> close_conflicts() |> change_note_asked()

          severity_missing?(form.source.errors) ->
            socket |> close_conflicts() |> severity_asked("publish_changes", resolve)

          true ->
            socket
            |> close_severity()
            |> put_flash(:error, live_transition_error(form.source.errors))
        end
    end
  end

  # ── Change note ─────────────────────────────────────────────────────────────

  # The note typed next to Save, carried by the save's own params (it is named
  # outside the editor form's, so a keystroke there never touches the record).
  defp take_change_note(socket, %{"_kiln_change_note" => note}) when is_binary(note),
    do: assign(socket, :change_note, note)

  defp take_change_note(socket, _params), do: socket

  defp change_note_params(socket) do
    case ChangeNotes.normalize(socket.assigns[:change_note]) do
      nil -> %{}
      note -> %{"change_note" => note}
    end
  end

  # Whether a refused write was refused for a missing change note. Either
  # form shape (the editor's `to_form` wrapper or a bare AshPhoenix form) goes
  # through `changeset_errors/1`; an error class nests its errors.
  defp change_note_missing?(form), do: form |> changeset_errors() |> Enum.any?(&note_error?/1)

  defp note_error?(%{field: :change_note}), do: true
  defp note_error?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &note_error?/1)
  defp note_error?(_other), do: false

  defp change_note_asked(socket) do
    socket
    |> assign(:change_note_error?, true)
    |> put_flash(:error, gettext("Say why you made this change, then save again."))
  end

  defp clear_change_note(socket),
    do: assign(socket, change_note: "", change_note_error?: false)

  # ── Change severity ─────────────────────────────────────────────────────────

  defp severity_params(%{assigns: %{severity_choice: nil}}), do: %{}
  defp severity_params(%{assigns: %{severity_choice: choice}}), do: %{"change_severity" => choice}

  defp severity_missing?(errors) do
    errors
    |> List.wrap()
    |> Enum.any?(fn error -> Map.get(error, :field) == :change_severity end)
  end

  # Opens the question for the publish that was refused. A choice already made
  # (the publish was refused for it all the same) is kept and flagged, so the
  # editor sees why nothing happened.
  defp severity_asked(socket, action, resolve) do
    socket
    |> assign(:severity_ask, %{action: action, resolve: resolve})
    |> assign(:severity_error?, socket.assigns.severity_ask != nil)
  end

  # The publish the question was holding, re-run with the answer: what is on
  # screen is flushed first, as the button's own click would.
  defp publish_asked(socket, %{action: "publish_changes", resolve: resolve}) do
    params =
      socket.assigns.form
      |> AshPhoenix.Form.params()
      |> inject_children(socket.assigns.block_children)
      |> inject_rich_bodies(socket.assigns.rich_bodies)

    case flush_working_copy(socket, params) do
      {:ok, socket} -> publish_changes(socket, resolve)
      {:error, socket} -> socket
    end
  end

  defp publish_asked(socket, %{action: "publish"}) do
    case settle_before_workflow(socket) do
      {:ok, socket} -> transition(socket, "publish")
      {:error, socket} -> socket
    end
  end

  defp close_severity(socket) do
    socket
    |> assign(:severity_ask, nil)
    |> assign(:severity_choice, nil)
    |> assign(:severity_error?, false)
  end

  # The per-key detail under the whole-map "Custom fields" row (#2294), for a
  # draft-versus-live conflict. Computed fields are the system's, not the
  # editor's edits, so they are left out; `nil` when nothing is left, so the
  # panel never draws an empty detail. Values are shown as stored (never
  # through `MaskPrivateFields`: a masked side would read as a false change);
  # media / reference labels resolve as the signed-in reader.
  defp custom_conflict_detail(socket, keys) do
    with true <- "custom_fields" in keys,
         %{record: record, actor: actor, field_definitions: definitions} <- socket.assigns,
         entries when entries != [] <-
           record
           |> WorkingCopy.custom_field_changes()
           |> Enum.reject(fn entry ->
             entry.key in Map.get(socket.assigns, :hidden_fields, []) or
               Enum.any?(definitions, &(&1.name == entry.key and &1.field_type == :computed))
           end) do
      diff = %VersionDiff{
        fields: [%VersionDiff.Field{name: :custom_fields, status: :changed, entries: entries}]
      }

      %{
        entries: entries,
        definitions: Map.new(definitions, &{&1.name, &1}),
        display: FieldDisplay.context(definitions, diff, actor, record.org_id)
      }
    else
      _none -> nil
    end
  end

  defp close_conflicts(socket) do
    socket
    |> assign(:publish_conflicts, nil)
    |> assign(:custom_conflict_detail, nil)
    |> assign(:conflict_choices, %{})
  end

  @doc false
  # The label of a held key in the conflict panel, in the reader's language:
  # an attribute through the history panel's own labels, the text and the
  # links by name. Never an atom built from the key.
  def held_key_label(resource, key) do
    case key do
      "title" -> VersionDiffComponents.field_label(:title)
      "blocks" -> gettext("Body")
      "tag_ids" -> gettext("Tags")
      _other -> held_field_label(resource, key)
    end
  end

  defp held_field_label(resource, key) do
    cond do
      attribute = WorkingCopy.attribute_for(resource, key) ->
        VersionDiffComponents.field_label(attribute)

      WorkingCopy.relationship_for(resource, key) ->
        gettext("Related content")

      true ->
        key
    end
  end

  # The record as settled (a flush reloads it), so the destroy sees the lock
  # version the last save left behind.
  defp move_to_trash(socket) do
    %{kind: kind, record: record, actor: actor} = socket.assigns
    socket = cancel_autosave_timer(socket)

    case ContentTrash.trash(kind, record, actor, record.org_id) do
      :ok ->
        socket
        # Our own `{:content_lifecycle, :trashed, _}` echo is ignored by a
        # gone session (#2529), so it can't swap this flash for the banner's.
        |> assign(:gone, true)
        |> put_flash(:info, ContentTrash.moved(record))
        |> push_navigate(to: ~p"/editor")

      {:error, error} ->
        # Someone trashed it first (#2332): `:destroy` refuses a row that is
        # already in the trash, and what was asked for is done.
        if gone_after_stale?(socket, error) do
          socket
          |> put_flash(
            :info,
            gettext("Someone else already moved this to the trash or deleted it.")
          )
          |> push_navigate(to: ~p"/editor")
        else
          put_flash(
            socket,
            :error,
            KilnCMSWeb.WorkflowMessages.error("trash", error, refusal_context(socket))
          )
        end
    end
  end

  # A write refused as stale because the record is no longer there (#2332):
  # moved to the trash or purged by someone else since this session loaded it.
  defp gone_after_stale?(socket, error), do: stale_conflict?(error) and gone?(socket)

  defp mark_reviewed(socket) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    case ContentTypes.transition(kind, "mark_reviewed", record,
           actor: actor,
           tenant: record.org_id
         ) do
      {:ok, _updated} ->
        # Re-fetched rather than assigning the action's own result: `health`
        # and `due_at` are calculations, so the returned record carries them
        # as `%Ash.NotLoaded{}` — which is truthy, so the pill would render
        # from a value that is not there. The other open editors hear of it
        # (#3285), so their health pill and version list refresh too.
        socket
        |> adopt_own_write(
          fetch!(kind, record.id, actor, record.org_id),
          &carry_peer_changes(&1, socket.assigns)
        )
        |> put_flash(:info, gettext("Marked reviewed — the freshness clock is reset."))

      {:error, error} ->
        mark_reviewed_refused(socket, error)
    end
  end

  defp mark_reviewed_refused(socket, error) do
    if gone_after_stale?(socket, error),
      do: flag_gone(socket),
      else:
        put_flash(
          socket,
          :error,
          KilnCMSWeb.WorkflowMessages.error("mark_reviewed", error, refusal_context(socket))
        )
  end

  # Who was refused, where, on what — for `KilnCMSWeb.WorkflowMessages`, which
  # decides the sentence from the actor's tier and scope on the record's org.
  defp refusal_context(socket) do
    %{actor: actor, record: record} = socket.assigns
    [actor: actor, org: record.org_id, resource: record]
  end

  # Trash takes the record as saved, so pending text goes first; a failure
  # stops it.
  defp settle_then_trash(socket) do
    case settle_before_workflow(socket) do
      {:ok, socket} -> move_to_trash(socket)
      {:error, socket} -> socket
    end
  end

  defp save_params(socket, params) do
    {params, socket} = leave_out_hidden(params, socket)

    if socket.assigns.record.state == :published,
      do: save_live(socket, params),
      else: save_draft(socket, params)
  end

  # ── Record cards: save them first (#2283, I3) ──────────────────────────
  #
  # Each card with unsaved edits is its own record with its own Save. A parent
  # Save (or a workflow step, Move to trash, the severity question's Publish
  # or the lost-update panel's Publish — #3256) saves those first, one at a
  # time in the order they are on screen, and only writes the parent when
  # every one succeeded. No shared transaction: each card is its own commit,
  # so a stop partway leaves consistent data (cards saved, parent not), never
  # a corrupt pair. Children go first because the parent's save reads each target as the
  # writer. The parent's unsaved edits stay in the form on a failure.

  @cascade_timeout :timer.seconds(20)

  # A second Save while a cascade runs (#3250) is the newer click: the parent
  # is written with its params, not the first click's. Any other step that
  # arrives then is not queued behind the cascade; the person is told to try
  # again instead of the click doing nothing.
  defp begin_cascade(
         %{assigns: %{cascade: %{then: {:save, _}} = cascade}} = socket,
         {:save, _} = then
       ),
       do: {:started, assign(socket, :cascade, Map.merge(cascade, %{then: then, typed: nil}))}

  defp begin_cascade(%{assigns: %{cascade: %{}}} = socket, _then) do
    {:started, put_flash(socket, :info, cascade_running_message())}
  end

  defp begin_cascade(socket, continuation) do
    socket = drop_unmounted_dirty(socket)
    order = Enum.map(socket.assigns.field_definitions, & &1.name)

    queue =
      socket.assigns.inline_dirty
      |> Enum.sort_by(fn {name, _} -> Enum.find_index(order, &(&1 == name)) || length(order) end)
      |> Enum.flat_map(fn {name, {picker_id, keys}} ->
        Enum.map(keys, &{name, picker_id, &1})
      end)

    if queue == [] do
      {:none, socket}
    else
      cascade = %{
        ref: make_ref(),
        queue: queue,
        saved: 0,
        then: continuation,
        step: 0,
        card: nil,
        typed: nil
      }

      {:started, socket |> cancel_autosave_timer() |> advance_cascade(cascade)}
    end
  end

  defp cascade_running_message,
    do: gettext("Still saving the related records. Try again when they are done.")

  defp card_id(picker_id, key), do: "#{picker_id}-inline-#{key}"

  # A dirty row whose card is not open (#3249) — its row left the field
  # between the dirty report and the Save — would never answer the cascade,
  # and Save would wait out `@cascade_timeout` for nothing. Its edits went
  # with the card, so the row is dropped here, from the unsaved-changes guard
  # as well as from the queue.
  #
  # "Open" is what each picker last reported (`inline_cards`, from its
  # `report_open`); an unmounted picker reports nothing, so this does not cover
  # a picker that leaves the page (#3792). None does today: only a top-level
  # custom field's picker reports dirty rows, `field_definitions` is read once
  # at mount, and conditions, tabs and accordions hide a field without
  # removing it.
  defp drop_unmounted_dirty(socket), do: put_inline_dirty(socket, mounted_dirty(socket))

  defp mounted_dirty(socket) do
    mounted = socket.assigns.inline_cards

    socket.assigns.inline_dirty
    |> Enum.map(fn {name, {picker_id, keys}} ->
      cards = Map.get(mounted, picker_id, [])
      {name, {picker_id, Enum.filter(keys, &(card_id(picker_id, &1) in cards))}}
    end)
    |> Enum.reject(fn {_name, {_picker_id, keys}} -> keys == [] end)
    |> Map.new()
  end

  # Takes one saved card out of the unsaved-changes guard; the field's other
  # dirty cards stay.
  defp card_saved(socket, {name, _picker_id, key}) do
    case socket.assigns.inline_dirty do
      %{^name => {_picker, [^key]}} = dirty ->
        put_inline_dirty(socket, Map.delete(dirty, name))

      %{^name => {picker_id, keys}} = dirty ->
        put_inline_dirty(socket, Map.put(dirty, name, {picker_id, List.delete(keys, key)}))

      _already_clean ->
        socket
    end
  end

  defp card_saved(socket, nil), do: socket

  # The strip names dirty cards only, so it follows them.
  defp put_inline_dirty(socket, dirty) do
    socket
    |> assign(:inline_dirty, dirty)
    |> update(:card_notice, &CardNotice.prune(&1, dirty))
  end

  defp advance_cascade(socket, %{queue: [{_name, picker_id, key} = card | rest]} = cascade) do
    send_update(KilnCMSWeb.ContentEditor.ReferenceInline,
      id: card_id(picker_id, key),
      cascade: cascade.ref
    )

    step = cascade.step + 1
    # Each card gets its own wait; a card that is gone never answers.
    Process.send_after(self(), {:cascade_timeout, cascade.ref, step}, @cascade_timeout)
    assign(socket, :cascade, Map.merge(cascade, %{queue: rest, step: step, card: card}))
  end

  # A stop after the cards committed (a parent conflict, a refused workflow
  # step) still says how many related records were saved (#3247), the way the
  # success path's `saved_message/2` does: they stay saved either way. A
  # leftover message from before the click (or a "Still saving" from
  # during it) is cleared first, so only this step's error carries the note.
  defp advance_cascade(socket, %{then: continuation} = cascade) do
    socket
    |> assign(:cascade, nil)
    |> clear_flash()
    |> continue_cascade(continuation, cascade)
    |> note_cascade_saved(cascade.saved)
  end

  defp continue_cascade(socket, continuation, cascade) do
    case continuation do
      {:save, params} ->
        params = cascade_save_params(socket, params, Map.get(cascade, :typed))
        {:noreply, saved} = save_params(assign(socket, :cascade_saved, cascade.saved), params)

        # The cascade held the autosave (#3248). A write that failed (a
        # validation error, a conflict) leaves the text `:pending`, so re-arm
        # the timer the way a stopped cascade does.
        saved |> assign(:cascade_saved, 0) |> resume_autosave()

      {:workflow, action} ->
        run_workflow(socket, action)

      # The severity question's answer (#3256): the publish it was holding.
      {:publish_asked, ask} ->
        publish_asked(socket, ask)

      # The lost-update panel's Publish, with its decisions (#3256).
      {:publish_changes, choices} ->
        publish_changes(socket, choices)

      # Move to trash (#3256): a card's edits are saved before the parent
      # goes, so they are not lost with the editor.
      :trash ->
        settle_then_trash(socket)
    end
  end

  # A change while a Save cascade runs (#3250): the parent's write, once the
  # cards are saved, uses the form as it is then, so the latest params wait
  # on the cascade.
  defp keep_typed_for_cascade(
         %{assigns: %{cascade: %{then: {:save, _}} = cascade}} = socket,
         params
       ),
       do: assign(socket, :cascade, Map.put(cascade, :typed, params))

  defp keep_typed_for_cascade(socket, _params), do: socket

  # The parent is written with the form as it is once the last card saved
  # (#3250), not as it was at the click. A change event while the cascade ran
  # carries the whole form, so its params replace the click's; nothing typed
  # leaves the click's own. Columns children and rich-text bodies live in
  # socket state, so their current values are laid over either way (both
  # overlays replace by block, so a second pass is harmless).
  defp cascade_save_params(socket, params, typed) do
    (typed || params)
    |> inject_children(socket.assigns.block_children)
    |> inject_rich_bodies(socket.assigns.rich_bodies)
  end

  defp note_cascade_saved(socket, saved) when saved > 0 do
    case Phoenix.Flash.get(socket.assigns.flash, :error) do
      message when is_binary(message) and message != "" ->
        put_flash(
          socket,
          :error,
          message <>
            " " <>
            ngettext(
              "Also saved %{count} related record.",
              "Also saved %{count} related records.",
              saved
            )
        )

      _none ->
        socket
    end
  end

  defp note_cascade_saved(socket, _saved), do: socket

  defp fail_cascade(socket, cascade, title) do
    socket
    |> assign(:cascade, nil)
    |> clear_flash(:info)
    |> resume_autosave()
    |> cascade_stopped(cascade, title)
  end

  # "Fix it below" is no use for a card in a field its condition hides
  # (#3770): there is nothing below to see. The message names the field, and
  # the strip offers to discard that card's edits.
  defp cascade_stopped(socket, cascade, title) do
    with {name, picker_id, key} <- Map.get(cascade, :card),
         %{hidden?: true} <- field_conditions(socket)[name] do
      socket
      |> raise_card_notice(:hidden, [{name, picker_id, [key]}])
      |> put_flash(:error, hidden_cascade_message(title, custom_field_label(socket, name)))
      |> note_cascade_saved(cascade.saved)
    else
      _in_sight -> put_flash(socket, :error, cascade_place(socket, cascade, title))
    end
  end

  # The field's section can be collapsed, which only the browser knows, so the
  # message says where the card is (#3969).
  defp cascade_place(socket, cascade, title) do
    message = cascade_message(cascade.saved, title)

    case Map.get(cascade, :card) do
      {name, _picker_id, _key} ->
        message <>
          " " <> gettext("It is in “%{field}”.", field: custom_field_label(socket, name))

      _none ->
        message
    end
  end

  # What the form's current values make of each conditional field, as the
  # Custom fields panel works it out.
  defp field_conditions(%{assigns: %{form: form, field_definitions: definitions}}),
    do: Conditional.effective(definitions, &custom_field_value(form, &1))

  defp custom_field_label(socket, name),
    do: Enum.find_value(socket.assigns.field_definitions, name, &(&1.name == name && &1.label))

  defp hidden_cascade_message(title, field) when is_binary(title) and title != "" do
    gettext(
      "Couldn't save the related record “%{title}” in “%{field}”, which is hidden right now, so this record was not saved.",
      title: title,
      field: field
    )
  end

  defp hidden_cascade_message(_title, field) do
    gettext(
      "Couldn't save a related record in “%{field}”, which is hidden right now, so this record was not saved.",
      field: field
    )
  end

  # The cascade cancelled the parent's autosave so it could not write the
  # parent mid-cascade. A stop leaves the parent unwritten, so text that was
  # waiting for the debounce gets its timer back, the way `mark_dirty/1`
  # schedules it (#3251); otherwise it would sit `:pending` until the next
  # keystroke. A parent with nothing waiting is left as it was.
  defp resume_autosave(%{assigns: %{save_state: :pending}} = socket), do: mark_dirty(socket)
  defp resume_autosave(socket), do: socket

  # "Fix it below" would send the person to a card that can't save: its
  # record went to the trash (#3582). What they can do is close it.
  defp fail_cascade_gone(socket, title) do
    message =
      if is_binary(title) and title != "",
        do:
          gettext(
            "The related record “%{title}” was moved to the trash or deleted, so this record was not saved. Copy anything you need from it, close it, then save again.",
            title: title
          ),
        else:
          gettext(
            "A related record was moved to the trash or deleted, so this record was not saved. Copy anything you need from it, close it, then save again."
          )

    socket
    |> assign(:cascade, nil)
    |> clear_flash(:info)
    |> resume_autosave()
    |> put_flash(:error, message)
  end

  defp cascade_message(0, title) when is_binary(title) and title != "" do
    gettext(
      "Couldn't save the related record “%{title}”, so this record was not saved. Fix it below, then save again.",
      title: title
    )
  end

  defp cascade_message(0, _title) do
    gettext(
      "Couldn't save a related record, so this record was not saved. Fix it below, then save again."
    )
  end

  defp cascade_message(saved, title) when is_binary(title) and title != "" do
    ngettext(
      "Saved %{count} related record, but couldn't save “%{title}”, so this record was not saved. Fix it below, then save again.",
      "Saved %{count} related records, but couldn't save “%{title}”, so this record was not saved. Fix it below, then save again.",
      saved,
      title: title
    )
  end

  defp cascade_message(saved, _title) do
    ngettext(
      "Saved %{count} related record, but couldn't save another, so this record was not saved. Fix it below, then save again.",
      "Saved %{count} related records, but couldn't save another, so this record was not saved. Fix it below, then save again.",
      saved
    )
  end

  # Before a write that rebuilds the form from the record: text still waiting
  # for the debounce is saved first, and anything the person has to save by
  # hand stops the write instead of being thrown away with the old form — an
  # unsaved edit on content that cannot autosave, or a live document's
  # unsaved Settings (#2777). Those are refused BEFORE any autosave, so a
  # refusal changes nothing. `settle_before_edit/1` is the same rule for a
  # write that leaves the state alone (Mark reviewed, Parent), whose refusal
  # must not talk about changing it.
  defp settle_before_workflow(socket),
    do: settle(socket, gettext("Save your changes before changing this content's state."))

  defp settle_before_edit(socket), do: settle(socket, gettext("Save your changes first."))

  defp settle(%{assigns: %{settings_dirty?: true}} = socket, refusal),
    do: {:error, put_flash(socket, :error, refusal)}

  defp settle(%{assigns: %{save_state: state}} = socket, _refusal)
       when state in [:pending, :error] do
    socket = socket |> cancel_autosave_timer() |> do_autosave()

    case socket.assigns.save_state do
      :saved ->
        {:ok, socket}

      _other ->
        {:error,
         put_flash(
           socket,
           :error,
           gettext("Couldn't save your latest changes — fix the errors below, then try again.")
         )}
    end
  end

  defp settle(%{assigns: %{save_state: :unsaved}} = socket, refusal),
    do: {:error, put_flash(socket, :error, refusal)}

  defp settle(socket, _refusal), do: {:ok, socket}

  defp transition(socket, action) do
    # `publish` gets its own event; the rest share `:workflow` (tagged by action)
    # so the publish hot path is isolated in the metrics.
    {event, meta} =
      if action == "publish",
        do: {:publish, %{kind: socket.assigns.kind}},
        else: {:workflow, %{kind: socket.assigns.kind, action: action}}

    result =
      EditorTelemetry.span(event, meta, fn ->
        do_workflow(
          socket.assigns.kind,
          action,
          socket.assigns.record,
          socket.assigns.actor,
          severity_opts(socket, action)
        )
      end)

    case result do
      {:ok, record} ->
        socket
        |> cancel_autosave_timer()
        |> close_severity()
        |> adopt_own_write(record, &(&1 |> mark_saved() |> carry_peer_changes(socket.assigns)))
        |> put_flash(:info, KilnCMSWeb.WorkflowMessages.success(action, record.state))
        |> maybe_prompt_reviewer_assignment(action)

      # Described by the error returned, not by the button pressed — see
      # WorkflowMessages; the content list shares the copy.
      {:error, error} ->
        cond do
          action == "publish" and severity_missing?(error_list(error)) ->
            severity_asked(socket, "publish", nil)

          gone_after_stale?(socket, error) ->
            flag_gone(socket)

          true ->
            put_flash(
              socket,
              :error,
              KilnCMSWeb.WorkflowMessages.error(action, error, refusal_context(socket))
            )
        end
    end
  end

  # A first publish asks for a severity when a listed field has content
  # (`KilnCMS.CMS.Severity`); every other transition is not an edit.
  defp severity_opts(socket, "publish"),
    do: [params: severity_params(socket), context: %{require_change_severity: true}]

  defp severity_opts(_socket, _action), do: []

  defp error_list(error), do: error |> Ash.Error.to_error_class() |> Map.get(:errors, [])

  defp live_transition(socket, verb, flash) do
    %{kind: kind, record: record, actor: actor} = socket.assigns

    result =
      EditorTelemetry.span(:workflow, %{kind: kind, action: verb}, fn ->
        do_workflow(kind, verb, record, actor)
      end)

    case result do
      # `reset_editors/1` — as a version restore does, since TipTap keeps
      # whatever it was showing across a form replacement — only once the
      # write landed: a refused one leaves the editor as it was.
      {:ok, updated} ->
        socket
        |> adopt_own_write(
          fetch!(kind, updated.id, actor, record.org_id),
          &(&1 |> reset_editors() |> mark_saved())
        )
        |> put_flash(:info, flash)

      {:error, error} ->
        if stale_conflict?(error),
          do: flag_conflict(socket),
          else: put_flash(socket, :error, live_transition_error(error))
    end
  end

  # "Publish changes" hands the working copy to columns the row constrains —
  # `title` cannot be null — so a copy that is not promotable fails here rather
  # than at the keystroke that made it so, and the editor is left looking at a
  # document that saves and never goes live. Name the field, the way
  # `restore_error_message/1` does for a version restore; the generic line is
  # for everything with no field to point at (a policy refusal, a row filter
  # that no longer matches).
  defp live_transition_error(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.flat_map(&field_error/1)
    |> Enum.map_join(" ", fn {field, message} ->
      "#{VersionDiffComponents.field_label(field)} #{message}."
    end)
    |> case do
      "" -> gettext("That action isn't allowed right now.")
      message -> message
    end
  end

  # One Ash error as `{field, message}`, rendered through AshPhoenix's own
  # protocol and `translate_error/1` — the path every field error the editor
  # already shows takes, so a flash and an inline error say the same words.
  # Errors with no form representation (a policy refusal, a row filter that
  # matched nothing) drop out and leave the generic line.
  defp field_error(error) do
    if AshPhoenix.FormData.Error.impl_for(error) do
      error
      |> AshPhoenix.FormData.Error.to_form_error()
      |> List.wrap()
      |> Enum.flat_map(fn
        {field, message, vars} when not is_nil(field) and is_binary(message) ->
          [{field, translate_error({message, error_vars(vars)})}]

        _other ->
          []
      end)
    else
      []
    end
  end

  defp error_vars(vars) when is_list(vars), do: vars
  defp error_vars(vars) when is_map(vars), do: Map.to_list(vars)
  defp error_vars(_vars), do: []

  # Show inspector panel `tab`. Coming back to Preview after edits happened
  # while it was hidden catches it up now: `refresh_preview` short-circuits
  # everywhere else while the panel is off-tab (`Preview.refresh_preview_html/2`).
  defp show_inspector_tab(socket, tab) do
    socket = assign(socket, :inspector_tab, tab)

    cond do
      tab == :preview and socket.assigns[:preview_stale] -> refresh_preview(socket)
      # The Changes list is read when History is opened, not before.
      tab == :history -> refresh_changes(socket)
      true -> socket
    end
  end

  # Open Settings and focus one of its URL inputs (`"slug"` / `"path_alias"`).
  defp reveal_url_field(socket, field) do
    socket
    |> show_inspector_tab(:settings)
    |> push_event("kiln:focus-field", %{field: field})
  end

  # A refused save whose problem is the slug or path alias: those inputs are in
  # Settings → URL, off screen while the writer is on the canvas, so "fix the
  # errors below" would send them hunting. Jump to the field and say where it is.
  # Every refused save also bumps `cf_error_attempt` (#2653).
  defp flash_save_errors(socket) do
    socket = update(socket, :cf_error_attempt, &(&1 + 1))

    case url_error_field(socket.assigns.form) do
      nil ->
        put_flash(socket, :error, gettext("Please fix the errors below."))

      field ->
        socket
        |> reveal_url_field(field)
        |> put_flash(:error, gettext("The URL needs fixing — see Settings → URL."))
    end
  end

  # #817 (follow-up to #501): "Submit for review" only ever reaches here for
  # an editor (workflow_buttons/1 shows that button only when @state == :draft
  # and @tier == :editor — an admin's own path skips straight to Publish), so
  # this closes the loop between "this needs review" and "here's who owns
  # reviewing it" without a role check of its own.
  #
  # Reuses the Assignment panel wholesale — same open?/draft assigns,
  # same CMS.assign_task/2 path `task_assign_submit` already calls — rather
  # than a new component, mirroring how a `?assign=1` deep link opens it
  # (`open_settings_if_deep_linked/2`). Optional/dismissable: the panel's own
  # Cancel button is "no thanks", and the "notify the org's admins" email
  # (`Notifications.dispatch(:submitted_for_review, ...)`) already covers the
  # general case of nobody being named. A blank due date is a real choice
  # (`assign_task`'s own `nil`), so this only ever SUGGESTS one — the
  # assignee picker itself stays on its own default ("Assign to…", nothing
  # selected).
  @review_due_in_days 3

  defp maybe_prompt_reviewer_assignment(socket, "submit") do
    socket
    |> assign(:inspector_tab, :settings)
    |> assign(:task_assign_open?, true)
    |> assign(:task_draft, %{
      "due_on" => Date.utc_today() |> Date.add(@review_due_in_days) |> Date.to_iso8601()
    })
  end

  defp maybe_prompt_reviewer_assignment(socket, _action), do: socket

  # --- dirty tracking + draft autosave ----------------------------------------

  # A write landed and `@record` is the row it produced: the save line's stamp
  # follows the record's own `updated_at`, so two tabs agree on when that was.
  defp mark_saved(socket) do
    socket
    |> assign(:save_state, :saved)
    |> assign(:saved_at, socket.assigns.record.updated_at)
  end

  @doc false
  def do_autosave(socket) do
    socket = assign(socket, :autosave_timer, nil)

    # A live document's text autosaves into its working copy
    # (docs/working-copy.md); a draft's into the row.
    if socket.assigns.record.state == :published do
      params =
        socket.assigns.form
        |> AshPhoenix.Form.params()
        |> inject_children(socket.assigns.block_children)
        |> inject_rich_bodies(socket.assigns.rich_bodies)

      autosave_working_copy(socket, params)
    else
      autosave_draft(socket)
    end
  end

  # The working-copy twin of `autosave_draft/1`: the same params the form
  # holds, submitted to `:save_working_copy` under the working column names.
  #
  # The throwaway form is built on a struct whose `working_blocks` already
  # carry the tree the copy is measured against (`WorkingCopy.basis/1` — the
  # previous copy, else the published body), so the block sub-forms bind to
  # existing blocks by index and each is an update of a block rather than a
  # create of a new one — exactly how the draft path's sub-forms bind to
  # `blocks`. An unchanged text still registers as no change at all:
  # `StampWorkingCopy` compares the copy to the published text and clears it
  # when they agree.
  #
  # `working_title` is deliberately NOT faked the same way. Ash drops a change
  # whose value already equals the changeset's data, so a title submitted as
  # the basis title — which is what an edit to the BODY alone submits — would
  # be dropped against the doctored struct and never written, leaving the
  # column NULL on a stamped working copy.
  #
  # The block tree used to escape that only because `Ash.Type.Union` compared
  # two equal trees as *unequal*, so a tree cast from params was never `==` to
  # one loaded from the row. `ash` 3.33.11 fixed that comparison, and the
  # doctored `working_blocks` immediately became the same trap the title was
  # already dodging: a title-only save submits the basis tree, which now equals
  # the doctored data, so the write was elided and the copy was stamped with an
  # empty body. `force_change_attribute/3` does NOT help — it bypasses the
  # acceptance checks, not the equal-to-data elision (verified against 3.33.11).
  #
  # So `prepare_source` puts the ROW's tree back on the changeset's data. The
  # doctored struct still seeds the sub-forms — which is all it was ever for —
  # while the changeset diffs against what is actually stored, and an unchanged
  # body on a document that has no copy yet is a real change again. When the row
  # already holds that tree the write is elided, which is correct: the column
  # already says what this save means to say.
  defp autosave_working_copy(socket, params) do
    record = socket.assigns.record
    basis = WorkingCopy.basis(record)

    form =
      AshPhoenix.Form.for_update(
        %{record | working_blocks: basis.blocks},
        :save_working_copy,
        actor: socket.assigns.actor,
        tenant: record.org_id,
        forms: [auto?: true],
        prepare_source: &(&1 |> undoctor_working_blocks(record) |> AccessHold.note_stored())
      )

    copy = %{
      "working_title" => unchanged_to(params, "title", basis.title),
      "working_blocks" => unchanged_to(params, "blocks", basis.blocks)
    }

    result =
      EditorTelemetry.span(:autosave, %{kind: socket.assigns.kind}, fn ->
        AshPhoenix.Form.submit(form, params: copy)
      end)

    case result do
      {:ok, saved} ->
        reloaded =
          fetch!(socket.assigns.kind, saved.id, socket.assigns.actor, socket.assigns.current_org)

        # Only the text was written; Settings edits still waiting for Save
        # survive the rebuild (#2776).
        if saved_since?(saved, reloaded),
          do: adopt_saved_over(socket, saved, reloaded),
          else:
            socket
            |> assign_record(reloaded)
            |> keep_settings_edits(socket.assigns.form, socket.assigns.settings_dirty?)
            |> broadcast_saved()
            |> assign(:save_state, :saved)

      {:error, form} ->
        handle_autosave_error(socket, form)
    end
  end

  # An absent param means UNCHANGED, and on this path that has to be said out
  # loud. `:save_working_copy` accepts both columns on every write, so whatever
  # is not in `params` lands as an explicit `nil`/`[]` — while the draft path's
  # `:autosave` simply leaves an unsupplied attribute alone.
  #
  # `AshPhoenix.Form.params/1` only round-trips TOUCHED fields, and the form is
  # rebuilt from the record after every write (`assign_record/2`), so it starts
  # each round untouched. A text edit that does not come from the form's own
  # change event — the TipTap hook's `rich_text_body` push, a media pick, any
  # block operation — therefore submits `blocks` without `title`, and used to
  # blank `working_title`: the title input went empty (the editor renders
  # `WorkingCopy.view/1`) and "Publish changes" then failed for good, because
  # `PromoteWorkingCopy` moved that `nil` onto a `title` that cannot be null.
  # The body saved to the working copy and never reached the live columns.
  # The changeset must diff `working_blocks` against the row, not against the
  # tree the form was seeded with. See `autosave_working_copy/2`.
  defp undoctor_working_blocks(%Ash.Changeset{} = changeset, record) do
    %{changeset | data: %{changeset.data | working_blocks: record.working_blocks}}
  end

  defp unchanged_to(params, key, basis) do
    case Map.get(params, key) do
      nil -> basis
      value -> value
    end
  end

  defp autosave_draft(socket) do
    # Submit the current edits through the dedicated `:autosave` action (kept
    # distinct from the explicit Save's `:update` so its PaperTrail versions
    # are tagged and coalesced). A throwaway form mirrors the live one's
    # params, leaving `socket.assigns.form` intact for the Save button.
    autosave_form =
      AshPhoenix.Form.for_update(socket.assigns.record, :autosave,
        actor: socket.assigns.actor,
        tenant: socket.assigns.record.org_id,
        forms: [auto?: true],
        prepare_source: &AccessHold.note_stored/1
      )

    # Form.params/1 only round-trips fields the rendered form knows (_touched),
    # so the socket-held state — columns children and pushed rich-text bodies —
    # must be re-injected here exactly as the explicit Save does; without this
    # an autosave persisted rich_text blocks with `body: []`/`legacy_html: ""`
    # and silently wiped the prose.
    params =
      socket.assigns.form
      |> AshPhoenix.Form.params()
      |> inject_children(socket.assigns.block_children)
      |> inject_rich_bodies(socket.assigns.rich_bodies)

    {params, socket} = leave_out_hidden(params, socket)

    # Autosave carried the identical defect and was never named in #638: it
    # submits the live form's params, so a debounced save detached an
    # out-of-scope tag just as an explicit one did — and did it without
    # anyone pressing anything. `:autosave` accepts the same verbs (#636
    # mirrored them there for this change).
    #
    # No rewrite here: these params come from the form, which `validate`
    # already normalized, not from the browser. `merge_tag_params/2` refuses
    # to run twice for this reason, but not calling it at all is clearer
    # about where the one rewrite happens.

    result =
      EditorTelemetry.span(:autosave, %{kind: socket.assigns.kind}, fn ->
        AshPhoenix.Form.submit(autosave_form, params: params)
      end)

    case result do
      {:ok, record} ->
        reloaded =
          fetch!(socket.assigns.kind, record.id, socket.assigns.actor, socket.assigns.current_org)

        if saved_since?(record, reloaded),
          do: adopt_saved_over(socket, record, reloaded),
          else:
            socket
            |> adopt_record(reloaded)
            |> keep_blank_group_rows(socket.assigns.form)
            |> broadcast_saved()
            |> mark_saved()

      {:error, form} ->
        handle_autosave_error(socket, form)
    end
  end

  # Someone else saved first → stop autosaving and surface the conflict rather
  # than retrying (which would keep losing). Otherwise mark the draft as failing
  # validation (`:error`) so the indicator says so (#136); the next edit
  # reschedules a retry.
  defp handle_autosave_error(socket, form) do
    raise_unreadable(form)

    if stale_conflict?(form),
      do: flag_conflict(socket),
      else: assign(socket, :save_state, :error)
  end

  # The record as it is now, for a session about to replace its form with it.
  # A record moved to the trash or purged in the meantime (#2332) has nothing
  # to load, so the caller keeps its form and goes into the gone state
  # (`flag_gone/1`). Any other read failure raises.
  defp fetch_latest(socket) do
    %{kind: kind, record: record, actor: actor, current_org: org} = socket.assigns

    case fetch(kind, record.id, actor, org) do
      {:error, error} -> raise Ash.Error.to_error_class(error)
      found_or_gone -> found_or_gone
    end
  end

  # Replace everything this session holds with `record`: the form, the block
  # children, the rich-text bodies (the editor hosts remount through the
  # `editor_version` bump). Both callers, the conflict reload
  # (`reload_conflict`) and a lock takeover (`take_over/2`), have made sure no
  # dirty record card goes with the old form.
  defp load_latest(socket, record) do
    socket
    |> assign_record(record)
    |> reset_editors()
    |> assign(:conflict, false)
    |> assign(:restored, false)
    |> assign(:save_state, :saved)
    |> assign(:settings_dirty?, false)
    |> assign(:card_notice, nil)
  end

  # A lock takeover that went through (`Session`'s `{:lock_granted, _, _}`), in
  # a session with no unsaved text: the displaced holder's flush saved what it
  # had typed, and this session edits that text. `save_state` says nothing of
  # record cards or of a live document's Settings, which are looked at here
  # (#3771).
  @doc false
  def reload_taken_over(socket) do
    case fetch_latest(socket) do
      {:ok, record} -> take_over(socket, record)
      :gone -> flag_gone(socket)
    end
  end

  # A Save cascade ends in a write of this form as it was clicked. Over a
  # reloaded record that write would pass the lock and put the old text back,
  # so the record is not reloaded, and the write meets the lock.
  defp take_over(%{assigns: %{cascade: %{}}} = socket, record),
    do: if(locked_out?(socket, record), do: flag_conflict(socket), else: socket)

  # Unsaved Settings go back on the rebuilt form, so every row they list stays
  # and no card goes. Over a peer's settings they would revert those
  # (`settings_moved?/2`), so the form is held instead, as `adopt_saved/2`
  # holds it. Told at once even under collaboration: the text this session
  # took over is not the text on its screen.
  defp take_over(%{assigns: %{settings_dirty?: true} = previous} = socket, record) do
    cond do
      not settings_moved?(previous.record, record) ->
        socket |> load_latest(record) |> keep_settings_edits(previous.form, true)

      not locked_out?(socket, record) ->
        socket

      # With no card to name, the conflict banner alone.
      true ->
        hold_for_cards(socket, dirty_cards_lost(socket, record))
    end
  end

  defp take_over(socket, record) do
    case dirty_cards_lost(socket, record) do
      [] -> load_latest(socket, record)
      lost -> hold_for_cards(socket, lost)
    end
  end

  # Another session persisted a write to this record (`Session`'s
  # `{:record_saved, _}`, #694). What this session does with it depends on
  # what it holds of its own (#2775), checked in this order:
  #
  # | This session | `@record` and the form | How it learns of the save |
  # |---|---|---|
  # | `:synced` (the persister saves its text) or already in conflict | kept | as before |
  # | Unsaved text: `:pending`, `:error` or `:unsaved` | kept | the conflict banner, now |
  # | Busy: a view or question computed against the record is open | kept | its next write meets the lock |
  # | Unsaved Settings, and the peer changed a setting | kept | the conflict banner, now |
  # | Typing not sent yet, in a field the peer changed | kept | the conflict banner, now |
  # | Idle, or unsaved Settings over a peer's text | rebuilt from the save | it sees the save in place |
  #
  # The version list refreshes in every row: it is read-only, and it drags an
  # open comparison along with it.
  #
  # ## `@record` is the optimistic lock's basis, so it only moves with the form
  #
  # Every write builds its changeset from `socket.assigns.record` and carries
  # `optimistic_lock(:lock_version)`. Advancing that assign while the form
  # still holds this session's older data hands the lock a version it accepts,
  # and the stale form — the browser posts every input on each change — then
  # writes straight over the peer's save, with no conflict shown. That bites
  # hardest with the collaboration prototype OFF (the default), where two
  # editors really are two independent writers.
  #
  # So `@record` moves only together with everything built from it
  # (`assign_record/2`), and only for a session that has nothing of its own
  # the rebuild would throw away — except unsaved Settings over a peer's
  # text, which are put back on the rebuilt form exactly as after this
  # session's own text autosave (`keep_settings_edits/3`). Over a peer's
  # settings they would revert those at the next Save, so that session holds
  # and is told, as unsaved text is (`settings_moved?/2`). A session holding unsaved text keeps
  # its old record, so its next save fails the lock; the banner is raised at
  # once instead of at that save, unless the write did not take the lock (a
  # transition, a move, Mark reviewed) or another editor persists this
  # session's text through the shared document (`Session.collab_active?/1`).
  # A busy session is left alone without a banner: tearing down an open
  # Markdown view or question over someone else's save would be hostile, and
  # its next write meets the lock all the same.
  #
  # Two things outlive a rebuild in the browser (#3284). LiveView never
  # patches the input that has focus. One with nothing unsent takes the new
  # value from `assets/js/form_focus.js`; one with typing in it keeps that
  # typing, which would go over the peer's with the next keystroke, so when the
  # peer changed that very field the session holds and is told instead
  # (`focused_field_moved?/2`), and the banner's Reload moves focus off the
  # input so the reload reaches it. And a change or a rich-text push from
  # before the rebuild (still in flight, or out of the debounce before the
  # patch arrived) carries the old generation, so it is dropped rather than
  # put the old values back onto the rebuilt form.
  @doc false
  def refresh_saved_record(socket, saved_by \\ nil) do
    reloaded =
      fetch!(
        socket.assigns.kind,
        socket.assigns.record.id,
        socket.assigns.actor,
        socket.assigns.current_org
      )

    if own_earlier_save?(socket, reloaded, saved_by),
      do: adopt_earlier_save(socket, reloaded),
      else: adopt_saved(socket, reloaded)
  rescue
    # Access that can't be read ends the callback: the save is taken in once it
    # can (`KilnCMSWeb.AccessHold`).
    #
    # The record went away, or this session may no longer read it. Keeping the
    # last known state is the same thing every other read failure here does, and
    # far better than crashing an editor over someone else's save. Logged, so a
    # failing rebuild is not silent.
    error ->
      AccessHold.raise_unreadable(error)

      Logger.warning(
        "Editor could not take in a peer's save of #{socket.assigns.kind} " <>
          "#{socket.assigns.record.id}: #{Exception.message(error)}"
      )

      socket
  catch
    # A pool or GenServer timeout inside Ash arrives as an exit, which `rescue`
    # does not catch — and a bystander's editor must not die because of the
    # timing of someone else's save.
    :exit, _reason -> socket
  end

  # The process this page was on before a reconnect can live on for a while and
  # save what it still had (#3972): the save is this session's own, not a
  # co-editor's. Only the one save in between, and not with something else open:
  # any other case goes through `adopt_saved/2`.
  defp own_earlier_save?(%{assigns: assigns} = socket, reloaded, saved_by) do
    is_binary(saved_by) and saved_by in assigns.recovered_from and not assigns.conflict and
      assigns.save_state != :synced and not busy?(socket) and
      reloaded.lock_version == assigns.record.lock_version + 1
  end

  # The save becomes the lock's basis. The page is the later state of what that
  # process had, so no input is out of date and the form keeps its generation;
  # edits already taken from the page go back on top. Only a block this session
  # never had is newer: then the two can't be put together, and the save counts
  # as anyone's.
  defp adopt_earlier_save(
         %{assigns: %{save_state: :saved, settings_dirty?: false}} = socket,
         saved
       ),
       do: socket |> assign_record(saved) |> assign(:saved_at, saved.updated_at)

  defp adopt_earlier_save(%{assigns: previous} = socket, reloaded) do
    before = WorkingCopy.view(previous.record)
    unedited = socket |> seed_block_children(before) |> Map.fetch!(:assigns)
    adopted = assign_record(socket, reloaded)

    if UnsavedList.structure(adopted.assigns.form, adopted.assigns.block_children) ==
         UnsavedList.structure(previous.form, previous.block_children) do
      children = edited_over(adopted.assigns.block_children, previous, unedited, :block_children)
      bodies = edited_over(adopted.assigns.rich_bodies, previous, unedited, :rich_bodies)

      params =
        previous.form
        |> form_params_with_blocks()
        |> reconcile_blocks(adopted.assigns.form)
        |> inject_children(children)
        |> inject_rich_bodies(bodies)

      adopted
      |> assign(:block_children, children)
      |> assign(:rich_bodies, bodies)
      |> assign(:form, AshPhoenix.Form.validate(adopted.assigns.form, params))
      |> assign(:settings_dirty?, previous.settings_dirty?)
      |> assign(:slug_customized?, previous.slug_customized?)
      |> refresh_featured_media()
      |> refresh_preview()
    else
      adopt_saved(socket, reloaded)
    end
  end

  defp edited_over(saved, previous, unedited, key) do
    edited =
      Map.reject(Map.fetch!(previous, key), fn {id, value} ->
        Map.fetch(Map.fetch!(unedited, key), id) == {:ok, value}
      end)

    Map.merge(saved, edited)
  end

  # `access_restored/2`, with the record as it is now.
  defp take_in_missed(%{assigns: %{conflict: true}} = socket, _record, _missed), do: socket

  defp take_in_missed(%{assigns: %{record: held}} = socket, record, %{stored: stored} = missed) do
    # From the version held here, through this page's own writes alone.
    own_version =
      Enum.reduce(stored, held.lock_version, fn write, version ->
        if write.from == version, do: write.to, else: version
      end)

    cond do
      stored != [] and own_version == record.lock_version ->
        adopt_stored(socket, record, missed)

      same_state?(held, record) ->
        resume_autosave(socket)

      true ->
        socket |> adopt_saved(record) |> resume_autosave()
    end
  end

  defp same_state?(held, record) do
    keys = [:lock_version, :state, :updated_at]
    Map.take(held, keys) == Map.take(record, keys)
  end

  defp adopt_stored(%{assigns: %{cascade: cascade}} = socket, record, %{clicked: clicked}) do
    adopted = socket |> cancel_autosave_timer() |> adopt_earlier_save(record)
    saving? = clicked == "save" or match?(%{then: {:save, _params}}, cascade)

    case not adopted.assigns.conflict && unsaved_scopes(adopted) do
      # What is held can't be put on top of it.
      false ->
        adopted

      scopes ->
        adopted = assign(adopted, settings_dirty?: false, cascade: nil)

        scopes
        |> Enum.reduce(mark_saved(adopted), &mark_dirty(&2, &1))
        |> broadcast_saved()
        |> tell_stored(saving? and scopes == [], cascade)
    end
  end

  defp unsaved_scopes(%{assigns: %{form: form}} = socket) do
    if form.source.valid?,
      do: socket |> unsaved_fields() |> Enum.map(&dirty_scope(["form", &1])) |> Enum.uniq(),
      else: [:text]
  end

  defp tell_stored(socket, true, _cascade) do
    socket
    |> clear_change_note()
    |> clear_flash(:error)
    |> put_flash(:info, saved_message(socket.assigns.record, socket.assigns[:cascade_saved] || 0))
  end

  defp tell_stored(socket, false, nil), do: socket
  defp tell_stored(socket, false, _cascade), do: AccessHold.tell_clicked(socket)

  # Whether someone else saved between this session's own write and the re-read
  # after it (#3877). Taken in as this session's own, that save would come
  # with the new lock version while the browser's inputs still showed the old
  # values, and the next keystroke would write them back over it.
  defp saved_since?(written, reloaded), do: written.lock_version != reloaded.lock_version

  # That save goes through `adopt_saved/2` like any other, with this session's
  # write as what it stood on. The write's result carries no loaded links or
  # calculations, so those are the last known ones.
  defp adopt_saved_over(socket, written, reloaded) do
    %{kind: kind, record: record} = socket.assigns

    loaded =
      Map.take(record, [:category, :featured_image, :tags, :health, :due_at, related_name(kind)])

    socket
    |> assign(:record, Map.merge(written, loaded))
    |> mark_saved()
    |> broadcast_saved()
    |> adopt_saved(reloaded)
  end

  # The decision table above `refresh_saved_record/2`. Holding keeps `@record`
  # and only reloads the version list — read-only, so it cannot lose anything.
  defp adopt_saved(socket, record) do
    cond do
      socket.assigns.save_state == :synced or socket.assigns.conflict ->
        load_versions(socket)

      unsaved_text?(socket) ->
        socket |> load_versions() |> conflict_if_locked_out(record)

      busy?(socket) ->
        load_versions(socket)

      socket.assigns.settings_dirty? and settings_moved?(socket.assigns.record, record) ->
        socket |> load_versions() |> conflict_if_locked_out(record)

      focused_field_moved?(socket, record) ->
        socket |> load_versions() |> flag_conflict()

      true ->
        rebuild_from_saved(socket, record)
    end
  end

  # Whether the peer's write changed the field this session is typing in
  # (#3284, #3877): a rebuild would leave that typing on screen, and send it
  # over the peer's value under the lock version the rebuild just took.
  #
  # A page that does not report unsent typing (older JavaScript) does not
  # bring a focused input up to date either, so there the caret alone counts:
  # `@caret_field`, not `@self_field`, since switching to another window or
  # tab sends the input's blur (so the field lock is let go) while the input
  # stays the document's active element.
  #
  # `flag_conflict/1`, not `conflict_if_locked_out/2`: holding keeps the old
  # `@record`, and after a write that left the lock version alone (or under
  # collaboration, where this session may be the persister) the typing would
  # otherwise still be saved.
  defp focused_field_moved?(%{assigns: assigns}, record) do
    field =
      if assigns.unsent_field == :unknown, do: assigns.caret_field, else: assigns.unsent_field

    is_binary(field) and field_moved?(assigns.record, record, field)
  end

  # What `FormFocus` reports (#3877). A report carries the stamp of the form it
  # was sent from: one older than the form now crossed a rebuild that did not
  # know of the typing, so the same question is asked here, of the record that
  # rebuild replaced. When that is no longer known the field counts as moved.
  @doc false
  def note_unsent_field(socket, field, stamp) do
    socket = assign(socket, :unsent_field, field)

    if is_binary(field) and not socket.assigns.conflict and moved_under?(socket, field, stamp),
      do: flag_conflict(socket),
      else: socket
  end

  defp moved_under?(%{assigns: assigns}, field, stamp) do
    generation = own_generation(stamp, assigns)

    if generation == assigns.form_version do
      false
    else
      case assigns.rebuilt_from do
        {^generation, before} -> field_moved?(before, assigns.record, field)
        _unknown -> true
      end
    end
  end

  # Whether a field, by its name in the form, differs between two states of the
  # record. A name is matched against what the records hold, so a client-sent
  # string mints no atom. One that names nothing compared on its own (the
  # passphrase, which is stored only as a hash) compares everything.
  defp field_moved?(before, after_save, field) do
    old = WorkingCopy.view(before)
    new = WorkingCopy.view(after_save)

    cond do
      match = Regex.run(~r/\Aform\[blocks\]\[(\d+)\]\[(\w+)\]/, field) ->
        [_all, index, name] = match
        block_field_moved?(old.blocks, new.blocks, String.to_integer(index), name)

      match = Regex.run(~r/\Aform\[custom_fields\]\[([^\]]+)\]/, field) ->
        [_all, name] = match
        custom_value(old, name) != custom_value(new, name)

      match = Regex.run(~r/\Acol_child\[([^\]]+)\]\[([^\]]+)\]\[([^\]]+)\]\z/, field) ->
        [_all | address] = match
        # A child the save removed counts as moved, whatever it held before.
        new_value = nested_value(new, address)
        new_value == :error or nested_value(old, address) != new_value

      match = Regex.run(~r/\A_kiln_inline\[([^\]]+)\]\[([^\]]+)\]/, field) ->
        [_all, name, key] = match
        # A related record's card: that record is saved on its own, but the
        # card goes, typing included, with the row it hangs on.
        row = reference_row(new, name, key)
        is_nil(row) or reference_row(old, name, key) != row

      attribute = update_attribute(old, field) ->
        Map.get(old, attribute) != Map.get(new, attribute)

      true ->
        content_side(before) != content_side(after_save)
    end
  end

  defp custom_value(view, name), do: Map.get(view.custom_fields || %{}, name)

  # Only a polymorphic field keys its rows `"type:id"`.
  defp reference_row(view, name, key) do
    view
    |> custom_value(name)
    |> ReferenceValues.entries(String.contains?(key, ":"))
    |> List.keyfind(key, 0)
  end

  # A column child's field as its input shows it, by the block's and child's ids.
  defp nested_value(view, [block_id, child_id, name]) do
    view
    |> column_children()
    |> Map.get(block_id, [])
    |> Enum.flat_map(& &1["blocks"])
    |> Enum.find_value(:error, &(&1["id"] == child_id && {:ok, nested_field_value(&1, name)}))
  end

  # `form[title]`, or the bare `title` that `field_attrs/1` sends.
  defp update_attribute(view, field) do
    accept = Ash.Resource.Info.action(view.__struct__, :update).accept
    Enum.find(accept, &(field in [Atom.to_string(&1), "form[#{&1}]"]))
  end

  # The focused input's name follows its block's position, so a block moved
  # or removed under it counts as moved: the next keystroke would post the old
  # text under whichever block now sits there.
  defp block_field_moved?(before_blocks, after_blocks, index, name) do
    case {block_at(before_blocks, index), block_at(after_blocks, index)} do
      {nil, _after} ->
        false

      {%{type: :rich_text}, _after} when name == "body" ->
        false

      {%{value: old}, %{value: new}} ->
        block_id(old) != block_id(new) or block_value(old, name) != block_value(new, name)

      {_before, nil} ->
        true
    end
  end

  defp block_at(blocks, index) when is_list(blocks) do
    case Enum.at(blocks, index) do
      %Ash.Union{} = union -> union
      _other -> nil
    end
  end

  defp block_at(_blocks, _index), do: nil

  defp block_id(block) when is_map(block), do: Map.get(block, :id)

  # The field by its string name, among the keys the block already has: a
  # client-sent name mints no atom. A name the block lacks compares the block.
  defp block_value(block, name) do
    case Enum.find(Map.keys(block), &(is_atom(&1) and Atom.to_string(&1) == name)) do
      nil -> block
      key -> Map.get(block, key)
    end
  end

  # Whether a peer's write changed anything on the Settings side — every field
  # the editor's `:update` form takes besides `title` and `blocks`, read off
  # the working view (so a held setting counts), plus the held tags and
  # related content. Unsaved Settings can be put back over a peer's TEXT, but
  # put back over the peer's settings they would revert them at the next Save
  # without a word (the browser posts every input, not only the changed ones),
  # so that case is a conflict instead.
  #
  # The access passphrase is no `:update` accept (it is an argument, stored
  # only as a hash), so it is compared by its fingerprint (#3285): a peer who
  # only set, changed or removed a passphrase moved a setting too. The
  # fingerprint alone, never the hash, and nothing else of the row.
  defp settings_moved?(before, after_save),
    do: settings_side(before) != settings_side(after_save)

  defp settings_side(record) do
    resource = record.__struct__
    view = WorkingCopy.view(record)
    fields = Ash.Resource.Info.action(resource, :update).accept -- [:title, :blocks]

    links =
      Map.new(WorkingCopy.held_relationships(resource), fn {_argument, relationship} ->
        {relationship, linked_ids(Map.get(record, relationship))}
      end)

    {Map.take(view, fields), links, Map.get(record, :password_fingerprint)}
  end

  defp linked_ids(loaded) when is_list(loaded),
    do: loaded |> Enum.map(&to_string(&1.id)) |> Enum.sort()

  defp linked_ids(_not_loaded), do: :not_loaded

  # Text this session has not persisted: waiting for the debounce, refused by
  # validation, or on content that does not autosave.
  defp unsaved_text?(socket), do: socket.assigns.save_state in [:pending, :error, :unsaved]

  @busy_while_open [
    :markdown_mode,
    :publish_conflicts,
    :severity_ask,
    :cascade,
    :seo_drafts,
    :assist_block,
    :restore_preview,
    :seo_links,
    :intel_tags,
    :intel_duplicates
  ]
  @busy_while_running [:seo_drafting?, :seo_links_loading?, :intel_loading?]

  # Something open on screen that was computed against the record and that a
  # rebuild would close or invalidate: the Markdown view, the Publish-changes
  # or severity question, a Save cascade, the inline record cards, an AI
  # proposal (asked for or on screen), a version-restore preview, the
  # internal-link or content-intelligence panel (loading or open).
  defp busy?(%{assigns: assigns}) do
    assigns.inline_dirty != %{} or
      Enum.any?(@busy_while_open, &(Map.fetch!(assigns, &1) != nil)) or
      Enum.any?(@busy_while_running, &Map.fetch!(assigns, &1))
  end

  # The peer's write took the lock this session's next save would need, so say
  # so now. Not under active collaboration, where the persister writes this
  # session's text for it and a banner would stop a session that loses
  # nothing; and not for a write that leaves `lock_version` alone. This
  # session's next save does not conflict with a move or Mark reviewed, and one
  # that a transition does refuse raises the banner then.
  defp conflict_if_locked_out(socket, record) do
    if not collab_active?(socket) and locked_out?(socket, record),
      do: flag_conflict(socket),
      else: socket
  end

  defp locked_out?(socket, record),
    do: record.lock_version != socket.assigns.record.lock_version

  # The idle row: everything is rebuilt from the save, as a conflict reload
  # does (`load_latest/2`), and the save line takes the record's stamp.
  defp rebuild_from_saved(socket, record) do
    previous = socket.assigns

    socket
    |> assign_record(record)
    |> assign(:saved_at, record.updated_at)
    |> carry_rich_text(previous)
    |> keep_settings_edits(previous.form, previous.settings_dirty?)
  end

  # Without a collaboration room, TipTap shows what it was mounted with
  # (`phx-update="ignore"`), so it remounts onto the rebuilt form
  # (`remount_editors/1`). With one, every tab's TipTap is bound to the shared
  # document, which a record write does not change: a remount would only cost
  # the caret and a channel rejoin. The bodies are the record's either way —
  # an idle session's own equal what it last saved, and keeping them instead
  # could undo a peer's Discard or version restore.
  #
  # The form's other inputs are no part of that document, so their generation
  # moves either way (#3877).
  defp carry_rich_text(socket, %{collab_token: token, collab_solo?: solo?} = previous) do
    socket =
      if is_nil(token) or solo?,
        do: remount_editors(socket),
        else: update(socket, :form_version, &(&1 + 1))

    socket |> note_rebuilt(previous) |> rekey_dates(previous.record)
  end

  defp note_rebuilt(socket, previous),
    do: assign(socket, :rebuilt_from, {previous.form_version, previous.record})

  # Each remounts only when it moved itself, so a date being picked is not
  # lost to a save that left it alone (#3877).
  defp rekey_dates(socket, before) do
    update(socket, :dates_version, fn versions, %{record: record} ->
      Map.new(versions, fn {field, version} ->
        {field,
         if(Map.get(before, field) == Map.get(record, field), do: version, else: version + 1)}
      end)
    end)
  end

  # A `save` of the current editor generation.
  defp save_form(params, all, socket) do
    socket =
      socket
      |> cancel_autosave_timer()
      |> take_change_note(all)

    params = posted_form(params, socket)

    case begin_cascade(socket, {:save, params}) do
      {:started, socket} -> {:noreply, socket}
      {:none, socket} -> save_params(socket, params)
    end
  end

  # What the page posts for a custom field that was hidden from the editor since
  # it was opened (made private, or their role's read access narrowed): the write
  # would be refused over it. The input goes too. Judged by the field alone,
  # never by its value.
  defp leave_out_hidden(params, socket) do
    record = socket.assigns.record
    opts = [actor: socket.assigns.actor, tenant: record.org_id]
    hidden = ContentCopy.hidden_custom_fields(record, opts)

    socket =
      if hidden -- socket.assigns.hidden_fields == [],
        do: socket,
        else:
          socket
          |> update(:hidden_fields, &Enum.uniq(&1 ++ hidden))
          |> update(:field_definitions, fn shown -> Enum.reject(shown, &(&1.name in hidden)) end)

    {params |> drop_custom_fields(hidden) |> keep_unknown_audience(record), socket}
  end

  # An audience this release doesn't know (a newer release's, or one taken out
  # of the configured list, #3508), left as it is by a change or a save that
  # didn't choose another: the select offers it by its stored text, the column
  # refuses that text as input, and a write names only what it is given.
  defp keep_unknown_audience(%{"audience" => audience} = params, %{
         audience: %KilnCMS.Types.UnknownAtom{value: audience}
       }),
       do: Map.delete(params, "audience")

  defp keep_unknown_audience(params, _record), do: params

  defp drop_custom_fields(%{"custom_fields" => %{} = custom} = params, names),
    do: %{params | "custom_fields" => Map.drop(custom, names)}

  defp drop_custom_fields(params, _names), do: params

  # What the browser posted for the form, as the form takes it.
  #
  # The columns children live in socket state (they aren't bound form inputs);
  # re-inject them so a keystroke's partial params can't wipe the nested tree.
  # GEO item rows (faq/how_to, #357) ARE bound inputs, but arrive as indexed
  # maps — normalize them to the lists their {:array, :map} fields cast.
  # First, a map or list posted into a string field reads as no value (#3643).
  defp posted_form(params, socket) do
    params
    |> StringParams.normalize(socket.assigns.form, socket.assigns.field_definitions)
    |> reconcile_blocks(socket.assigns.form)
    |> inject_children(socket.assigns.block_children)
    |> inject_rich_bodies(socket.assigns.rich_bodies)
    |> normalize_item_rows()
    |> merge_tag_params(socket)
    |> drop_blank_related(socket)
    |> ReferenceValues.normalize(socket.assigns.field_definitions)
    |> CompositeParams.normalize(socket.assigns.field_definitions)
    |> GroupRows.normalize(socket.assigns.field_definitions)
    |> FlexibleItems.normalize(socket.assigns.field_definitions)
  end

  # A `validate` of the current editor generation.
  defp validate_form(params, event, socket) do
    {params, socket} = leave_out_hidden(params, socket)
    params = posted_form(params, socket)
    {params, socket} = sync_slug(params, event["_target"], socket)

    socket =
      socket
      |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
      |> keep_typed_for_cascade(params)

    broadcast_preview(socket)
    {:noreply, mark_dirty(socket, dirty_scope(event["_target"]))}
  end

  # The form as the page held it when the line dropped, replayed to the process
  # that answered the reconnect (#3972). That one has only the saved record, so
  # it depends on what the page had unsaved, and on whether the record is still
  # the one the page was based on. A page that can't say what it had unsaved
  # counts every value that is not the record's:
  #
  # | The page | The replay |
  # |---|---|
  # | Nothing unsaved | ignored |
  # | Unsaved, with the values the record has | ignored: they were saved |
  # | Unsaved, same record | applied as if typed now: it saves as usual |
  # | Unsaved only where the caret is, newer record | ignored, so the rest shows the new record |
  # | Unsaved, newer record; or it was in conflict | applied and held under the conflict banner |
  #
  # Where the caret is, the browser keeps the text and sends it by itself
  # (assets/js/form_focus.js). Held, because every input goes with the replay:
  # saving it would undo the other person's change.
  #
  # Known and accepted: when the old process saved without the page hearing of
  # it, and more was typed after that, the newer record passes for someone
  # else's and the page gets a banner it did not need.
  #
  # The text of a record that no longer opens is out of reach here: the page
  # has left the editor by then.
  #
  # This process's own page sends the form again too, after a time in which
  # nothing was taken in (`resend_event/1`). It is the later state of the form
  # held here, so it is taken as it is, text that is back at the saved value
  # included; and the panels are still open. With nothing unsaved here or there
  # nothing is taken: a value nobody touched can differ from the record's, as
  # the browser changes line breaks.
  defp recover_form(socket, %{"form" => params} = event, list) do
    names = UnsavedList.form_names(list)

    socket =
      if only?(names, []) and list.texts == %{} and nothing_to_take_back?(event, socket),
        do: socket,
        else: replay(socket, params, event, list, names)

    socket
    |> assign(:replayed?, true)
    |> take_change_note(event)
    |> tell_not_replayed(params, list, names, own_page?(event, socket))
  end

  defp nothing_to_take_back?(event, %{assigns: assigns} = socket) do
    not own_page?(event, socket) or
      (assigns.save_state == :saved and not assigns.settings_dirty? and
         not page_in_conflict?(event, socket, MapSet.new()))
  end

  defp own_page?(event, %{assigns: %{form_nonce: nonce}}),
    do: stamp_nonce(event["_form_version"]) == nonce

  defp own_form?(event, socket),
    do: own_page?(event, socket) and not stale_form?(event, socket)

  # Another process's page, or this one's that knows of a conflict nobody told
  # this process of (`FormFocus`).
  defp page_in_conflict?(event, socket, names) do
    if own_page?(event, socket),
      do: not socket.assigns.conflict and String.ends_with?(event["_form_version"], "-"),
      else: stale_conflict?(event, socket) and names != :all
  end

  defp replay(socket, params, event, list, names) do
    replayed = put_replayed(socket, params, event, list, names)

    cond do
      page_in_conflict?(event, socket, names) -> hold_replayed(replayed, event)
      own_form?(event, socket) -> mark_replayed(replayed, names)
      same_as_saved?(replayed) -> socket
      not stale_form?(event, socket) -> mark_replayed(replayed, names)
      only?(names, [list.focused]) and list.texts == %{} -> socket
      true -> hold_replayed(replayed, event)
    end
  end

  # Are the unsaved names (`UnsavedList.form_names/1`) just these?
  defp only?(:all, _these), do: false
  defp only?(names, these), do: MapSet.equal?(names, MapSet.new(these))

  defp put_replayed(socket, params, event, list, names) do
    children = if own_page?(event, socket), do: :all, else: names
    socket = socket |> stage_children(event["col_child"], children) |> stage_texts(list.texts)
    {params, socket} = leave_out_hidden(params, socket)

    params =
      params |> keep_prose(socket.assigns.form) |> drop_withheld(socket) |> posted_form(socket)

    {params, socket} = sync_slug(params, slug_change(names, socket), socket)

    socket
    |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
    # The picked featured image's row is resolved from the form's value.
    |> refresh_featured_media()
  end

  defp stage_children(socket, posted, names) when is_map(posted) do
    for {block_id, children} when is_map(children) <- posted,
        {child_id, fields} when is_map(fields) <- children,
        {field, value} <- fields,
        names == :all or "col_child[#{block_id}][#{child_id}][#{field}]" in names,
        reduce: socket do
      socket -> stage_nested_field(socket, block_id, child_id, field, value)
    end
  end

  defp stage_children(socket, _none, _names), do: socket

  # The documents of the rich-text blocks with something unsaved in them.
  defp stage_texts(socket, texts) do
    blocks = for %{"id" => id} <- full_blocks_input(socket.assigns.form), do: id

    bodies =
      for {id, doc} <- texts, id in blocks, into: socket.assigns.rich_bodies do
        {id, KilnCMS.Blocks.PortableText.from_tiptap(doc)}
      end

    assign(socket, :rich_bodies, bodies)
  end

  # A rich-text block's hidden HTML copy is only as new as the last save the
  # page heard of.
  defp keep_prose(%{"blocks" => %{} = blocks} = params, form) do
    prose =
      for %{"id" => id, "legacy_html" => html} <- full_blocks_input(form),
          into: %{},
          do: {id, html || ""}

    blocks =
      Map.new(blocks, fn
        {index, %{"id" => id} = block} when is_map_key(prose, id) ->
          {index, Map.put(block, "legacy_html", prose[id])}

        entry ->
          entry
      end)

    %{params | "blocks" => blocks}
  end

  defp keep_prose(params, _form), do: params

  # Which change the slug follows (`sync_slug/3`): the person's own, else that
  # of a field it is made from.
  defp slug_change(:all, _socket), do: nil

  defp slug_change(names, socket) do
    paths = Enum.map(names, &name_path/1)

    if ["form", "slug"] in paths,
      do: ["form", "slug"],
      else: Enum.find(paths, &(&1 in socket.assigns.slug_targets))
  end

  # `form[title]` as LiveView's `_target` has it.
  defp name_path(name), do: String.split(name, ["[", "]"], trim: true)

  # Unsaved from here on, as if typed now. Only what is not the record's: the
  # page may list what the old process saved. A value that doesn't fit is not
  # among those, so then the page's word counts too.
  defp mark_replayed(%{assigns: %{form: form}} = socket, names) do
    broadcast_preview(socket)
    listed = if form.source.valid?, do: [], else: listed_paths(names)

    socket
    |> unsaved_fields()
    |> Enum.map(&["form", &1])
    |> Enum.concat(listed)
    |> Enum.map(&dirty_scope/1)
    |> Enum.uniq()
    |> Enum.reduce(socket, &mark_dirty(&2, &1))
  end

  defp listed_paths(:all), do: [["form", "blocks"]]
  defp listed_paths(names), do: Enum.map(names, &name_path/1)

  # On screen and to copy from, but not saved. The page may go on posting under
  # its old stamp for a while (`from_held_page?/2`).
  defp hold_replayed(socket, event) do
    broadcast_preview(socket)

    socket
    |> update(:recovered_from, &[stamp_nonce(event["_form_version"]) | &1])
    |> flag_conflict()
    |> refresh_preview()
  end

  # Whether the form, with the replay in it, is the record as saved.
  defp same_as_saved?(%{assigns: %{form: form}} = socket),
    do: form.source.valid? and unsaved_fields(socket) == []

  # The fields whose value in the form is not the record's.
  defp unsaved_fields(%{assigns: %{form: form, record: record}}) do
    %{attributes: attributes, arguments: arguments} = form.source.source
    view = WorkingCopy.view(record)
    links = saved_links(record)

    fields =
      for {field, value} <- attributes,
          not same_value?(record.__struct__, field, value, Map.get(view, field)),
          do: field

    linked =
      for {argument, value} <- arguments,
          not same_argument?(links, to_string(argument), value),
          do: argument

    Enum.map(fields ++ linked, &to_string/1)
  end

  # The linked ids under the argument that sets them all. Only related content
  # has an order.
  defp saved_links(record) do
    for {argument, relationship} <- WorkingCopy.held_relationships(record.__struct__),
        linked = Map.get(record, relationship),
        is_list(linked),
        into: %{},
        do: {to_string(argument), Enum.map(linked, &to_string(&1.id))}
  end

  # A verb (`merge_tag_params/2`) changes nothing when all it adds is linked, or
  # nothing it removes is.
  defp same_argument?(links, argument, value) do
    ids = value |> List.wrap() |> Enum.map(&to_string/1)

    {verb, name} =
      case argument do
        "add_" <> name -> {:add, name}
        "remove_" <> name -> {:remove, name}
        name -> {:set, name}
      end

    case {verb, links[name]} do
      {_verb, nil} -> value in [nil, false, "", []]
      {:add, linked} -> ids -- linked == []
      {:remove, linked} -> ids -- linked == ids
      {:set, linked} when name == "tag_ids" -> Enum.sort(ids) == Enum.sort(linked)
      {:set, linked} -> ids == linked
    end
  end

  defp same_value?(resource, field, value, saved) do
    key = Atom.to_string(field)
    WorkingCopy.fingerprint(resource, key, value) == WorkingCopy.fingerprint(resource, key, saved)
  end

  # What the page had and this process can't put back, said once: an open card
  # or view, or a half-written comment, whose state went with the old process,
  # and blocks added, removed or moved since the last save. A field of a block
  # that is gone from the record too.
  defp tell_not_replayed(socket, params, list, names, own_page?) do
    %{form: form, block_children: children} = socket.assigns
    now = UnsavedList.structure(form, children)

    ids = MapSet.new(now)

    if (UnsavedList.closed_panel?(list) and not own_page?) or list.structure not in [nil, now] or
         not Enum.all?(Map.keys(list.texts), &(&1 in ids)) or
         (names != :all and Enum.any?(names, &orphaned?(&1, params, ids))),
       do: tell_lost(socket),
       else: socket
  end

  defp tell_lost(socket) do
    put_flash(
      socket,
      :error,
      gettext(
        "The connection dropped before all of your changes were saved, and some could not be restored. Check your text, and any blocks or related items you added, moved or removed."
      )
    )
  end

  defp orphaned?(name, params, now) do
    case Regex.run(~r/\A(?:form\[blocks\]\[(\d+)\]|col_child\[[^\]]+\]\[([^\]]+)\])/, name) do
      [_all, index] ->
        case params do
          %{"blocks" => %{^index => %{"id" => id}}} when id != "" -> id not in now
          _removed_row -> false
        end

      [_all, "", child_id] ->
        child_id not in now

      nil ->
        false
    end
  end

  # A rich-text push (`rich_text_body`/`rich_text_mirror`) of the current
  # editor generation: the body goes into the server-held bodies and the form
  # is re-validated with it.
  defp apply_rich_text_push(socket, doc, params) do
    key =
      case params["id"] do
        id when is_binary(id) and id != "" -> id
        _ -> "idx-#{params["idx"]}"
      end

    body = KilnCMS.Blocks.PortableText.from_tiptap(doc)

    # Sent again after a reconnect, and the replay or a save had it already.
    if IdleSession.resent?(params) and socket.assigns.rich_bodies[key] == body,
      do: socket,
      else: put_rich_body(socket, key, body)
  end

  defp put_rich_body(socket, key, body) do
    rich_bodies = Map.put(socket.assigns.rich_bodies, key, body)

    base = form_params_with_blocks(socket.assigns.form)

    params =
      base
      |> inject_children(socket.assigns.block_children)
      |> inject_rich_bodies(rich_bodies)

    socket
    |> assign(:rich_bodies, rich_bodies)
    |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
    |> broadcast_preview_and_refresh()
    |> mark_dirty(:room_text)
  end

  # The form generation a change or Save was posted under (`_form_version`,
  # #3877) against the one now (`own_generation/2`). The older
  # `_editor_version` alone is a page rendered before the deploy that brought
  # the stamp, and its generation can't be told, so it is stale. Neither is a
  # change that no rendered form posted (a new document's first title), and
  # counts as current.
  defp stale_form?(%{"_form_version" => stamp}, %{assigns: assigns}),
    do: own_generation(stamp, assigns) != assigns.form_version

  defp stale_form?(%{"_editor_version" => _}, _socket), do: true
  defp stale_form?(_event, _socket), do: false

  # Whether a change comes from another process's page that was in conflict: its
  # stamp names no saved content (`form_stamp/4`).
  defp stale_conflict?(%{"_form_version" => stamp} = event, socket) when is_binary(stamp),
    do: String.ends_with?(stamp, "-") and stale_form?(event, socket)

  defp stale_conflict?(_event, _socket), do: false

  # Whether a change comes from the page whose replay this process holds in
  # conflict (#3972). LiveView can hold the patch with the new stamp back for as
  # long as the person types, and nothing here is saved, so the form takes it.
  defp from_held_page?(event, %{assigns: assigns}) do
    nonce = stamp_nonce(event["_form_version"])
    assigns.conflict and is_binary(nonce) and nonce in assigns.recovered_from
  end

  defp stamp_nonce(stamp) when is_binary(stamp), do: stamp |> String.split("-") |> hd()
  defp stamp_nonce(_none), do: nil

  # Which rendering of the form a page holds: the process and generation it
  # came from, and the saved content that was built from.
  #
  # In a conflict that last part is left empty, which no other process takes
  # for its own (`own_generation/2`). The form may have been rebuilt from the
  # other person's save already, so the next process would mount from the very
  # same content, while the inputs still hold this person's text over it. The
  # banner goes with this process, so the page has to carry that much itself.
  # Between the rebuild and the banner the page empties it on its own
  # (`FormFocus` in form_focus.js).
  defp form_stamp(nonce, version, _record, true = _conflict), do: "#{nonce}-#{version}-"

  defp form_stamp(nonce, version, record, false),
    do: "#{nonce}-#{version}-#{saved_digest(record)}"

  # The generation of this process's form a stamp stands for, or `nil`.
  #
  # After a reconnect the page goes on posting under the old process's stamp
  # for as long as LiveView holds the form's patches back, seconds under steady
  # typing. What that page was based on matters, not who rendered it: if it is
  # what this process mounted from, nobody saved in between, and the page is a
  # later state of the form this process began with, its generation 0. A change
  # from it then also brings what the old process held unsaved. Not compared
  # with the record as it is now: this session's own saves move that, and a
  # rebuild may not have.
  #
  # A save the old process made and the page never heard of counts as someone
  # else's here: refused, with the typing still on screen. The page can tell for
  # the field it is in, and sends that one on under this process's stamp
  # (`carryFocusedValue` in form_focus.js); the replay of the whole form is
  # `recover_form/3`.
  defp own_generation(stamp, assigns) when is_binary(stamp) do
    %{form_nonce: nonce, mounted_from: mounted_from} = assigns

    case String.split(stamp, "-") do
      [^nonce, version, _saved] -> with {version, ""} <- Integer.parse(version), do: version
      [_other, _version, ^mounted_from] -> 0
      _unknown -> nil
    end
  end

  defp own_generation(_malformed, _assigns), do: nil

  # The saved content a form is built from, which is what a rebuild compares
  # (`content_side/1`). Not `lock_version`: some writes change the content and
  # leave that alone (a resolved embed, a computed or converted field, a
  # transition that folds in the working copy).
  defp saved_digest(record) do
    {title, blocks, {settings, links, passphrase}} = content_side(record)
    resource = record.__struct__

    settings
    |> Map.merge(%{title: title, blocks: blocks})
    |> Map.new(fn {field, value} ->
      {field, WorkingCopy.fingerprint(resource, Atom.to_string(field), value)}
    end)
    |> then(&:erlang.term_to_binary({record.id, &1, links, passphrase}, [:deterministic]))
    |> then(&:crypto.mac(:hmac, :sha256, saved_digest_key(), &1))
    |> binary_part(0, 8)
    |> Base.encode16(case: :lower)
  end

  # Keyed, since the record can hold what the page does not show this person (a
  # private field, the passphrase's fingerprint), which a plain hash would let
  # them test guesses at. The same on every node, for a reconnect to another.
  defp saved_digest_key,
    do:
      Plug.Crypto.KeyGenerator.generate(Vault.secret_key_base(), "kiln editor saved content v1",
        cache: Plug.Crypto.Keys
      )

  # A version stamp sent with a rich-text push — the host's
  # `data-editor-version` — against the editor generation now. No stamp at all
  # is a page still running older JavaScript or markup, and counts as current;
  # a stamp of any other shape is not one this editor rendered, and is not
  # trusted.
  defp stale_editor_version?(nil, _socket), do: false

  defp stale_editor_version?(version, socket) when is_binary(version),
    do: version != Integer.to_string(socket.assigns.editor_version)

  defp stale_editor_version?(version, socket) when is_integer(version),
    do: version != socket.assigns.editor_version

  defp stale_editor_version?(_malformed, _socket), do: true

  # Whether a rich-text push comes from a page this process can't go on from.
  # Within a session the editor's own generation decides: a rebuild under
  # collaboration moves the form's and leaves the editors be. Except from a page
  # that knows of a conflict this process does not (`FormFocus`). No stamp is
  # older JavaScript.
  defp stale_text?(%{"_form_version" => stamp} = params, %{assigns: assigns} = socket) do
    cond do
      from_held_page?(params, socket) -> false
      stamp_nonce(stamp) != assigns.form_nonce -> stale_form?(params, socket)
      true -> String.ends_with?(stamp, "-") and not assigns.conflict
    end
  end

  defp stale_text?(_params, _socket), do: false

  # Not `mark_dirty/1`: nothing of the edit reached the form, so there is
  # nothing to save.
  defp drop_stale_edit(socket) do
    put_flash(
      socket,
      :error,
      gettext(
        "This content was reloaded while your last edit was on its way, so that edit was not applied. Check the field or text block you were editing."
      )
    )
  end

  # Rewrite the picker's ticks into the merge verbs (#638).
  #
  # No create branch, because this LiveView has none: `for_update/3` is its only
  # form constructor (content is created elsewhere and edited here). That
  # matters, because `:create` rejects the verbs outright — it has nothing to
  # merge against — so a create path added later has to come back through here
  # rather than inherit this by accident.
  #
  # `tag_ids` is the COMPLETE set, so submitting it means "these are the only
  # tags" — and a checkbox that was never rendered was never submitted, so
  # narrowing a tag group's content types silently stripped tags off existing
  # content on the next Save. That is what the "Also attached" rescue section,
  # the hidden `""` sentinel and `normalize_tag_ids/1` all existed to work
  # around; #636 gave the resource `add_tag_ids`/`remove_tag_ids`, and this is
  # the caller finally using them.
  #
  # The diff is taken against what the server chose to RENDER, not against the
  # record's current tags:
  #
  #   * `remove` is rendered-minus-ticked. A tag with no checkbox cannot appear
  #     here, which is exactly the property that was missing — it survives
  #     instead of being detached by omission.
  #   * `add` is every ticked id, not ticked-minus-attached. `:append` is
  #     `on_match: :ignore`, so re-adding is free, and diffing against a
  #     possibly-stale `record.tags` would drop a tick for a tag a collaborator
  #     detached since this page loaded.
  #
  # Deriving `rendered` server-side rather than posting it as a hidden field is
  # also what bounds the blast radius: a forged payload can only tick ids, and
  # what may be *removed* stays whatever this server put on the page.
  #
  # An all-unchecked group now submits no `tag_ids` key at all and needs none —
  # `ticked` is empty, so every rendered tag lands in `remove`. That is the
  # sentinel's whole job, done by the diff instead.
  # NB this is not idempotent, and must only ever see BROWSER params. It
  # consumes `tag_ids`, so a second pass over its own output reads as "nothing
  # ticked" and removes everything the first pass just added — which is exactly
  # what happened when autosave (which forwards the *form's* params, already
  # rewritten by `validate`) also called it. Autosave therefore does not, and
  # "a section already on screen stays closed once its tag is saved" is the test
  # that catches it coming back.
  #
  # An earlier version guarded that with a shape check — "if it already has the
  # verbs, pass it through". That was worse than useless: it also let a crafted
  # payload post its own `remove_tag_ids` and skip the rewrite entirely, which
  # is precisely the bound this function exists to impose.
  defp merge_tag_params(params, socket) do
    ticked = ticked_tag_ids(params)
    ticked_set = MapSet.new(ticked)

    # `rendered` is every tag the picker put a checkbox on, precomputed in
    # `refresh_tag_index/1`. `tag_picker/1` renders the sections and nothing
    # else (an empty `sections` renders no controls at all), so it is the
    # rendered set exactly — which has to be true rather than approximately
    # true, because it is the ceiling on what this save may detach.
    removed =
      socket.assigns.tag_index.rendered
      |> Enum.reject(&MapSet.member?(ticked_set, &1))

    params
    |> Map.delete("tag_ids")
    |> Map.put("add_tag_ids", ticked)
    |> Map.put("remove_tag_ids", removed)
  end

  # Blanks are dropped, and that is not the old sentinel coming back: nothing
  # renders a `""` any more, so the only way one arrives is a page that was
  # loaded before this deployment and submitted after it. Reading it as an id
  # would fail the uuid cast and turn a routine save into an error the editor
  # cannot act on; reading it as "nothing ticked" is what that page meant.
  defp ticked_tag_ids(params) do
    params
    |> Map.get("tag_ids", [])
    |> List.wrap()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 == ""))
  end

  # The media id currently on an image block sub-form, if any.
  defp media_id_of(bf), do: bf[:media_id].value

  # Closing the drawer abandons its uploads still in flight: a file finishing
  # after the drawer is gone would have nothing to land on.
  defp reset_picker(socket) do
    socket
    |> cancel_picker_uploads()
    |> update(:picker_session, &(&1 + 1))
    |> assign(:picking, nil)
    |> assign(:picked, [])
    |> assign(:media_query, "")
    |> assign(:picker_media, nil)
    |> assign(:picker_tab, :library)
    |> assign(:file_picking, nil)
    |> assign(:file_query, "")
    |> assign(:picker_files, nil)
    |> assign(:av_picking, nil)
    |> assign(:av_query, "")
    |> assign(:picker_av, nil)
  end

  # A finished entry is skipped: the one being consumed right now (a pick
  # routed from `handle_picker_image_progress/3` closes the drawer) still
  # stands in the socket's list, but its upload channel is already gone.
  defp cancel_picker_uploads(%{assigns: %{uploads: %{picker_images: conf}}} = socket) do
    conf.entries
    |> Enum.reject(& &1.done?)
    |> Enum.reduce(socket, &cancel_upload(&2, :picker_images, &1.ref))
  end

  defp cancel_picker_uploads(socket), do: socket

  # ── AI-assisted SEO drafting (#60) ────────────────────────────────────────

  # The projection handed to the generator, built from the *live* form so an
  # unsaved draft can be described. `preview_block_maps/1` already gives the
  # editor's current typed blocks, including unsaved rich-text bodies.
  defp seo_document(socket) do
    form = socket.assigns.form

    KilnCMS.Seo.Document.new(%{
      title: AshPhoenix.Form.value(form, :title),
      excerpt: socket.assigns.has_excerpt && AshPhoenix.Form.value(form, :excerpt),
      blocks: preview_block_maps(form),
      # The *record's* locale, not the admin UI's — otherwise a French page
      # gets English metadata because the editor was browsing in English.
      locale: AshPhoenix.Form.value(form, :locale),
      content_type: socket.assigns.content_type.label,
      seo_title: AshPhoenix.Form.value(form, :seo_title),
      seo_description: AshPhoenix.Form.value(form, :seo_description),
      seo_keywords: AshPhoenix.Form.value(form, :seo_keywords)
    })
  end

  defp load_link_suggestions(socket) do
    record = socket.assigns.record
    # Paths the body already links to, so we don't suggest a link that's there.
    linked = socket.assigns.seo_body_stats.internal_link_paths
    # `user_id`, not `actor`: the suggestion set itself is identical for every
    # actor (#869, see below) — this is only the `KilnCMS.LLM.Budget`
    # per-caller bucket for `suggest/2`'s semantic leg, same as `actor.id` for
    # `load_content_intel/1` below (#1076).
    actor_id = socket.assigns.actor && socket.assigns.actor.id

    socket
    |> assign(:seo_links_loading?, true)
    |> start_async(:seo_links, fn ->
      # No actor/tenant: `suggest/2` scopes to `record`'s own org and the
      # published/`:public` delivery boundary, so it is identical for every actor
      # (#869).
      KilnCMS.Seo.Links.suggest(record, exclude_paths: linked, user_id: actor_id)
    end)
  end

  # ── Content intelligence (#339) ────────────────────────────────────────────

  defp load_content_intel(socket) do
    # Plain data only into the task, never the socket or the form: both are
    # stale the moment an autosave rebuilds them. `record` is refreshed on every
    # autosave, so the neighbour queries run against saved content — a passage
    # typed since the last save isn't indexed yet either way.
    record = socket.assigns.record
    version = socket.assigns.editor_version
    # The actor is not optional here. Near-duplicates span every workflow state
    # and audience, and the taxonomy read has to agree with the tag picker's —
    # a suggestion for a tag this editor's picker doesn't list is an Add button
    # with no checkbox to tick.
    actor = socket.assigns.actor
    # `user_id`, not `org_id`: both calls take the org bucket key from the
    # record itself (`KilnCMS.Search.Related`'s `"search_embedding"` budget,
    # #1076) — this is only the per-caller half, same as `actor.id` for the
    # SEO panel's `KilnCMS.Seo.draft/2` call above.
    actor_id = actor && actor.id
    failed = socket.assigns.intel_tags_failed

    socket
    |> assign(:intel_loading?, true)
    |> start_async(:content_intel, fn ->
      {version,
       %{
         duplicates: Related.near_duplicates(record, actor: actor, user_id: actor_id),
         # The partial variant, not `suggest_tags/2`: an org with more
         # never-indexed tags than the room left in this editor's embedding
         # window would otherwise be refused on every open — and each refusal
         # still counted against the window the near-duplicate and link
         # suggestions draw on. This indexes what fits and ranks over that.
         tags:
           Related.suggest_tags_partial(record,
             actor: actor,
             user_id: actor_id,
             exclude: failed
           )
       }}
    end)
  end

  # Normalizes a `KilnCMS.Search.Related` result to a displayable list plus the
  # blocking reason, if any — `{:error, reason}` (a `KilnCMS.LLM.Budget` block,
  # #1076) renders as an empty list too, but the second value tells
  # `handle_async(:content_intel, ...)` apart from a genuine "nothing found",
  # and carries enough detail for `intel_error_message/1` to say *why*, the
  # same as `seo_error_message/1` does for the SEO panel's own budget errors.
  defp intel_outcome({:error, reason}), do: {[], reason}
  defp intel_outcome({:ok, %{suggestions: suggestions}}), do: {suggestions, nil}
  defp intel_outcome(list) when is_list(list), do: {list, nil}

  # The index half of `Related.suggest_tags_partial/2`'s answer; a refusal
  # indexed nothing and learned nothing about the taxonomy.
  defp tag_index({:ok, %{unindexed: unindexed, failed: failed}}),
    do: %{unindexed: unindexed, failed: failed}

  defp tag_index(_refused), do: %{unindexed: 0, failed: []}

  # Tick a suggested tag in the form's `tag_ids`, then drop it from the panel.
  #
  # The current selection is read the same way `tag_picker/1` reads it —
  # form value first, persisted tags as the fallback — because a form that has
  # never had its tag group submitted carries no `tag_ids` at all, and putting
  # a one-element list there would submit "these are the only tags", detaching
  # every tag already on the record (#522's failure, from the other direction).
  defp add_suggested_tag(socket, tag_id) do
    suggestions = socket.assigns.intel_tags || []

    cond do
      not Enum.any?(suggestions, &(to_string(&1.tag.id) == tag_id)) ->
        # Not a tag we offered — a replayed or forged event. Ignore it rather
        # than attaching whatever id was pushed.
        socket

      socket.assigns.conflict ->
        put_flash(socket, :error, gettext("Reload the page before changing tags."))

      true ->
        socket
        |> tick_tag(tag_id)
        |> assign(:intel_tags, Enum.reject(suggestions, &(to_string(&1.tag.id) == tag_id)))
    end
  end

  # Tick one tag in the form, exactly as clicking its checkbox would: the
  # suggestion panel and the picker's inline create (#1805) both land here, so
  # a tag chosen either way reaches the entry through the same draft/Save path
  # as a hand-ticked one.
  #
  # The current selection is read the same way `tag_picker/1` reads it — see
  # `add_suggested_tag/2` for why that fallback matters.
  defp tick_tag(socket, tag_id) do
    current =
      socket.assigns.form
      |> selected_tag_ids(socket.assigns.record)
      |> MapSet.to_list()

    # Written back as `tag_ids` and immediately rewritten by
    # `merge_tag_params/2` — leaving `tag_ids` in the form's params
    # beside the verbs would make the next save contradictory, and
    # `MergeArguments` refuses that combination outright rather than
    # resolving it by declaration order.
    params =
      socket.assigns.form
      |> AshPhoenix.Form.params()
      |> Map.drop(["add_tag_ids", "remove_tag_ids"])
      |> Map.put("tag_ids", Enum.uniq(current ++ [tag_id]))
      |> merge_tag_params(socket)

    socket
    |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
    |> mark_dirty(:settings)
  end

  # After an inline tag create (#1805): clear the filter, reload the window
  # with the tag unioned in (the vocabulary is capped — a new "zzz" would
  # otherwise fall past it and be ticked with no checkbox to show for it),
  # open the section it lands in, and tick it.
  defp pick_new_tag(socket, tag) do
    %{actor: actor, current_org: org} = socket.assigns
    id = to_string(tag.id)

    tags =
      actor
      |> load_org_tags(org, "")
      |> Kernel.++([tag])
      |> Enum.uniq_by(& &1.id)

    socket =
      socket
      |> assign(:tag_query, "")
      |> assign(:tags, tags)
      |> refresh_tag_index()

    section =
      Enum.find_value(socket.assigns.tag_index.sections, fn section ->
        Enum.any?(section.tags, &(&1.id == id)) && section.key
      end)

    socket
    |> update(:tag_sections_open, &if(section, do: MapSet.put(&1, section), else: &1))
    |> tick_tag(id)
    # The filter box is `phx-update="ignore"`, so the hook empties it.
    |> push_event("tag-filter-reset", %{})
  end

  # After an inline category create (#1805): add it to the select's options and
  # select it, through `validate` like a pick from the dropdown.
  defp pick_new_category(socket, category) do
    categories =
      (socket.assigns.categories ++ [category])
      |> Enum.uniq_by(& &1.id)
      |> Enum.sort_by(&String.downcase(&1.name))

    params =
      socket.assigns.form
      |> AshPhoenix.Form.params()
      |> Map.put("category_id", to_string(category.id))

    socket
    |> assign(:categories, categories)
    |> assign(:category_draft, nil)
    |> assign(:category_error, nil)
    |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
    |> mark_dirty(:settings)
  end

  # Accept one proposed value into the form.
  #
  # Three guards, none of which the UI alone can provide:
  #
  #   * the collaborative field lock is advisory — a readonly input still
  #     submits — so a disabled button is not a boundary. A replayed event or a
  #     stale DOM reaches here, and without this check it would silently
  #     overwrite whatever a peer is typing.
  #   * a conflicted editor can't save at all, so writing into it would only
  #     bury the suggestion behind a reload.
  #   * params are recomputed from the form *now*, never snapshotted when the
  #     generation started — a 5s call spans two debounced autosaves, after
  #     which the form has been rebuilt with a bumped `lock_version`.
  # Returns `{socket, outcome}` rather than flashing inline: "Use all" applies
  # several fields in one click, and letting each one `put_flash` meant the last
  # write silently overwrote the message about a field that was *skipped* — the
  # author was told keywords applied while a locked title had been dropped.
  defp apply_suggestion(socket, field) do
    value = suggested_value(socket.assigns.seo_drafts, field)

    cond do
      is_nil(value) or value == "" ->
        {socket, :nothing_to_apply}

      socket.assigns.conflict ->
        {socket, :conflict}

      field_locked?(locked_fields(socket), field) ->
        {socket, :locked}

      # Re-checked per card, not just at generation time (#868): the panel is
      # hidden when the grant narrows mid-session, but a queued or replayed
      # `seo_accept` still arrives — and writing the value would schedule an
      # autosave the change then refuses on that exact field.
      not field_granted?(
        socket.assigns.record,
        socket.assigns.actor,
        socket.assigns.current_org,
        field
      ) ->
        {socket, :not_permitted}

      true ->
        params = socket.assigns.form |> AshPhoenix.Form.params() |> Map.put(field, value)
        {params, socket, outcome} = maybe_sync_slug(field, params, socket)

        socket =
          socket
          |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
          |> assign(:seo_dismissed, MapSet.put(socket.assigns.seo_dismissed, field))
          |> mark_dirty(:settings)

        {socket, outcome}
    end
  end

  # The suggestion cards still on screen, in display order.
  defp pending_suggestions(socket) do
    socket.assigns.seo_drafts
    |> suggested_fields()
    |> Enum.reject(&(&1 in socket.assigns.seo_dismissed))
  end

  # One message for the whole click, naming what was skipped and why.
  defp flash_outcomes(socket, outcomes) do
    cond do
      Enum.any?(outcomes, &(elem(&1, 1) == :conflict)) ->
        put_flash(
          socket,
          :error,
          gettext("Reload to resolve the editing conflict before applying suggestions.")
        )

      locked = Enum.filter(outcomes, &(elem(&1, 1) == :locked)) ->
        flash_locked(socket, locked, outcomes)

      true ->
        socket
    end
  end

  defp flash_locked(socket, [], outcomes), do: flash_slug(socket, outcomes)

  defp flash_locked(socket, locked, _outcomes) do
    put_flash(
      socket,
      :info,
      ngettext(
        "Another editor is editing %{fields} right now, so it wasn't applied.",
        "Another editor is editing %{fields} right now, so they weren't applied.",
        length(locked),
        fields: Enum.map_join(locked, ", ", &seo_field_label(elem(&1, 0)))
      )
    )
  end

  defp flash_slug(socket, outcomes) do
    if Enum.any?(outcomes, &(elem(&1, 1) == :slug_pinned)) do
      put_flash(
        socket,
        :info,
        gettext("Keywords applied. The slug was left unchanged because this content is live.")
      )
    else
      socket
    end
  end

  # `seo_keywords` is a slug source (`slug_targets/1`), so *typing* it
  # re-derives the slug. Accepting a suggestion has to make a deliberate
  # choice, because neither "always" nor "never" is right:
  #
  #   * on a draft that has never been published there is no live URL to break,
  #     and not re-deriving would diverge from what typing the same value does;
  #   * on anything published, silently moving a live URL because an AI
  #     proposed a keyphrase would be indefensible — so it's left alone and
  #     the author is told.
  #
  # `sync_slug/3` already no-ops when the author has pinned the slug, so a
  # hand-written slug is safe in both branches.
  defp maybe_sync_slug("seo_keywords", params, socket) do
    record = socket.assigns.record

    if record.state == :draft and is_nil(record.published_at) do
      # Keep `sync_slug/3`'s socket — it carries the `slug_customized?` flag.
      {params, socket} = sync_slug(params, ["form", "seo_keywords"], socket)
      {params, socket, :applied}
    else
      {params, socket, :slug_pinned}
    end
  end

  defp maybe_sync_slug(_field, params, socket), do: {params, socket, :applied}

  defp seo_error_message(:too_short),
    do: gettext("There isn't enough content yet to suggest metadata from.")

  defp seo_error_message(:disabled),
    do: gettext("AI suggestions aren't configured.")

  defp seo_error_message({:site_provider, reason}), do: site_provider_error_message(reason)

  defp seo_error_message({:rate_limited, retry_after_ms}),
    do:
      gettext("Too many suggestions requested. Try again in %{seconds}s.",
        seconds: max(div(retry_after_ms, 1000), 1)
      )

  defp seo_error_message(_reason),
    do: gettext("Couldn't generate suggestions. Please try again.")

  # Content intelligence (#339)'s own version of `seo_error_message/1` above —
  # a separate function because its errors come from `KilnCMS.LLM.Budget` via
  # `KilnCMS.Search.Related` (#1076) rather than `KilnCMS.Seo.draft/2`, so the
  # reason shapes only partially overlap (no `:too_short` or `:disabled` here).
  defp intel_error_message({:rate_limited, retry_after_ms}),
    do:
      gettext("Content intelligence is at its rate limit. Try again in %{seconds}s.",
        seconds: max(div(retry_after_ms, 1000), 1)
      )

  defp intel_error_message(:unattended_disabled),
    do: gettext("Content intelligence isn't available for unattended callers right now.")

  defp intel_error_message(_reason),
    do: gettext("Content intelligence is at its rate limit right now. Please try again shortly.")

  # ── Block-level AI assist (#60) ───────────────────────────────────────────

  # The conflict and field-lock checks are re-run *here*, not just on the
  # button, for the same reason `apply_suggestion/2` and `put_seo_image/2` do
  # it: a stale DOM or a replayed event beats a rendered `disabled`, and
  # "replace" wipes the shared Y.Doc fragment under whoever else is in it.
  defp apply_assist(socket, block_id, mode, suggestion) do
    cond do
      socket.assigns.conflict ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("This content changed elsewhere. Reload before applying suggestions.")
         )}

      assist_block_locked?(socket, block_id) ->
        {:noreply,
         put_flash(socket, :info, gettext("Another editor is editing this block right now."))}

      true ->
        {:noreply,
         socket
         |> push_event("assist:apply", %{
           block_id: block_id,
           mode: mode,
           paragraphs: suggestion.paragraphs
         })
         |> close_assist()
         |> mark_dirty()}
    end
  end

  # Whether a run may start: the feature on, nothing already in flight, the id
  # matching the open panel, and the id naming a rich-text block on this form.
  defp assist_runnable?(socket, block_id) do
    # Same write-authorization boundary as `seo_suggest` (#550): block assist
    # also bills an org LLM run, so read access to the record must not be
    # enough to spend it. Refused server-side, not just hidden.
    # …and the grant, for the same reason `seo_suggest` needs it (#868):
    # assist bills its own budget and writes prose into a block, so a
    # `blocks`-less grant means a billed run whose result the save refuses.
    socket.assigns.assist_enabled? and
      socket.assigns.may_write? and
      socket.assigns.may_assist_blocks? and
      not socket.assigns.assist_running? and
      socket.assigns.assist_block == block_id and
      not is_nil(assist_block_form(socket.assigns.form, block_id))
  end

  # The block's own `body` field is the one a peer locks, so that is the lock
  # this checks — the same field name the rich-text host renders its lock ring
  # from.
  defp assist_block_locked?(socket, block_id) do
    case assist_block_form(socket.assigns.form, block_id) do
      nil ->
        false

      subform ->
        # Built from the sub-form's own name rather than `subform[:body].name`:
        # these come from `AshPhoenix.Form.value/2`, not `inputs_for`, so they
        # are raw `%AshPhoenix.Form{}` structs that Access refuses. Same string
        # either way — it is what the rich-text host renders its lock ring from.
        field_locked?(locked_fields(socket), subform.name <> "[body]")
    end
  end

  # The one **rich-text** sub-form carrying `block_id`.
  #
  # Scoped to the form being edited, so a pushed id can only ever name a block
  # of this record — and to rich text, because that is the only type that
  # renders a panel and mounts a hook to deliver to. Without the type check an
  # image block's id passed every guard: it bought a billed generation over the
  # block's caption, then pushed the result at a `data-block-id` no hook owns,
  # so nothing was inserted and the record was marked dirty anyway.
  defp assist_block_form(form, block_id) do
    case AshPhoenix.Form.value(form, :blocks) do
      forms when is_list(forms) ->
        Enum.find(
          forms,
          &(AshPhoenix.Form.value(&1, :id) == block_id and rich_text_subform?(&1))
        )

      _ ->
        nil
    end
  end

  # The same helper the template gates the panel on, so the two can't disagree.
  defp rich_text_subform?(subform), do: block_type_string(subform) == "rich_text"

  # The projection handed to the generator, built from the *live* form so an
  # unsaved block can be worked on.
  #
  # Only the named block's text is sent. The page's title, excerpt and headings
  # go too — they are what keeps the generated voice consistent with the rest of
  # the page — but no other block's prose does, so a fifty-block page ships one
  # block, not fifty.
  #
  # `BlockText.to_text/1` over the single block, not `Walk.compute/1`: that
  # computes twelve facts (syllables, sentences, link paths, alt-text gaps) and
  # keeps one, and it runs synchronously in the LiveView process before
  # `start_async` — i.e. it blocks the author's own keystrokes. `:text` is
  # literally `BlockText.to_text/1` (see `Kiln.Advisory.Walk.from_typed/1`), so
  # the output is identical.
  defp assist_request(socket, block_id) do
    form = socket.assigns.form

    text =
      form
      |> assist_block_form(block_id)
      |> List.wrap()
      |> Enum.map(&block_full_map/1)
      |> KilnCMS.CMS.BlockText.to_text()

    KilnCMS.Assist.Request.new(%{
      action: socket.assigns.assist_action,
      instruction: socket.assigns.assist_instruction,
      text: text,
      title: AshPhoenix.Form.value(form, :title),
      excerpt: socket.assigns.has_excerpt && AshPhoenix.Form.value(form, :excerpt),
      headings: Enum.map(socket.assigns.seo_body_stats.headings, & &1.text),
      content_type: socket.assigns.content_type.label,
      # The *record's* locale, not the admin UI's — otherwise a French page
      # gets English prose because the editor was browsing in English.
      locale: AshPhoenix.Form.value(form, :locale)
    })
  end

  defp assist_error_message(:too_short),
    do:
      gettext("This block needs at least %{count} characters to work from.",
        count: KilnCMS.Assist.Request.min_text_chars()
      )

  defp assist_error_message(:no_instruction),
    do: gettext("Describe what this section should say, then try again.")

  defp assist_error_message(:disabled), do: gettext("AI assist isn't configured.")

  defp assist_error_message({:site_provider, reason}), do: site_provider_error_message(reason)

  defp assist_error_message(:empty),
    do: gettext("The model returned nothing usable. Try again, or rephrase your instruction.")

  defp assist_error_message({:rate_limited, retry_after_ms}),
    do:
      gettext("Too many requests. Try again in %{seconds}s.",
        seconds: max(div(retry_after_ms, 1000), 1)
      )

  defp assist_error_message(_reason),
    do: gettext("Couldn't generate text. Please try again.")

  # This site's own AI provider (#1557) is on but can't be used. Said plainly,
  # because nothing was sent anywhere and retrying won't help until an admin
  # fixes the setting.
  defp site_provider_error_message(:credentials_unreadable),
    do:
      gettext(
        "This site's AI provider key can't be read, so nothing was sent. A site admin needs to enter it again under Configure → AI provider."
      )

  defp site_provider_error_message(_reason),
    do:
      gettext(
        "This site's AI provider settings couldn't be read, so nothing was sent. Try again in a moment."
      )

  # The editor's assigns for one AI feature on this site, from one resolve.
  defp assign_ai_summary(socket, :seo, summary) do
    socket
    |> assign(:seo_enabled?, summary.enabled?)
    |> assign(:seo_egress?, summary.egress?)
    |> assign(:seo_provider, summary.provider)
  end

  defp assign_ai_summary(socket, :assist, summary) do
    socket
    |> assign(:assist_enabled?, summary.enabled?)
    |> assign(:assist_egress?, summary.egress?)
    |> assign(:assist_provider, summary.provider)
  end

  # Write `seo_image` from a server-side action (picker / featured-image copy).
  #
  # The advisory field lock is re-checked *here*, not just on the button: the
  # lock makes the input readonly but readonly inputs still submit, so a write
  # that bypassed this would silently clobber whatever a peer is typing. A
  # stale DOM or replayed event beats the disabled attribute; it doesn't beat
  # this.
  defp put_seo_image(socket, url) do
    cond do
      # Shared across locales and this is a translation (#1860): the save
      # would be refused, so the picker does not stage it.
      shared_locked?(socket, :seo_image) ->
        socket

      field_locked?(locked_fields(socket), "seo_image") ->
        put_flash(
          socket,
          :info,
          gettext("Another editor is editing the social image right now.")
        )

      true ->
        params = AshPhoenix.Form.params(socket.assigns.form) |> Map.put("seo_image", url)

        socket
        |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
        |> mark_dirty(:settings)
    end
  end

  # A record attribute this type shares across locales, on a translation
  # (#1327): read-only here, and a write to it is refused (#1860).
  defp shared_locked?(socket, attribute) do
    case socket.assigns[:localization] do
      nil -> false
      loc -> KilnCMSWeb.ContentEditor.Localization.locked?(loc, {:attribute, attribute})
    end
  end

  # The tags or related content, when this type shares them across locales
  # and the record is a translation (#1859): read-only here, and a write that
  # changes them is refused (#1860).
  defp shared_link_locked?(socket, link) do
    case socket.assigns[:localization] do
      nil -> false
      loc -> KilnCMSWeb.ContentEditor.Localization.locked?(loc, {:relationship, link})
    end
  end

  # The featured image's URL, resolved through the picker window first and only
  # then the database — the window holds the most recent items, so the common
  # case costs no query, while an older featured image still resolves.
  defp featured_image_url(socket) do
    case AshPhoenix.Form.value(socket.assigns.form, :featured_image_id) do
      nil -> nil
      id -> media_url(socket, to_string(id))
    end
  end

  # The featured image's `@media`-shaped row, for the Settings tab's field
  # (`featured_image_field/1`), resolved like `media_url/2`: the picker window
  # first, then the database. The window holds only the `@max_media` most
  # recent images, so on a large library an older featured image is not in it,
  # and a lookup in the window alone showed "None selected" with no Remove
  # link for a record that has one. Refreshed wherever the featured image can
  # change: a record assign (mount, reload, restore), a pick, a clear.
  defp refresh_featured_media(socket) do
    row =
      case AshPhoenix.Form.value(socket.assigns.form, :featured_image_id) do
        id when id in [nil, ""] -> nil
        id -> resolve_media_row(socket, to_string(id))
      end

    assign(socket, :featured_media, row)
  end

  defp resolve_media_row(socket, id) do
    case Enum.find(socket.assigns.media, &(to_string(&1.id) == id)) do
      %{} = row ->
        row

      nil ->
        case CMS.get_media_item(id,
               actor: socket.assigns.actor,
               tenant: socket.assigns.current_org
             ) do
          {:ok, item} -> media_row(item)
          _ -> nil
        end
    end
  end

  defp media_url(socket, id) do
    case Enum.find(socket.assigns.media, &(to_string(&1.id) == id)) do
      %{url: url} ->
        url

      nil ->
        case CMS.get_media_item(id,
               actor: socket.assigns.actor,
               tenant: socket.assigns.current_org
             ) do
          {:ok, %{url: url}} -> url
          _ -> nil
        end
    end
  end

  # The org's tags (loaded at mount) unioned with the ones this record actually
  # carries (refreshed on every autosave), deduplicated by id and preserving the
  # org order so the sections still sort as before. A record tag missing from
  # the org list is one attached since mount — without it the picker can't
  # render its checkbox, and an unrendered checkbox is a silent detach (#522).
  defp all_pickable_tags(org_tags, record_tags) do
    known = MapSet.new(org_tags, & &1.id)
    org_tags ++ Enum.reject(record_tags, &MapSet.member?(known, &1.id))
  end

  # Bucket the org's tags into the picker's sections.
  #
  # A group applies to this content type when its `content_types` is empty
  # ("every type") or names `kind`. Non-applicable groups are hidden — EXCEPT
  # for tags already on the record, which are collected into a trailing
  # "Also attached" section.
  #
  # That section used to be load-bearing: tags were written with
  # `manage_relationship(:tag_ids, :tags, type: :append_and_remove)`, so a
  # checkbox that was not rendered was not submitted and the link was *removed*
  # — and without this section, narrowing a group's content types silently
  # stripped tags off existing content on the next Save.
  #
  # Since #638 the picker submits `add_tag_ids`/`remove_tag_ids` diffed against
  # what it rendered, so an unrendered tag simply survives and the section is no
  # longer holding anything up. It stays for the two things it was always also
  # doing, which are worth keeping on their own: telling an editor that a tag
  # from a group scoped elsewhere is on this item, and giving them a control to
  # take it off. Note the consequence of keeping the checkboxes — these tags ARE
  # rendered, so unticking one does now remove it, which is the point.
  defp tag_sections(tags, groups, kind, attached) do
    kind = to_string(kind)
    known_ids = MapSet.new(groups, & &1.id)
    applicable = Enum.filter(groups, &applies_to?(&1, kind))
    applicable_ids = MapSet.new(applicable, & &1.id)
    by_bucket = Enum.group_by(tags, &bucket_for(&1, known_ids, applicable_ids))

    grouped =
      Enum.map(applicable, fn group ->
        section({:group, group.id}, group.name, Map.get(by_bucket, {:group, group.id}, []))
      end)

    ungrouped = section(:ungrouped, gettext("Ungrouped"), Map.get(by_bucket, :ungrouped, []))

    # Out-of-scope groups contribute only what the record ALREADY carries.
    # Keyed on `attached` (the persisted set) rather than `selected` (the live
    # ticks): keying on the latter meant unchecking a tag here emptied the
    # section, `Enum.reject` deleted it, and there was no control left to undo
    # with. Still true and still the reason — and now doubly so, because the
    # removal diff is taken against what was rendered: a control that vanishes
    # mid-edit would take its tag out of `remove_tag_ids` and quietly cancel the
    # detach the editor just asked for.
    orphaned_tags =
      by_bucket
      |> Map.get(:out_of_scope, [])
      |> Enum.filter(&(to_string(&1.id) in attached))

    orphaned =
      section(
        :out_of_scope,
        gettext("Also attached"),
        orphaned_tags,
        gettext("Already on this item, from a group scoped to other content types.")
      )

    Enum.reject(grouped ++ [ungrouped, orphaned], &(&1.tags == []))
  end

  # Which section a tag belongs in. A `tag_group_id` that resolves to no loaded
  # group — a dangling pointer, or one written across tenants (the FK has no
  # org component) — falls back to "Ungrouped" rather than vanishing. That was
  # originally about data loss (an unsubmitted checkbox was a detach); since
  # #638 it is about reach: a tag with no control cannot be *removed*, so
  # vanishing would strand it on the record with no way to take it off.
  defp bucket_for(%{tag_group_id: nil}, _known_ids, _applicable_ids), do: :ungrouped

  defp bucket_for(%{tag_group_id: id}, known_ids, applicable_ids) do
    cond do
      MapSet.member?(applicable_ids, id) -> {:group, id}
      MapSet.member?(known_ids, id) -> :out_of_scope
      true -> :ungrouped
    end
  end

  defp applies_to?(%{content_types: []}, _kind), do: true
  defp applies_to?(%{content_types: types}, kind) when is_list(types), do: kind in types
  defp applies_to?(_group, _kind), do: true

  # `key` identifies the section across re-renders (the label is translated and
  # a group's name is editable, so neither is stable) — `@open_sections` is a
  # set of these, and `tag_section_id/1` turns one into the DOM id.
  defp section(key, label, tags, note \\ nil) do
    %{key: key, label: label, tags: Enum.map(tags, &tag_view/1), note: note}
  end

  # The projection the template renders. `id` is stringified and `filter` is
  # downcased HERE rather than in the markup, because the section list is built
  # once per record change while the markup is rebuilt on every keystroke —
  # `String.downcase/1` per tag per render was the whole reason this exists.
  defp tag_view(tag), do: %{id: to_string(tag.id), name: tag.name, filter: downcase(tag.name)}

  defp downcase(name) when is_binary(name), do: String.downcase(name)
  defp downcase(_name), do: ""

  # Which sections the picker renders expanded — a section carrying a tag the
  # record already has starts open, so what's on the item is visible without
  # clicking through every group.
  #
  # Deliberately NOT re-derived per render (#523). `open` was `selected_count >
  # 0` on every patch, and `app.js`'s app-wide <details> preservation only holds
  # the editor's own toggle while the *server-rendered* value is unchanged — so
  # unticking a group's last tag flipped that value true→false, the guard was
  # skipped, and the section folded shut under the cursor, hiding the siblings
  # they were about to click.
  #
  # So a section is judged EXACTLY ONCE: the first time it renders, when there
  # is no editor toggle to overrule. `@sections` is rebuilt from the reloaded
  # `record.tags` on every save, so that isn't only at mount — a section can
  # appear mid-session, most importantly "Also attached", which surfaces a tag a
  # collaborator hung off an out-of-scope group (#522) precisely so it can be
  # seen and undone before the next `append_and_remove` save, and which arriving
  # collapsed would undercut. After that first render the attribute is the
  # editor's (and the filter hook's), in both directions, for the session.
  defp refresh_tag_index(socket) do
    %{tags: tags, tag_groups: groups, kind: kind, record: record} = socket.assigns
    attached = record.tags |> current_ids() |> MapSet.new(&to_string/1)
    seen = socket.assigns.tag_sections_seen

    # `@tags` is loaded once at mount and never refreshed, but `record.tags` is
    # (every autosave's `fetch!`). So a tag created and attached after mount — a
    # collaborator, another tab — is in `record.tags` but not `@tags`, renders
    # no checkbox, and the next save submits `tag_ids` without it, which
    # `append_and_remove` reads as "detach me" (#522). Build from the union of
    # the two so every attached tag always has a control; the sections and the
    # empty-state guard both key on it, not on the stale `@tags` alone.
    pickable = all_pickable_tags(tags, record.tags)
    sections = tag_sections(pickable, groups, kind, attached)

    # Judged against what is PERSISTED, not what is ticked — see the template.
    counted = with_counts(sections, attached)

    fresh =
      for section <- counted,
          not MapSet.member?(seen, section.key),
          section.selected_count > 0,
          into: MapSet.new(),
          do: section.key

    socket
    # `rendered` is stamped here for the same reason `tag_view/1` downcases
    # here: the section list is built once per record change, and the thing
    # that reads this runs on every keystroke (`validate` rewrites the tag
    # params on each one). Walking every section's tags per keystroke to
    # rebuild a set that only changes with the record is the exact cost this
    # module already refuses to pay elsewhere.
    |> assign(:tag_index, %{
      sections: sections,
      pickable?: pickable != [],
      # `tag_view/1` already stringified the ids, so this is comparable to the
      # form params without further coercion.
      rendered: MapSet.new(for section <- sections, tag <- section.tags, do: tag.id)
    })
    |> update(:tag_sections_open, &MapSet.union(&1, fresh))
    |> assign(:tag_sections_seen, MapSet.union(seen, MapSet.new(sections, & &1.key)))
  end

  # A three-valued select: "" is `nil` ("use the site default"), and it is a
  # value in its own right rather than a missing one (#818). Anything else
  # unrecognised also reads as `nil`, so a hand-pushed payload lands on the
  # inheriting default rather than silently pinning the task.
  defp tri_state("true"), do: true
  defp tri_state("false"), do: false
  defp tri_state(_other), do: nil

  # Server-side substring search over filename/alt/caption (audit U-M2): finds
  # items beyond the mounted picker window, and matches partial input as the
  # user types (the library's `:search` action is whole-word tsquery, less
  # forgiving for a live picker). %, _ and \ in the input match literally.
  #
  # `kind` filters to the same image/document split the mounted `@media`/
  # `@file_media` lists use (#481) — the image picker must never surface a
  # document it can't render as an `<img>`, and vice versa.
  # The org tag vocabulary for the picker (#1149): three columns, alphabetical,
  # capped. A non-blank `filter` is an `ilike` on the name so tags past the
  # mount window stay reachable; attached tags outside the window are still
  # unioned in by `all_pickable_tags/2`.
  defp load_org_tags(actor, org, filter) do
    query =
      KilnCMS.CMS.Tag
      |> Ash.Query.select([:id, :name, :tag_group_id])
      |> Ash.Query.sort(name: :asc)
      |> Ash.Query.limit(max_tags())

    query =
      case String.trim(filter) do
        "" ->
          query

        text ->
          pattern = "%" <> String.replace(text, ~r/([\\%_])/, "\\\\\\1") <> "%"
          Ash.Query.filter(query, expr(ilike(name, ^pattern)))
      end

    CMS.list_tags!(actor: actor, tenant: org, query: query)
  end

  defp search_media(q, actor, org, kind \\ :image) do
    pattern = "%" <> String.replace(q, ~r/([\\%_])/, "\\\\\\1") <> "%"

    text_filter =
      expr(ilike(filename, ^pattern) or ilike(alt, ^pattern) or ilike(caption, ^pattern))

    CMS.list_media_items!(
      actor: actor,
      tenant: org,
      query: [
        filter: search_kind_filter(kind, text_filter),
        select: search_select(kind),
        sort: [inserted_at: :desc],
        limit: @max_media
      ]
    )
  end

  # Same kind split as the mounted `@media`/`@file_media`/`@av_media` lists
  # above, by `content_type` rather than `width` — see that comment. Every
  # clause here has a twin in the mount filters; `KilnCMS.MediaKind` is the
  # prose version of the same rule, but a filter has to run in Postgres.
  # Which library an open A/V drawer is browsing. `nil` (drawer closed) still
  # has to answer something, and `:av` is the harmless default — the search
  # result is discarded when the drawer isn't open.
  defp av_picker_kind({_bid, "poster"}), do: :image
  defp av_picker_kind({_bid, "captions"}), do: :captions
  defp av_picker_kind(_target), do: :av

  # The block fields each A/V pick writes, for the shared-field check.
  defp av_media_fields("media"), do: [:media_id, :url]
  defp av_media_fields("poster"), do: [:poster_media_id, :poster_url]
  defp av_media_fields("captions"), do: [:captions_media_id]

  # Whether any of `names` is a field of block `bid` that this type shares
  # across locales, on a translation (#2270): read-only in the editor, and a
  # write to it is refused (#1896). Asked again here because a disabled
  # button is not a boundary.
  defp block_fields_locked?(socket, bid, names) do
    with %{} = loc <- socket.assigns[:localization],
         module when not is_nil(module) <- block_module_by_id(socket.assigns.form, bid) do
      Enum.any?(names, &KilnCMSWeb.ContentEditor.Localization.locked?(loc, {:block, module, &1}))
    else
      _none -> false
    end
  end

  # The block fields each pick writes. `duration_seconds` rides along with the
  # media itself (it feeds the JSON-LD `duration` and the editor's summary
  # line) but is NOT written for the poster or the track — the poster's own
  # length is meaningless and a `.vtt` has none.
  defp av_block_patch("media", item) do
    %{
      "media_id" => item.id,
      "duration_seconds" => item.duration_seconds,
      # A pasted external URL and a library item are alternatives, not layers
      # (see `KilnCMS.Blocks.Video`'s `src/1`): leaving a stale `url` behind
      # would be invisible until the item was later cleared.
      "url" => nil
    }
  end

  defp av_block_patch("poster", item),
    do: %{"poster_media_id" => item.id, "poster_url" => nil}

  defp av_block_patch("captions", item),
    do: %{"captions_media_id" => item.id, "captions_label" => item.alt || item.filename}

  defp search_kind_filter(:image, text_filter),
    do: expr((is_nil(content_type) or ilike(content_type, "image/%")) and ^text_filter)

  # `:file` is "a document", NOT "not an image" — video, audio and caption
  # tracks (#494) are all non-image and none of them belongs in a picker whose
  # block renders a download link.
  defp search_kind_filter(:file, text_filter),
    do: expr(^document_filter() and ^text_filter)

  defp search_kind_filter(:av, text_filter),
    do: expr(^av_filter() and ^text_filter)

  defp search_kind_filter(:captions, text_filter),
    do: expr(content_type == "text/vtt" and ^text_filter)

  defp search_select(:image), do: [:id, :url, :alt, :caption, :filename]
  defp search_select(:file), do: [:id, :filename, :content_type, :byte_size, :audience]

  defp search_select(kind) when kind in [:av, :captions],
    do: [:id, :filename, :content_type, :byte_size, :audience, :duration_seconds, :variants]

  @doc false
  # Shared by the mount lists and the live search, so the two can't drift.
  # Both are plain `content_type` predicates: a NULL content_type is an image
  # (see the mount comment) and so is excluded from each.
  def document_filter do
    expr(
      not is_nil(content_type) and not ilike(content_type, "image/%") and
        not ilike(content_type, "video/%") and not ilike(content_type, "audio/%") and
        content_type != "text/vtt"
    )
  end

  @doc false
  def av_filter,
    do: expr(ilike(content_type, "video/%") or ilike(content_type, "audio/%"))

  # ── Registry-driven palette + DSL-metadata-driven block fields (Kiln v2) ──

  # The block palette: registered block types in a friendly order, with any new
  # ones appended — so adding a `Kiln.Block` module surfaces here automatically.
  # Each entry carries display metadata for the slash-command inserter menu.
  defp block_types do
    available = KilnCMS.Blocks.registry() |> Map.keys() |> Enum.map(&to_string/1)
    ordered = Enum.filter(@type_order, &(&1 in available))

    (ordered ++ Enum.sort(available -- ordered))
    |> Enum.map(fn type ->
      %{
        type: type,
        label: block_label(type),
        icon: block_icon(type),
        description: block_description(type)
      }
    end)
  end

  # Heroicon for a block type in the inserter menu (generic fallback for any
  # registry-discovered type without a bespoke icon).
  defp block_icon("rich_text"), do: "hero-document-text"
  defp block_icon("heading"), do: "hero-hashtag"
  defp block_icon("quote"), do: "hero-chat-bubble-bottom-center-text"
  defp block_icon("image"), do: "hero-photo"
  defp block_icon("file"), do: "hero-document-arrow-down"
  defp block_icon("video"), do: "hero-film"
  defp block_icon("audio"), do: "hero-musical-note"
  defp block_icon("embed"), do: "hero-code-bracket"
  defp block_icon("divider"), do: "hero-minus"
  defp block_icon("columns"), do: "hero-view-columns"
  defp block_icon("portable_text"), do: "hero-bars-3"
  defp block_icon("gallery"), do: "hero-photo"
  defp block_icon("accordion"), do: "hero-bars-3-bottom-left"
  defp block_icon("faq"), do: "hero-question-mark-circle"
  defp block_icon("how_to"), do: "hero-list-bullet"
  defp block_icon("claim"), do: "hero-check-badge"
  defp block_icon("form"), do: "hero-clipboard-document-list"
  defp block_icon("newsletter_signup"), do: "hero-envelope"
  defp block_icon("fragment"), do: "hero-square-2-stack"
  defp block_icon("custom"), do: "hero-puzzle-piece"
  defp block_icon(type), do: KilnCMS.Blocks.editor_meta(type, :icon) || "hero-squares-2x2"

  # One-line description shown under the label in the inserter menu. Public
  # (`@doc false`) so a test can hold every core block type to a real
  # description — `form` and `fragment` fell through to the generic line for
  # as long as nothing checked (#1760). A plugin block supplies its own through
  # the optional `description/0` (`Kiln.Block.Renderer`); without one it gets
  # the generic line.
  @doc false
  @spec block_description(String.t()) :: String.t()
  def block_description("rich_text"), do: gettext("Formatted text with bold, italic, and lists")
  def block_description("heading"), do: gettext("Section title")
  def block_description("quote"), do: gettext("Highlighted quotation")
  def block_description("image"), do: gettext("Picture with alt text and caption")
  def block_description("file"), do: gettext("Downloadable document, e.g. a PDF")

  # Says what it is NOT, for the same reason `accordion` does: `embed` also
  # produces a video player, and the difference an editor cares about is where
  # the file lives, not what the block looks like.
  def block_description("video"),
    do: gettext("Video from your media library — use Embed for YouTube or Vimeo")

  def block_description("audio"), do: gettext("Audio from your media library, e.g. a podcast")
  def block_description("embed"), do: gettext("Embedded HTML or external content")
  def block_description("divider"), do: gettext("Visual separator between sections")
  def block_description("columns"), do: gettext("Side-by-side columns holding nested blocks")
  def block_description("portable_text"), do: gettext("Portable Text rich content")

  def block_description("gallery"),
    do: gettext("Several images with captions, published with image-gallery structured data")

  # Says what it is NOT, because that is the only difference an editor can see:
  # this and the FAQ block draw the same collapsing panels, and picking the wrong
  # one publishes a claim that the page is a list of questions and answers.
  def block_description("accordion"),
    do: gettext("Collapsible panels with no structured data — use FAQ for questions and answers")

  def block_description("faq"),
    do: gettext("Q&A list, published with question-and-answer structured data")

  def block_description("how_to"),
    do: gettext("Step-by-step guide, published with how-to structured data")

  def block_description("claim"), do: gettext("Sourced claim with citation metadata")

  def block_description("form"),
    do: gettext("A form built under Forms, e.g. a contact or sign-up form")

  # Says where sign-ups go, because `form` above also says "sign-up": this one
  # adds people to the newsletter list, that one fills the forms inbox.
  def block_description("newsletter_signup"),
    do: gettext("Email sign-up that adds people to your newsletter list, with double opt-in")

  # Says what editing it does, because that is the surprise: the block is a
  # pointer, and a change to the fragment reaches every page that embeds it.
  def block_description("fragment"),
    do: gettext("Reusable content kept in one place — edit it once, every page using it updates")

  def block_description("custom"), do: gettext("Custom block payload")

  def block_description(type),
    do: KilnCMS.Blocks.editor_meta(type, :description) || gettext("Insert a block")

  # HTML the TipTap editor hydrates from. Canonical Portable Text (`body` —
  # what imports, visual editing, and the MCP tools write) takes precedence,
  # rendered to HTML; `legacy_html` is the fallback for un-migrated content.
  # Without the body branch, PT-backed blocks opened as an EMPTY editor and a
  # save then wiped the content: the form only round-trips `legacy_html`, so
  # `body` was silently replaced by an empty string. Edited blocks save back
  # through `legacy_html` (body cleared by the same form round-trip), which
  # every render path already prefers second — no data is lost, the storage
  # just downgrades from PT to sanitized HTML until a full TipTap<->PT
  # round-trip ships.
  # Initial value for the editor's hidden input: the stored Portable Text as
  # JSON (the RichText hook overwrites it with live TipTap JSON on mount). A
  # legacy_html-only block posts [] until the hook mounts — and the hook always
  # mounts before any save can happen, seeding TipTap from the rendered HTML.
  defp rich_text_editor_html(bf) do
    case bf[:body].value do
      [_ | _] = body -> KilnCMS.Blocks.PortableText.to_html(body)
      _ -> bf[:legacy_html].value || ""
    end
  end

  # Stable DOM key for a rich-text editor host: the block's id, so a reorder
  # relocates (rather than remounts) the mounted TipTap editor. A brand-new block
  # has no id until it is saved, so fall back to its index — those still remount
  # on reorder, which is harmless (a just-added editor has no cursor/undo state
  # worth preserving) and can't collide with a real id.
  defp rich_host_key(bf), do: bf[:id].value || "idx-#{bf.index}"

  # The hidden inputs `Phoenix.Component.inputs_for` would have emitted for a
  # block sub-form (it is rendered with `skip_hidden`; see the canvas), minus
  # the stable `id`, which the card writes itself (columns render their own).
  # Names follow Phoenix's rule for list values: `[]` appended, one input per
  # element.
  defp block_hidden_inputs(bf) do
    for {field, value_or_values} <- bf.hidden,
        field != :id,
        value <- List.wrap(value_or_values) do
      name = Phoenix.HTML.Form.input_name(bf, field)
      {if(is_list(value_or_values), do: name <> "[]", else: name), value}
    end
  end

  # An unsaved new document: the title and a Save draft button, inside a form
  # with the same id as the full editor's, and a title input with the same id
  # (`form_title`) — so when the first commit mounts the record, the patch
  # updates the input the writer is typing in rather than replacing it. No
  # `field_attrs/1`: there is no lock topic to focus against yet.
  @impl true
  def render(%{record: nil} = assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:content}
    >
      <.form
        for={@form}
        phx-change="validate"
        phx-submit="save"
        id={"#{@kind}-editor"}
        class="space-y-6"
      >
        <div class="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between sm:gap-4">
          <div class="min-w-0">
            <.link navigate={~p"/editor"} class="text-sm text-base-content/70 hover:underline">
              &larr; {gettext("All content")}
            </.link>
            <h1 class="mt-1 truncate text-2xl font-semibold">{@page_title}</h1>
          </div>
          <%!-- `formnovalidate`: saving an untitled draft is this button's whole
                job, and the title below is `required`. Without it a real
                browser runs constraint validation first, shows its "fill in
                this field" bubble and never fires the submit, so `phx-submit`
                never reaches the server. LiveViewTest skips browser
                validation, so only e2e saw it (#1497). --%>
          <button
            type="submit"
            id="new-draft-save"
            formnovalidate
            class="btn btn-sm btn-default"
          >
            {gettext("Save draft")}
          </button>
        </div>

        <p id="new-draft-status" role="status" class="text-sm text-base-content/70">
          {gettext("Not saved yet. The draft is created as soon as you give it a title.")}
        </p>

        <p
          :if={@new_publish_date}
          id="new-draft-scheduled-at"
          data-date-kind={elem(@new_publish_date, 0)}
          class="flex flex-wrap items-center gap-2 text-sm"
        >
          <.icon name="hero-calendar-days" class="size-4 text-base-content/60" />
          <%= case @new_publish_date do %>
            <% {:scheduled_at, at} -> %>
              {gettext("Scheduled to publish on %{date} at %{time} UTC.",
                date: Calendar.strftime(at, "%-d %B %Y"),
                time: Calendar.strftime(at, "%H:%M")
              )}
            <% {:proposed_publish_at, at} -> %>
              {gettext("Proposed for %{date}, %{time} UTC — an admin confirms the date.",
                date: Calendar.strftime(at, "%-d %B %Y"),
                time: Calendar.strftime(at, "%H:%M")
              )}
          <% end %>
          <.link
            navigate={~p"/editor/content/#{@kind}/new"}
            class="link text-base-content/70 hover:text-base-content"
          >
            {gettext("Remove the date")}
          </.link>
        </p>

        <.input
          field={@form[:title]}
          label={gettext("Title")}
          required={is_nil(@content_type.title_template)}
          autofocus={is_nil(@content_type.title_template)}
          readonly={not is_nil(@content_type.title_template)}
          hint={@content_type.title_template && gettext("Generated from the template on save")}
          phx-debounce="300"
        />
      </.form>
    </Layouts.console>
    """
  end

  def render(assigns) do
    assigns =
      assigns
      |> assign(:locked_fields, locked_fields(assigns.field_locks, self()))
      |> assign(:related_field, related_field(assigns.kind))
      |> assign(:related_current, related_current(assigns.kind, assigns.record))
      |> assign(:related_definition, related_definition(assigns.kind))
      |> assign(:related_fields_href, related_fields_href(assigns.kind, assigns.tier))
      # Once per render, not once per block card: the "Move into columns"
      # button on every nestable block reads it.
      |> assign(
        :nest_target,
        KilnCMSWeb.ContentEditor.BlockParams.nest_target(assigns.form, assigns.block_children)
      )

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:content}
    >
      <div
        :if={@conflict}
        id="edit-conflict"
        role="alert"
        aria-live="assertive"
        class="mb-4 flex flex-wrap items-center gap-3 rounded border border-warning/40 bg-warning/10 px-4 py-3 text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="size-5 text-warning" />
        <span :if={@gone} class="flex-1">
          {gettext(
            "This content was moved to the trash or deleted, so your changes can't be saved. Copy anything you need before leaving."
          )}
        </span>
        <span :if={@restored} id="edit-conflict-restored" class="flex-1">
          {gettext(
            "This content was restored from the trash. Reload to keep editing. Copy anything you typed since it was trashed first: Reload replaces it."
          )}
        </span>
        <span :if={!@gone and !@restored} class="flex-1">
          {gettext(
            "Someone else saved changes to this content. Saving is paused so you don't overwrite their work."
          )}
        </span>
        <.link :if={@gone} navigate={~p"/editor"} class="btn btn-sm btn-warning-fill">
          {gettext("Back to content")}
        </.link>
        <button
          :if={!@gone}
          type="button"
          phx-click="reload_conflict"
          data-confirm={
            gettext(
              "Reload the latest version? Unsaved changes to this document are discarded. Unsaved changes to related records are kept."
            )
          }
          data-confirm-action={gettext("Reload latest")}
          data-confirm-danger
          class="btn btn-sm btn-warning-fill"
        >
          {gettext("Reload latest")}
        </button>
      </div>
      <.card_notice :if={@card_notice && !@gone} notice={@card_notice} />
      <.takeover_dialog
        :if={@takeover}
        takeover={@takeover}
        draft?={@record.state in [:draft, :published]}
      />
      <.form
        for={@form}
        phx-change="validate"
        phx-auto-recover="recover_form"
        phx-submit="save"
        id={"#{@kind}-editor"}
        phx-hook="UnsavedGuard"
        data-dirty={to_string(@save_state != :saved or @settings_dirty? or @inline_dirty != %{})}
        data-conflict={to_string(@conflict == true)}
        data-synced={
          to_string(
            @save_state == :synced and not @synced_own? and not @settings_dirty? and
              @inline_dirty == %{}
          )
        }
        data-unsaved-message={gettext("You have unsaved changes. Leave without saving?")}
        data-unsaved-action={gettext("Leave without saving")}
        data-unsaved-dismiss={gettext("Keep editing")}
        data-reloads={@reloads}
        class="space-y-6"
      >
        <%!-- The form generation the inputs were rendered under (#3284,
              #3877): hidden, so patched even while another input has focus,
              and posted with every change, so `validate` can tell a change
              typed before a rebuild from one typed after it. --%>
        <input
          type="hidden"
          name="_form_version"
          value={form_stamp(@form_nonce, @form_version, @record, @conflict)}
        />
        <%!-- What the page holds that no save has (#3972), kept by the hook
              and read when LiveView replays the form after a reconnect. The
              value here is no list, for a page whose JavaScript never ran. --%>
        <input
          type="hidden"
          id="form-unsaved"
          name="_form_unsaved"
          value="unknown"
          phx-hook="FormUnsaved"
          phx-update="ignore"
          data-slug-typed={to_string(@slug_customized?)}
          data-replayed={to_string(@replayed?)}
          data-versions={
            Jason.encode!(%{
              editor: @editor_version,
              markdown: @markdown_generation,
              dates: @dates_version,
              tab: @inspector_tab
            })
          }
        />
        <%!-- "true" while `FormFocus` sends again, after a reconnect, what the
              person typed before it (`KilnCMSWeb.IdleSession.resent?/1`). --%>
        <input type="hidden" id="form-resent" name="_resent" value="" phx-update="ignore" />
        <span id="form-focus" phx-hook="FormFocus" hidden></span>
        <%!-- Filled in by `FormFocus` when it puts a colleague's change into
              the field that has focus, which nothing else would read out. --%>
        <p
          id="form-focus-status"
          phx-update="ignore"
          role="status"
          aria-live="polite"
          class="sr-only"
          data-updated={
            gettext("Someone else changed the field you are in. It now shows their version.")
          }
        >
        </p>
        <span
          :if={@focus_field}
          id="focus-field"
          phx-hook="FocusField"
          data-kiln-focus={@focus_field}
          hidden
        ></span>
        <%!-- Paste/drop image uploads: rich_text.js hands files to the
              BodyImageUploader hook, which names their anchor block and feeds
              this input (`this.upload/2`). Hidden — the editors are the
              drop targets; the placeholders render in the block list. --%>
        <div
          id="body-image-uploader"
          phx-hook="BodyImageUploader"
          class="hidden"
        >
          <.live_file_input upload={@uploads.body_images} />
        </div>
        <%!-- Title and page actions share a row only from xl: below it the
              actions wrap, and a wrapped second line started under the
              title rather than under the other actions (#1679). --%>
        <div class="flex flex-col gap-3 xl:flex-row xl:items-center xl:justify-between xl:gap-4">
          <div class="min-w-0">
            <.link navigate={~p"/editor"} class="text-sm text-base-content/70 hover:underline">
              &larr; {gettext("All content")}
            </.link>
            <h1 class="mt-1 truncate text-2xl font-semibold">
              {(@form[:title].value not in [nil, ""] && @form[:title].value) ||
                gettext("Edit %{kind}", kind: @kind)}
            </h1>
            <%!-- Provenance of a draft a service created with a drafts-only
                  API key (#2273). Text only: `on_behalf_of` is whatever the
                  service sent, shown for context and never trusted. --%>
            <p
              :if={is_binary(@record.created_via_key_name)}
              id="draft-write-provenance"
              class="mt-1 flex items-center gap-1.5 text-sm text-base-content/70"
            >
              <.icon name="hero-key" class="size-4" />
              <span>
                {gettext("Created via API key %{name}", name: @record.created_via_key_name)}
                <span :if={is_binary(@record.on_behalf_of)}>
                  &middot; {gettext("on behalf of %{who}", who: @record.on_behalf_of)}
                </span>
              </span>
            </p>
          </div>
          <%!-- The page's secondary actions (#1679). Two groups: how to LOOK at
                the document (Preview, side-by-side, Visual) keep their words;
                the tools (media, share, duplicate) fold to icons below 2xl.
                `max-2xl:sr-only` rather than `hidden` keeps each label as the
                button's accessible name at every width — `hidden` would take
                it out of the accessibility tree along with the pixels. --%>
          <div
            id="editor-page-actions"
            class="flex flex-wrap items-center gap-2"
            aria-label={gettext("Page actions")}
            role="group"
          >
            <.link
              href={~p"/editor/preview/#{@kind}/#{@record.id}"}
              target="_blank"
              rel="noopener noreferrer"
              class="btn btn-sm btn-default"
            >
              <.icon name="hero-arrow-top-right-on-square" class="size-4" />{gettext("Preview")}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </.link>
            <%!-- A toggle, so its label stays put and `aria-pressed` carries the
                  state — a label that flips between "Side by side" and "Focus"
                  tells a screen reader nothing about which is on. --%>
            <button
              type="button"
              phx-click="toggle_preview_layout"
              aria-pressed={to_string(@preview_layout == :split)}
              class={[
                "btn btn-sm",
                if(@preview_layout == :split, do: "btn-primary", else: "btn-default")
              ]}
            >
              <.icon name="hero-view-columns" class="size-4" />{gettext("Side-by-side preview")}
            </button>
            <%!-- In-context (front-end) editing on Kiln's own rendered page
                  (#354) — a primary mode, not a detour (Theme C). --%>
            <.link
              navigate={~p"/editor/site/#{@kind}/#{@record.slug}?#{[locale: @record.locale]}"}
              class="btn btn-sm btn-default"
              title={gettext("Edit on the rendered page")}
            >
              <.icon name="hero-pencil-square" class="size-4" />{gettext("Visual")}
            </.link>

            <span class="mx-0.5 hidden h-5 w-px bg-base-content/15 sm:block" aria-hidden="true"></span>

            <button
              type="button"
              phx-click="open_media_browser"
              class="btn btn-sm btn-ghost"
              title={gettext("Media library")}
            >
              <.icon name="hero-photo" class="size-4" />
              <span class="max-2xl:sr-only">{gettext("Media library")}</span>
            </button>
            <%!-- A link for someone WITHOUT an editor account: read-only, this
                  one document, 15 minutes (`KilnCMS.CMS.PreviewToken`). Offered
                  to whoever sees this draft as an editor — sharing it
                  distributes what they can already read, so it is a read
                  grant, not `@may_write?`. --%>
            <button
              :if={@may_share_preview?}
              id="share-preview-button"
              type="button"
              phx-hook="CopyPreviewLink"
              class="btn btn-sm btn-ghost"
              title={gettext("Copy preview link")}
            >
              <.icon name="hero-link" class="size-4" />
              <span class="max-2xl:sr-only">{gettext("Copy preview link")}</span>
            </button>
            <%!-- Duplicate into a new draft (#471). The copy is made from the
                  SAVED row, which is the part worth warning about — and the
                  warning has to cover two different reasons the saved row is not
                  what is on screen. A dirty buffer is your own unsaved work; a
                  conflict means the saved row is somebody ELSE's save, so the
                  copy would be of content you have never seen (#928).

                  `:if={@may_write?}` like every other write affordance in this
                  file (#922): this route deliberately admits an actor who may
                  OPEN a record without being able to write it (#550), and
                  forking someone else's draft is a write. --%>
            <button
              :if={@may_write?}
              type="button"
              phx-click="duplicate"
              data-confirm={duplicate_confirm(@save_state, @conflict)}
              data-confirm-action={gettext("Duplicate")}
              class="btn btn-sm btn-ghost"
              title={gettext("Duplicate")}
            >
              <.icon name="hero-document-duplicate" class="size-4" />
              <span class="max-2xl:sr-only">{gettext("Duplicate")}</span>
            </button>
          </div>
        </div>

        <%!-- The link just minted, on screen as well as on the clipboard: the
              copy can be refused, and whoever shares it should see what it
              grants. --%>
        <div
          :if={@share_preview}
          id="share-preview-link"
          class="rounded-lg border border-base-content/15 bg-base-200/60 p-3 text-sm"
        >
          <div class="flex items-start justify-between gap-3">
            <p class="text-base-content/70">
              {gettext(
                "Anyone with this link can view this draft, without signing in, for 15 minutes. It follows your edits live."
              )}
            </p>
            <button
              type="button"
              phx-click="dismiss_share_preview"
              class="btn btn-ghost btn-sm"
              aria-label={gettext("Dismiss")}
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <div class="mt-2 flex items-center gap-2">
            <label for="share-preview-url" class="sr-only">{gettext("Preview link")}</label>
            <input
              id="share-preview-url"
              type="text"
              readonly
              value={@share_preview.url}
              class="field-input min-w-0 flex-1 font-mono text-xs"
            />
            <button
              id="share-preview-copy"
              type="button"
              phx-hook="Clipboard"
              data-clipboard-text={@share_preview.url}
              class="btn btn-sm btn-default"
            >
              {gettext("Copy")}
            </button>
          </div>
        </div>

        <.editor_action_bar
          kind={@kind}
          record={@record}
          save_state={@save_state}
          settings_dirty?={@settings_dirty?}
          saved_at={@saved_at}
          tier={@tier}
          editors_can_publish={@editors_can_publish}
          conflict={@conflict}
          gone={@gone}
          restored={@restored}
          editors={@editors}
          actor={@actor}
          word_count={@seo_body_stats.word_count}
          a11y_report={@a11y_report}
          backlink_count={@backlink_count}
        />

        <.change_note_input
          :if={@change_note_required? and @may_write?}
          value={@change_note}
          error?={@change_note_error?}
          published?={@record.state == :published}
        />

        <.publish_conflicts
          :if={@publish_conflicts}
          custom_detail={@custom_conflict_detail}
          keys={@publish_conflicts}
          choices={@conflict_choices}
          resource={@record.__struct__}
        />

        <.severity_ask
          :if={@severity_ask}
          choice={@severity_choice}
          error?={@severity_error?}
        />

        <%!-- `grid-cols-1` is `minmax(0, 1fr)`. Without it the one track below
              `lg` is `auto`, which never shrinks below its content's min-content
              width, so the inspector's tab strip in a wider font scrolled the
              whole page sideways on a phone (#3935). --%>
        <div class={[
          "grid grid-cols-1 gap-6",
          if(@preview_layout == :split,
            do: "lg:grid-cols-2",
            else: "lg:grid-cols-[minmax(0,1fr)_22rem]"
          )
        ]}>
          <div class="min-w-0 space-y-6">
            <%!-- Canvas first: the title, then the blocks. Slug, path alias and
                  redirects live in Settings → URL (the rail below renders
                  inside this same form, so they still submit with it); this
                  line keeps the address visible and one click from editable. --%>
            <div>
              <div
                class={["relative", lock_ring(@locked_fields, "title")]}
                {takeover_attrs(@locked_fields, "title")}
              >
                <.input
                  field={@form[:title]}
                  label={gettext("Title")}
                  required
                  readonly={
                    field_locked?(@locked_fields, "title") or
                      not is_nil(@content_type.title_template)
                  }
                  hint={
                    @content_type.title_template && gettext("Generated from the template on save")
                  }
                  class="w-full rounded-lg border border-base-content/15 bg-base-100 px-3 py-2.5 text-xl font-semibold text-base-content transition placeholder:text-base-content/70 focus:border-primary/50 focus:outline-none focus:ring-2 focus:ring-primary/20 read-only:cursor-default"
                  {field_attrs("title")}
                />
                <.field_cursors field="title" cursors={@cursors} />
              </div>
              <p
                id="url-summary"
                class="mt-1.5 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-xs text-base-content/70"
              >
                <span class="sr-only">{gettext("URL:")}</span>
                <span class="min-w-0 break-all font-mono">
                  {live_public_path(@form, @content_type)}
                </span>
                <span
                  :if={url_error_field(@form)}
                  class="inline-flex items-center gap-1 text-error"
                >
                  <.icon name="hero-exclamation-circle" class="size-3.5" />
                  {gettext("Needs attention")}
                </span>
                <button
                  type="button"
                  id="edit-url"
                  phx-click="edit_url"
                  class="btn-link underline hover:text-base-content"
                >
                  {gettext("Edit URL")}
                </button>
              </p>
            </div>

            <div
              :if={@has_excerpt}
              class={["relative", lock_ring(@locked_fields, "excerpt")]}
              {takeover_attrs(@locked_fields, "excerpt")}
            >
              <.input
                field={@form[:excerpt]}
                type="textarea"
                label={gettext("Excerpt")}
                hint={
                  gettext(
                    "A short summary shown in listings and used as a fallback for social shares."
                  )
                }
                readonly={
                  field_locked?(@locked_fields, "excerpt") or
                    KilnCMSWeb.ContentEditor.Localization.locked?(
                      @localization,
                      {:attribute, :excerpt}
                    )
                }
                placeholder={
                  KilnCMSWeb.ContentEditor.Localization.placeholder(
                    @localization,
                    {:attribute, :excerpt}
                  )
                }
                {field_attrs("excerpt")}
              />
              <KilnCMSWeb.ContentEditor.Localization.localization_note
                localization={@localization}
                field={{:attribute, :excerpt}}
                kind={@kind}
                inherited={
                  KilnCMSWeb.ContentEditor.Localization.inherited(
                    @localization,
                    {:attribute, :excerpt}
                  )
                }
              />
              <.field_cursors field="excerpt" cursors={@cursors} />
            </div>

            <div class="space-y-3">
              <div class="flex flex-wrap items-center justify-between gap-2">
                <h2 class="text-lg font-medium">{gettext("Blocks")}</h2>
                <div class="flex flex-wrap items-center gap-2">
                  <KilnCMSWeb.ContentEditor.MarkdownImport.import_button :if={
                    @may_write? and is_nil(@markdown_mode)
                  } />
                  <KilnCMSWeb.ContentEditor.MarkdownMode.mode_switch
                    :if={@may_write?}
                    mode={@markdown_mode}
                  />
                </div>
              </div>

              <KilnCMSWeb.ContentEditor.MarkdownMode.source_editor
                :if={@markdown_mode}
                mode={@markdown_mode}
              />

              <%!-- The canvas stays MOUNTED in the Markdown view, only hidden:
                    its block inputs are what the editor form's change and save
                    events carry, and the view rewrites the blocks under it. --%>
              <div class={["space-y-3", @markdown_mode && "hidden"]}>
                <%!-- Announces keyboard reorder moves to screen readers (#171). --%>
                <p class="sr-only" role="status" aria-live="polite">{assigns[:moved_announcement]}</p>

                <%!-- Narrow the tree to blocks with an open discussion. A count,
                    not a bare chip: "Unresolved" alone leaves an editor
                    guessing whether zero means "none" or "not loaded". Hidden
                    entirely when there is nothing to filter — a control that
                    can only ever hide everything is noise. --%>
                <div :if={unresolved_block_count(@comments) > 0} class="flex items-center gap-2">
                  <button
                    type="button"
                    phx-click="toggle_thread_filter"
                    aria-pressed={to_string(@thread_filter == :unresolved)}
                    class={[
                      "inline-flex items-center gap-1 rounded-full border px-2.5 py-0.5 text-xs transition-colors duration-150",
                      @thread_filter == :unresolved &&
                        "border-warning/40 bg-warning/10 text-warning-ink",
                      @thread_filter != :unresolved && "border-base-content/20 hover:bg-base-200"
                    ]}
                  >
                    <.icon name="hero-chat-bubble-left-ellipsis" class="size-3.5" />
                    {ngettext(
                      "%{count} unresolved discussion",
                      "%{count} unresolved discussions",
                      unresolved_block_count(@comments),
                      count: unresolved_block_count(@comments)
                    )}
                  </button>
                  <span :if={@thread_filter == :unresolved} class="text-xs text-base-content/70">
                    {gettext("Showing only blocks that need attention.")}
                  </span>
                </div>

                <%!-- Insert a block before the first one (B2). --%>
                <.block_inserter
                  :if={blocks_count(@form) > 0}
                  id="insert-start"
                  block_types={@block_types}
                  anchor="start"
                  compact
                />

                <div
                  id="blocks-sortable"
                  phx-hook="Sortable"
                  data-thread-filter={@thread_filter}
                  class="space-y-3"
                >
                  <%!-- `skip_hidden`: the sub-form's hidden inputs render INSIDE the
                      card (its last children, below) rather than ahead of it as
                      the sortable's direct children. Two readers care. `Sortable`
                      treats the direct children as blocks. morphdom walks them
                      positionally, and the hidden set differs between a block
                      just added in memory and the same block on the form rebuilt
                      after its first autosave (an update sub-form with data adds
                      `id`); new unkeyed inputs ahead of the keyed card made it
                      detach and re-append the card to restore order, and a
                      detached focused element loses focus — the author's next
                      keystrokes went to <body>. --%>
                  <.inputs_for :let={bf} field={@form[:blocks]} skip_hidden>
                    <%!-- `BlockPresence` reports focus in and out of this card so
                        peers can see which block someone is on. `focusin`/
                        `focusout` rather than `phx-focus`/`phx-blur`: those bind
                        the non-bubbling `focus`/`blur`, which never fire for a
                        card whose focusable children are the inputs inside it. --%>
                    <div
                      id={"block-#{bf.index}"}
                      data-sort-id={bf.index}
                      phx-hook="BlockPresence"
                      data-block-id={bf[:id].value}
                      data-block-threads={discussion_state(@comments, @tasks, bf[:id].value)}
                      data-block-type={block_type_string(bf)}
                      class="group rounded-lg border border-base-content/15 p-3 transition-colors hover:border-base-content/25 focus-within:border-base-content/30"
                    >
                      <%!-- Carries the block's stable id into save/validate params so
                          it can be addressed by identity (columns render their own). --%>
                      <input
                        :if={block_type_string(bf) != "columns"}
                        type="hidden"
                        name={bf[:id].name}
                        value={bf[:id].value}
                      />
                      <%!-- Block chrome: the type label stays put; the controls
                          (drag / move / duplicate / delete) fade in on hover, and
                          on keyboard focus too so they stay reachable (#171):
                          `group-focus-within` covers both Tab onto a faded
                          control (the toolbar is inside the card) and working
                          anywhere else in the card. They always show on a touch
                          screen (`pointer-coarse`), which has no hover to reveal them
                          (#1679). Kit ghost buttons, so each control draws the
                          kit's focus ring. --%>
                      <div class="mb-2 flex items-center justify-between gap-3">
                        <span class="text-xs font-semibold text-base-content/70">
                          {block_label(block_type_string(bf))}
                        </span>
                        <div
                          role="group"
                          aria-label={gettext("Block actions")}
                          class="flex items-center gap-0.5 opacity-0 transition-opacity group-hover:opacity-100 group-focus-within:opacity-100 pointer-coarse:opacity-100"
                        >
                          <span
                            data-drag-handle
                            aria-label={gettext("Drag to reorder")}
                            class="btn btn-ghost btn-sm cursor-grab p-1 active:cursor-grabbing"
                          >
                            <.icon name="hero-bars-3" class="size-4" />
                          </span>
                          <button
                            type="button"
                            phx-click="move_block"
                            phx-value-bid={bf[:id].value}
                            phx-value-dir="up"
                            disabled={bf.index == 0}
                            aria-label={gettext("Move block up")}
                            class="btn btn-ghost btn-sm p-1"
                          >
                            <.icon name="hero-chevron-up" class="size-4" />
                          </button>
                          <button
                            type="button"
                            phx-click="move_block"
                            phx-value-bid={bf[:id].value}
                            phx-value-dir="down"
                            disabled={bf.index == blocks_count(@form) - 1}
                            aria-label={gettext("Move block down")}
                            class="btn btn-ghost btn-sm p-1"
                          >
                            <.icon name="hero-chevron-down" class="size-4" />
                          </button>
                          <button
                            type="button"
                            phx-click="duplicate_block"
                            phx-value-bid={bf[:id].value}
                            aria-label={gettext("Duplicate block")}
                            class="btn btn-ghost btn-sm p-1"
                          >
                            <.icon name="hero-document-duplicate" class="size-4" />
                          </button>
                          <%!-- The button alternative to dragging a block into a
                              columns block, which the canvas and the nested
                              Sortable can't do between them. Aimed at the first
                              column with room (`nest_target/2`), and absent when
                              there is none. --%>
                          <button
                            :if={@nest_target && block_type_string(bf) in @nested_child_types}
                            type="button"
                            phx-click="nest_into_columns"
                            phx-value-bid={bf[:id].value}
                            phx-value-cols={elem(@nest_target, 0)}
                            phx-value-col={elem(@nest_target, 1)}
                            aria-label={gettext("Move into columns")}
                            title={gettext("Move into columns")}
                            class="btn btn-ghost btn-sm p-1"
                          >
                            <.icon name="hero-arrow-right-end-on-rectangle" class="size-4" />
                          </button>
                          <button
                            type="button"
                            phx-click="remove_block"
                            phx-value-bid={bf[:id].value}
                            data-confirm={gettext("Delete this block? This can't be undone.")}
                            data-confirm-action={gettext("Delete block")}
                            data-confirm-danger
                            aria-label={gettext("Remove block")}
                            class="btn btn-ghost btn-sm p-1 hover:text-error"
                          >
                            <.icon name="hero-trash" class="size-4" />
                          </button>
                        </div>
                      </div>
                      <%!-- The collab lock UI (ring + "who's editing" badge) lives on
                          this non-ignored wrapper so it can update, while the inner
                          editor stays phx-update="ignore" (#140). --%>
                      <%!-- The editor host is keyed by the block's STABLE id (falling
                          back to the index only for a brand-new, not-yet-saved block
                          that has none), so reordering a saved block relocates the
                          same DOM node — its mounted TipTap editor, cursor and undo
                          stack survive instead of remounting. Content saves through
                          the id-keyed `rich_text_body` push, so a stable host can't
                          corrupt it; the `data-block-index` below is a `data-*`
                          attribute (LiveView keeps those in sync even inside a
                          `phx-update="ignore"` host), so the push still reports the
                          block's live index. The legacy_html fallback <input> is
                          deliberately OUTSIDE the ignore host: its param name is
                          index-based, and only a re-rendered (non-ignored) name stays
                          correct after a reorder — an ignored name would freeze at
                          the mount-time index and swap neighbours' content on a
                          form submit. --%>
                      <div
                        :if={block_type_string(bf) == "rich_text"}
                        class={["relative", lock_ring(@locked_fields, bf[:body].name)]}
                        {takeover_attrs(@locked_fields, bf[:body].name)}
                      >
                        <.field_cursors field={bf[:body].name} cursors={@cursors} />
                        <%!-- `data-locked` is a data-* attribute, so it stays in sync
                            inside the ignore host; the hook's updated() turns the
                            TipTap editor read-only from it, the way `readonly`
                            does for the plain inputs. `data-record-version` is read
                            by the JavaScript of pages opened before #3972. --%>
                        <div
                          id={"rt-#{rich_host_key(bf)}-v#{@editor_version}-m#{@markdown_generation}"}
                          phx-hook="RichText"
                          phx-update="ignore"
                          data-block-id={bf[:id].value}
                          data-locked={field_locked?(@locked_fields, bf[:body].name) && "true"}
                          data-content={rich_text_editor_html(bf)}
                          data-record-version={@record.lock_version}
                          data-editor-version={@editor_version}
                          data-editor-label={gettext("Rich text editor")}
                          data-lock-field={bf[:body].name}
                          data-block-index={bf.index}
                          data-collab-token={@collab_token}
                          data-collab-topic={@collab_token && @collab_topic}
                          data-collab-fragment={@collab_token && collab_fragment(bf)}
                          data-collab-user={@collab_token && initials(Presence.display_name(@actor))}
                          data-collab-color={@collab_token && color_hex_for(@actor.id)}
                          data-collab-persister={
                            @collab_token && to_string(persister?(@actor, @editors))
                          }
                          role="group"
                          aria-label={gettext("Rich text block")}
                        >
                          <div
                            data-toolbar
                            role="toolbar"
                            aria-label={gettext("Text formatting")}
                            class="rt-block-toolbar mb-1 flex flex-wrap gap-1"
                          >
                          </div>
                          <div data-editor></div>
                          <%!-- One coherent slash command (#150, B3): inside a text
                              block it formats the text and can drop a new block in
                              below; on the empty canvas it opens the block palette. --%>
                          <p class="mt-1 text-xs text-base-content/70">
                            {gettext("Type / to format this text or insert a block below.")}
                          </p>
                          <%!-- Shown by the RichText hook when the collab room
                              can't be reached and the block falls back to a
                              single-user editor (#2772). Inside the ignore host,
                              so a patch doesn't hide it again. --%>
                          <p
                            :if={@collab_token}
                            data-collab-unavailable
                            hidden
                            role="status"
                            class="mt-1 flex items-center gap-1 text-xs text-base-content/70"
                          >
                            <.icon name="hero-signal-slash-micro" class="size-3.5 shrink-0" />
                            {gettext(
                              "Live collaboration is unavailable, so others won't see your edits until you save. Reload to try again."
                            )}
                          </p>
                        </div>
                        <%!-- No-JS/JS-pending fallback: the server-rendered form
                            round-trips legacy_html exactly as stored. Lives outside
                            the ignore host so its index-based name re-renders on a
                            reorder; the server (not JS) owns its value, so there is
                            nothing for a patch to clobber. When a `rich_text_body`
                            push lands, the cast writes `body` and clears legacy_html. --%>
                        <input
                          type="hidden"
                          name={bf[:legacy_html].name}
                          value={bf[:legacy_html].value}
                          data-input
                        />
                        <%!-- Only for a block that already has its stable id: the
                            suggestion is delivered by a `push_event` the hook
                            matches on `data-block-id`, so a block without one
                            has nothing to deliver to. --%>
                        <.assist_panel
                          :if={
                            @assist_enabled? and @may_write? and @may_assist_blocks? and bf[:id].value
                          }
                          block_id={bf[:id].value}
                          open?={@assist_block == bf[:id].value}
                          action={@assist_action}
                          running?={@assist_running?}
                          result={@assist_result}
                          egress?={@assist_egress?}
                          provider={@assist_provider}
                          conflict={@conflict}
                        />
                      </div>
                      <.image_editor
                        :if={block_type_string(bf) == "image"}
                        bf={bf}
                        locked_fields={@locked_fields}
                        cursors={@cursors}
                        localization={@localization}
                        kind={@kind}
                      />
                      <div :if={block_type_string(bf) == "file"} class="space-y-2">
                        <input type="hidden" name={bf[:media_id].name} value={media_id_of(bf)} />
                        <input type="hidden" name={bf[:filename].name} value={bf[:filename].value} />
                        <input
                          type="hidden"
                          name={bf[:content_type].name}
                          value={bf[:content_type].value}
                        />
                        <input
                          type="hidden"
                          name={bf[:byte_size].name}
                          value={bf[:byte_size].value}
                        />
                        <p :if={bf[:filename].value} class="flex items-center gap-2 text-sm">
                          <.icon name="hero-document" class="size-4 shrink-0" />
                          <span class="truncate">{bf[:filename].value}</span>
                        </p>
                        <div class="flex items-center gap-2">
                          <button
                            type="button"
                            phx-click="open_file_picker"
                            phx-value-bid={bf[:id].value}
                            class="btn btn-sm btn-default"
                          >
                            <.icon name="hero-document-arrow-down" class="size-4" />{gettext(
                              "Choose from library"
                            )}
                          </button>
                        </div>
                        <.lockable_field
                          name={bf[:title].name}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                        >
                          <.input
                            field={bf[:title]}
                            label={gettext("Title")}
                            placeholder={bf[:filename].value}
                            readonly={field_locked?(@locked_fields, bf[:title].name)}
                            {field_attrs(bf[:title].name)}
                          />
                        </.lockable_field>
                        <.lockable_field
                          name={bf[:description].name}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                        >
                          <.input
                            field={bf[:description]}
                            label={gettext("Description")}
                            readonly={field_locked?(@locked_fields, bf[:description].name)}
                            {field_attrs(bf[:description].name)}
                          />
                        </.lockable_field>
                      </div>
                      <div :if={block_type_string(bf) == "fragment"} class="space-y-2">
                        <%!-- One `<select>`, because a reference is one choice.
                            It posts `"type:id"`, which `normalize_fragment_ref/1`
                            turns into the stored reference map (#479). --%>
                        <.input
                          type="select"
                          name={bf[:ref].name}
                          value={fragment_ref_value(bf[:ref].value)}
                          label={gettext("Fragment")}
                          prompt={gettext("Choose published content…")}
                          options={fragment_options_for(@fragment_options, bf)}
                        />
                        <.lockable_field
                          name={bf[:label].name}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                        >
                          <.input
                            field={bf[:label]}
                            label={gettext("Label (editor only)")}
                            readonly={field_locked?(@locked_fields, bf[:label].name)}
                            {field_attrs(bf[:label].name)}
                          />
                        </.lockable_field>
                        <p class="text-xs text-base-content/70">
                          {gettext(
                            "The target's blocks are inlined where this block sits. Editing the target updates every page that embeds it; an unpublished or restricted target renders nothing."
                          )}
                        </p>
                      </div>
                      <.video_editor
                        :if={block_type_string(bf) == "video"}
                        bf={bf}
                        locked_fields={@locked_fields}
                        cursors={@cursors}
                        localization={@localization}
                        kind={@kind}
                      />
                      <.audio_editor
                        :if={block_type_string(bf) == "audio"}
                        bf={bf}
                        locked_fields={@locked_fields}
                        cursors={@cursors}
                        localization={@localization}
                        kind={@kind}
                      />
                      <.gallery_editor
                        :if={block_type_string(bf) == "gallery"}
                        bf={bf}
                        locked_fields={@locked_fields}
                        cursors={@cursors}
                      />
                      <.columns_editor
                        :if={block_type_string(bf) == "columns"}
                        bf={bf}
                        columns={col_state(@block_children, bf)}
                        child_types={@nested_child_types}
                        localization={@localization}
                        kind={@kind}
                      />
                      <div :if={
                        block_type_string(bf) not in [
                          "rich_text",
                          "image",
                          "file",
                          "video",
                          "audio",
                          "columns",
                          "gallery",
                          "fragment"
                        ]
                      }>
                        <.dsl_block_fields
                          bf={bf}
                          role={@tier}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                          localization={@localization}
                          kind={@kind}
                        />
                        <.item_rows_editor
                          :if={row_editor_type?(block_type_string(bf))}
                          bf={bf}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                        />
                        <.declared_rows_editor
                          bf={bf}
                          locked_fields={@locked_fields}
                          cursors={@cursors}
                        />
                      </div>
                      <%!-- Comments (#404) are rendered here, outside every
                          per-type branch above, so they apply to any block
                          type — unlike AI assist, which is rich_text-only. --%>
                      <.block_discussion
                        :if={bf[:id].value}
                        block_id={bf[:id].value}
                        comments={@comments}
                        tasks={@tasks}
                        open?={@comment_block == bf[:id].value}
                        draft={if @comment_block == bf[:id].value, do: @comment_draft}
                        suggestions={
                          if @comment_block == bf[:id].value, do: @mention_suggestions, else: []
                        }
                        viewers={block_viewers(@editors, @actor.id, bf[:id].value)}
                        typing={typing_names(@typing, bf[:id].value)}
                        task_draft={if @comment_block == bf[:id].value, do: @block_task_draft}
                        assignable_users={@assignable_users}
                        linkable_tasks={linkable_tasks(@tasks)}
                        auto_complete_default={@auto_complete_default}
                        mentions_unavailable?={@mentions_unavailable?}
                        can_comment?={@can_comment?}
                        can_task?={@can_task?}
                      />
                      <%!-- Inline "+" to insert a block right after this one (B2). --%>
                      <.block_inserter
                        id={"insert-after-#{bf[:id].value}"}
                        block_types={@block_types}
                        anchor={bf[:id].value}
                        compact
                      />
                      <%!-- Images pasted or dropped on this block, still on their
                          way up. Inside the card, not beside it: the sortable
                          reads its direct children as blocks. --%>
                      <.body_image_placeholder
                        :for={
                          entry <- pending_body_images(@uploads, @body_upload_anchors, bf[:id].value)
                        }
                        entry={entry}
                        errors={upload_errors(@uploads.body_images, entry)}
                      />
                      <%!-- The sub-form's bookkeeping (`_persistent_id`, `_form_type`,
                          `_union_type`, `_touched`, …) that `inputs_for` skipped
                          above. Last in the card on purpose: the set grows on the
                          rebuilt form, and appended siblings move nothing, while
                          inputs ahead of the keyed rich-text host would move IT. --%>
                      <input
                        :for={{name, value} <- block_hidden_inputs(bf)}
                        type="hidden"
                        name={name}
                        value={value}
                      />
                    </div>
                  </.inputs_for>
                </div>
                <.body_image_placeholder
                  :for={entry <- pending_body_images(@uploads, @body_upload_anchors, nil)}
                  entry={entry}
                  errors={upload_errors(@uploads.body_images, entry)}
                />

                <%!-- Discussions whose block is gone. Deleting a block cascades
                    nothing, so without this section the thread would simply
                    stop being rendered — still stored, still counted by every
                    org-wide read, invisible to the one person who could close
                    it out. --%>
                <div
                  :if={orphan_block_ids(@form, @comments, @tasks) != []}
                  class="space-y-2 rounded border border-dashed border-base-content/20 p-3"
                >
                  <p class="text-sm font-medium text-base-content/70">
                    {gettext("Discussions on removed blocks")}
                  </p>
                  <.block_discussion
                    :for={orphan_id <- orphan_block_ids(@form, @comments, @tasks)}
                    block_id={orphan_id}
                    comments={@comments}
                    tasks={@tasks}
                    orphan?={true}
                    open?={@comment_block == orphan_id}
                    draft={if @comment_block == orphan_id, do: @comment_draft}
                    suggestions={if @comment_block == orphan_id, do: @mention_suggestions, else: []}
                    viewers={[]}
                    typing={typing_names(@typing, orphan_id)}
                    task_draft={if @comment_block == orphan_id, do: @block_task_draft}
                    assignable_users={@assignable_users}
                    linkable_tasks={linkable_tasks(@tasks)}
                    auto_complete_default={@auto_complete_default}
                    mentions_unavailable?={@mentions_unavailable?}
                    can_comment?={@can_comment?}
                    can_task?={@can_task?}
                  />
                </div>

                <%!-- Inviting empty state when a page has no blocks yet (Theme A). --%>
                <div
                  :if={blocks_count(@form) == 0}
                  class="rounded-lg border border-dashed border-base-content/20 px-6 py-10 text-center"
                >
                  <.icon name="hero-squares-plus" class="mx-auto size-8 text-base-content/30" />
                  <p class="mt-2 text-sm font-medium">{gettext("No blocks yet")}</p>
                  <p class="mt-1 text-sm text-base-content/70">
                    {gettext("Add your first block below to start building this page.")}
                  </p>
                </div>

                <.block_inserter block_types={@block_types} global_key={true} />
              </div>
            </div>

            <%!-- Custom fields under the body, where a writer finds them —
                  not behind the inspector's Settings tab. Outside the
                  Markdown-hidden canvas, so they stay visible in either view. --%>
            <KilnCMSWeb.ContentEditor.CustomFieldsPanel.custom_fields_panel
              form={@form}
              field_definitions={@field_definitions}
              field_sections={@field_sections}
              read_only={@read_only_fields}
              localization={@localization}
              kind={@kind}
              media={@media}
              people={@site_people}
              select_terms={@select_terms}
              actor={@actor}
              tenant={@current_org}
              broken_references={@broken_references}
              record={@record}
              reverse_fields={@reverse_fields}
              error_attempt={@cf_error_attempt}
              inline_open={@inline_open}
            />
          </div>

          <%!-- Right inspector rail (Theme A): Settings / Preview / History.
                EVERY panel stays mounted so its form fields survive submit — the
                tab toggles CSS visibility only, never `:if`. On mobile the rail
                stacks below the content column; on desktop it's a sticky sidebar
                that scrolls internally when the settings run long. --%>
          <div class="min-w-0 space-y-3 lg:sticky lg:top-20 lg:max-h-[calc(100vh-6rem)] lg:self-start lg:overflow-y-auto lg:pr-0.5">
            <.inspector_tabs
              tab={@inspector_tab}
              settings_alert={url_error_field(@form) != nil}
            />

            <%!-- ── Preview ─────────────────────────────────────────────── --%>
            <.live_component
              module={KilnCMSWeb.ContentEditor.InspectorPreviewComponent}
              id="inspector-preview-panel"
              inspector_tab={@inspector_tab}
              form={@form}
              preview_html={@preview_html}
              kind={@kind}
              record={@record}
            />

            <%!-- ── Settings ────────────────────────────────────────────── --%>
            <.live_component
              module={KilnCMSWeb.ContentEditor.InspectorSettingsComponent}
              id="inspector-settings-panel"
              inspector_tab={@inspector_tab}
              form={@form}
              record={@record}
              kind={@kind}
              content_type={@content_type}
              redirects={@redirects}
              backlinks={@backlinks}
              backlink_count={@backlink_count}
              current_org={@current_org}
              may_schedule?={@tier == :admin or (@tier == :editor and @editors_can_publish)}
              tasks={@tasks}
              task_assign_open?={@task_assign_open?}
              can_task?={@can_task?}
              task_draft={@task_draft}
              assignable_users={@assignable_users}
              auto_complete_default={@auto_complete_default}
              comments={@comments}
              release_item={@release_item}
              release_of_item={@release_of_item}
              releases={@releases}
              release_draft={@release_draft}
              categories={@categories}
              parent_options={@parent_options}
              parent_path={@parent_path}
              can_create_tag?={@can_create_tag?}
              can_create_category?={@can_create_category?}
              category_draft={@category_draft}
              category_error={@category_error}
              audiences={@audiences}
              tag_index={@tag_index}
              tag_sections_open={@tag_sections_open}
              tag_query={@tag_query}
              tags={@tags}
              max_tags={@max_tags}
              media={@media}
              featured_media={@featured_media}
              related_field={@related_field}
              related_current={@related_current}
              related_definition={@related_definition}
              related_fields_href={@related_fields_href}
              actor={@actor}
              tenant={@current_org}
              localization={@localization}
              a11y_report={@a11y_report}
              compliance_report={@compliance_report}
              seo_report={@seo_report}
              slug_customized?={@slug_customized?}
              seo_enabled?={@seo_enabled?}
              seo_egress?={@seo_egress?}
              seo_provider={@seo_provider}
              seo_drafting?={@seo_drafting?}
              seo_drafts={@seo_drafts}
              seo_dismissed={@seo_dismissed}
              locked_fields={@locked_fields}
              cursors={@cursors}
              may_write?={@may_write?}
              may_trash?={@may_trash?}
              may_open_trash?={@may_open_trash?}
              may_suggest_seo?={@may_suggest_seo?}
              conflict={@conflict}
              dates_version={@dates_version}
              form_nonce={@form_nonce}
              seo_links={@seo_links}
              seo_links_loading?={@seo_links_loading?}
              intel_duplicates={@intel_duplicates}
              intel_tags={@intel_tags}
              intel_tags_unindexed={@intel_tags_unindexed}
              intel_loading?={@intel_loading?}
            />

            <%!-- ── History ─────────────────────────────────────────────── --%>
            <.live_component
              module={KilnCMSWeb.ContentEditor.InspectorHistoryComponent}
              id="inspector-history-panel"
              inspector_tab={@inspector_tab}
              record={@record}
              kind={@kind}
              may_write?={@may_write?}
              translations={@translations}
              versions={@versions}
              changes={@changes}
              current_pick={@current_pick}
              compare_pick={@compare_pick}
              can_restore?={@can_restore?}
              restore_refusal={@restore_refusal}
            />
          </div>
        </div>
      </.form>

      <%!-- Outside the form: the `.md` file input would otherwise fire the
            editor's phx-change, and the dialog's controls are not fields. --%>
      <KilnCMSWeb.ContentEditor.MarkdownImport.import_dialog
        pending={@markdown_import}
        existing={blocks_count(@form)}
        may_write?={@may_write?}
      />

      <%!-- Outside the form for the same reason. --%>
      <.live_component
        :if={@special_date}
        module={KilnCMSWeb.SpecialDateDialog}
        id="special-date"
        places={@special_date.places}
        step={@special_date.step}
        results={@special_date.results}
        notice={@special_date.notice}
      />

      <.image_picker
        :if={@picking != nil}
        index={@picking}
        media={@media}
        results={@picker_media}
        query={@media_query}
        picked={@picked}
        unsplash_enabled?={@unsplash_enabled?}
        picker_tab={@picker_tab}
        unsplash_query={@unsplash_query}
        unsplash_photos={@unsplash_photos}
        unsplash_more?={@unsplash_more?}
        unsplash_searching?={@unsplash_searching?}
        unsplash_importing={@unsplash_importing}
        upload={if @may_write?, do: @uploads.picker_images}
      />

      <.file_picker
        :if={@file_picking != nil}
        files={@file_media}
        results={@picker_files}
        query={@file_query}
      />

      <.av_picker
        :if={@av_picking != nil}
        target={@av_picking}
        items={@av_media}
        images={@media}
        results={@picker_av}
        query={@av_query}
      />

      <.version_compare
        :if={@compare && !@restore_preview}
        diff={@compare.diff}
        left={@compare.left}
        right={@compare.right}
        definitions={@compare.definitions}
        display={@compare.display}
        can_restore?={@can_restore?}
        restore_refusal={@restore_refusal}
      />

      <.restore_preview :if={@restore_preview} preview={@restore_preview} />

      <.change_preview :if={@change_preview} preview={@change_preview} />
    </Layouts.console>
    """
  end

  # Two reasons the saved row differs from what is on screen, and they need
  # different words: unsaved work is yours to lose, a conflict is someone else's
  # save you have not read.
  defp duplicate_confirm(_save_state, true),
    do:
      gettext(
        "Someone else saved this page. Duplicating copies their version, not what you see. Continue?"
      )

  defp duplicate_confirm(save_state, _conflict) when save_state != :saved,
    do: gettext("Unsaved changes won't be copied. Duplicate the last saved version?")

  defp duplicate_confirm(_save_state, _conflict), do: false

  # A field grant can leave a translation narrower than its source, and so can
  # the block-field policy (#1157/#890). Saying so is the difference between
  # "translation is broken" and "your role cannot copy those fields" — the same
  # distinction the Duplicate handler draws (#929).
  defp translation_flash(locale, []),
    do: gettext("Draft translation created (%{locale}).", locale: locale)

  defp translation_flash(locale, withheld) do
    gettext(
      "Draft translation created (%{locale}). Not copied, because your role cannot set them: %{fields}.",
      locale: locale,
      fields: Enum.join(withheld, ", ")
    )
  end
end
