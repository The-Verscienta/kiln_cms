defmodule KilnCMSWeb.InContextEditLive do
  @moduledoc """
  In-context (front-end) editing on Kiln's own rendered site (#354).

  Unlike a headless CMS — where the front end is decoupled and a fragile DOM→field
  bridge is needed — Kiln renders its own pages, so it already knows which typed
  block produced each region. This LiveView re-renders a content record's page
  **from the live draft** (never the fired/published artifacts, which stay
  read-only) and lets an editor edit text regions *in place*: headings, quotes,
  and rich-text blocks become `contenteditable`, and edits write straight through
  the same Ash `:update`/`:autosave` actions the structured editor uses — so
  policies (#332) and PaperTrail versioning are native, with no separate write path.

  Scope is inline text editing, drag-and-drop (and keyboard) reordering, and
  adding the inline-editable block types — paragraph (`rich_text`), heading and
  quote — where the author is looking (#1801). An added block joins the same
  working set and is written by the same save, so it inherits the optimistic
  lock, the policies and the versioning above with no second write path.

  An added block that is still empty is *held*: shown, but left out of every
  write until it has text. Heading and quote text is required, so writing it
  empty would fail the whole save; holding it is what lets an author add a block
  and then edit a different one without the autosave refusing. A block added in
  this session can be removed again from here. Removing any other block, and
  adding the other block types, stays with the block editor (#335) — the "Other
  block types" entry and "Open full editor" link go there.

  Editor/admin only (mounted in the `:editor_routes` live session). The per-type
  authoring scope is enforced by the resource policies at save time, exactly as in
  `KilnCMSWeb.ContentEditorLive`.
  """
  use KilnCMSWeb, :live_view

  @behaviour KilnCMSWeb.AccessHold
  @behaviour KilnCMSWeb.PageHold
  @behaviour KilnCMSWeb.RoleExpiry

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.Collab
  alias KilnCMSWeb.BlockComponents
  alias KilnCMSWeb.BlockViews
  alias KilnCMSWeb.EditorTelemetry
  # Shared inline-editing engine (block working set + Ash write path), also used
  # by the Presentation console (#355).
  alias KilnCMSWeb.InlineEditing
  alias KilnCMSWeb.InlineResend
  alias KilnCMSWeb.VariantLookup

  # Idle delay before a draft edit autosaves. Runtime-configurable so callers can
  # tune it; tests drive the autosave deterministically instead of waiting.
  @autosave_debounce_ms Application.compile_env(
                          :kiln_cms,
                          [:in_context_editor, :autosave_debounce_ms],
                          1_500
                        )

  @impl true
  def mount(%{"type" => type, "slug" => slug} = params, _session, socket) do
    actor = socket.assigns.current_user
    locale = KilnCMSWeb.Params.string(params, "locale")

    # Each failure has its own answer, so they are tagged rather than collapsed
    # into one "no such content": an unwritable record is not a missing one, and
    # the reader is sent somewhere useful.
    with ct when not is_nil(ct) <- ContentTypes.get(type, socket.assigns.current_org),
         {:ok, record} <- fetch_by_slug(ct, slug, locale, actor, socket.assigns.current_org),
         {true, _ct, _record} <-
           {may_write?(record, actor, socket.assigns.current_org), ct, record} do
      {:ok, socket |> assign(:may_write?, true) |> mount_editor(ct, record, actor, params)}
    else
      # Read-only visitors get the read-only surface, not an editor that accepts
      # a page of typing and refuses all of it on Save (#1159).
      {false, ct, record} ->
        {:ok,
         socket
         |> put_flash(:info, gettext("You can view this content but not edit it."))
         |> push_navigate(to: ~p"/editor/preview/#{ct.type}/#{record.id}")}

      {:ambiguous, _locales} ->
        {:ok,
         redirect_to_editor(
           socket,
           gettext(
             "This content exists in more than one language. Open it from its editor and choose Visual there."
           )
         )}

      # Not "no such content": it may well be there, the database didn't answer.
      :unavailable ->
        {:ok,
         redirect_to_editor(
           socket,
           gettext("Couldn't open this content just now. Please try again in a moment.")
         )}

      _ ->
        {:ok, redirect_to_editor(socket, gettext("No such content to edit."))}
    end
  end

  # Whether the actor may WRITE this record, the concept this console never had
  # (#1159). `/editor/site/...` sits in the editor-tier live_session, and that
  # gate is coarser than it looks: `Checks.ReadableContentType` lets an editor
  # restricted to other types read this one exactly as a signed-in consumer
  # does, so they can open a published page they may not author. Everything on
  # this screen then works — the regions are `contenteditable`, drag-reorder
  # runs, Save is present — until the update is refused and a page of typing is
  # gone.
  #
  # Keyed on `:autosave`, the same action `ContentEditorLive.may_write?/3` asks
  # about, so the two consoles cannot disagree about who may edit a record.
  defp may_write?(record, actor, org), do: Ash.can?({record, :autosave}, actor, tenant: org)

  # The temporary role this page was opened with has ended, and the one that is
  # left still opens the route (`KilnCMSWeb.RoleExpiry`). It stays open rather
  # than joining again because unsaved edits are held by this process alone
  # (`@block_inputs`): a new one would start without them. Nothing here is drawn
  # for an admin alone; what the role decided is who may read and write the
  # record. A record already gone has nothing to read again.
  @impl KilnCMSWeb.RoleExpiry
  def role_ended(socket) do
    %{record: record, current_org: org, current_user: actor} = socket.assigns
    socket = assign(socket, :actor, actor)
    read = if socket.assigns.gone, do: {:ok, record}, else: reread(socket)

    cond do
      read == :undecided -> :undecided
      match?({:ok, _record}, read) and may_write?(record, actor, org) -> {:ok, socket}
      true -> {:leave, {:type, to_string(socket.assigns.kind)}}
    end
  end

  # The text and the order on screen, which the regions' browser keeps
  # (`assets/js/inline_regions.js`). It brings them to a new process too.
  @impl KilnCMSWeb.RoleExpiry
  def resend_event(_socket), do: "resend_blocks"

  # What the next autosave would write.
  @impl KilnCMSWeb.PageHold
  def save_taken_in(socket) do
    socket
    |> assign(:actor, socket.assigns.current_user)
    |> cancel_autosave_timer()
    |> perform_autosave()
  end

  # After a time in which the person's access couldn't be read
  # (`KilnCMSWeb.AccessHold`). A write stored then becomes the lock's basis. The
  # regions keep what they show, which may be newer. Over anybody else's save since,
  # the page is in conflict.
  @impl KilnCMSWeb.AccessHold
  def access_restored(%{assigns: %{conflict: true}} = socket, _missed), do: socket

  def access_restored(%{assigns: %{save_state: :saving}} = socket, %{stored: []}),
    do: mark_dirty(socket)

  def access_restored(socket, %{stored: []}), do: socket

  def access_restored(socket, %{stored: [write], clicked: clicked}) do
    case fetch(socket, write.id) do
      {:ok, %{lock_version: version} = record} when version == write.to ->
        socket
        |> cancel_autosave_timer()
        |> assign(:record, record)
        |> adopt_stored(write, clicked)

      {:error, error} ->
        raise Ash.Error.to_error_class(error)

      _saved_since_or_gone ->
        flag_conflict(socket)
    end
  end

  defp adopt_stored(socket, write, clicked) do
    {inputs, _held} = split_held(socket)

    cond do
      inputs != write.changes.blocks -> mark_dirty(socket)
      clicked == "save" -> socket |> assign(:save_state, :saved) |> tell_saved()
      true -> assign(socket, :save_state, :saved)
    end
  end

  defp tell_saved(socket),
    do: socket |> clear_flash(:error) |> put_flash(:info, gettext("Saved."))

  defp reread(socket),
    do: KilnCMSWeb.RoleExpiry.reread(fn -> fetch(socket, socket.assigns.record.id) end)

  defp mount_editor(socket, ct, record, actor, params) do
    # Trash, purge and restore of this record, from anywhere (#2529,
    # `Changes.BroadcastContentLifecycle`). The collab topic also carries
    # typing indicators, block ops and thread/task changes, which the
    # catch-all `handle_info/2` drops.
    if connected?(socket), do: Collab.subscribe(ct.type, record.id)

    socket
    |> assign(:kind, ct.type)
    |> assign(:ct, ct)
    |> assign(:actor, actor)
    # Deep-link target from the visual-editing bridge (#355):
    # `?focus=<block_id>` scrolls to and focuses that block on load.
    |> assign(:focus_block_id, params["focus"])
    |> assign(:autosave_timer, nil)
    |> assign(:save_state, :saved)
    |> assign(:conflict, false)
    # Set, with `:conflict`, when the record was trashed or deleted while open
    # (#2332): nothing to reload, so saving stays paused.
    |> assign(:gone, false)
    # Set when a gone record came back from the trash (#2529): the bar offers
    # "Reload latest" again.
    |> assign(:restored, false)
    |> assign(:moved_announcement, nil)
    # Bumped on server-driven form replacement (save/restore/reload) so the
    # `phx-update="ignore"` editable regions remount and reload from the
    # fresh content rather than keeping the stale DOM they own.
    |> assign(:region_version, 0)
    # Where the "Add a block" menu is open: a block id (insert after it),
    # `"end"`, or nil when closed (#1801).
    |> assign(:add_at, nil)
    # Blocks added in this session. Only these may be removed from here, and
    # only these are held out of a write while empty.
    |> assign(:new_block_ids, MapSet.new())
    |> assign_record(record)
  end

  # The editable record for a public slug: the live working copy — draft or
  # published — whose `blocks` the page renders and edits write to.
  #
  # NOT "editors may read any state". That was the comment here, and it is false
  # for a restricted editor (#1159): `Checks.ReadableContentType` grants the
  # see-everything read only for types in the actor's `readable_types` scope,
  # and an out-of-scope type falls through to the published/audience filters —
  # so this can return a *published* record to someone who may not author it,
  # which is exactly why `mount/3` now asks whether they may write it.
  #
  # An absent `?locale=` (an older bridge or a hand-typed URL, #1104) opens a
  # variant only when the actor can read exactly one; see `VariantLookup`. The
  # edit bar shows the record's locale either way (#3370).
  #
  # Scoped to the current site's org (epic #336), so in-context editing on one
  # site's host only resolves that site's content.
  defp fetch_by_slug(ct, slug, locale, actor, org) do
    VariantLookup.fetch(ct, slug, locale,
      actor: actor,
      tenant: org,
      load: [:category, :featured_image, :tags]
    )
  end

  defp assign_record(socket, record) do
    typed = TypedBlocks.to_typed(record.blocks)

    socket
    |> assign(:record, record)
    |> assign(:page_title, record.title)
    # The working set edits mutate: the full block list as `BlockUnion` input
    # maps (each carrying its stable id + `_type`), so a save rewrites every
    # block — the edited one changed, the rest byte-for-byte — with identity
    # intact. Kept alongside the display descriptors so one edit can't drop a
    # sibling block the way a partial form-params merge would.
    |> assign(:block_inputs, InlineEditing.block_inputs(typed))
    |> assign(:blocks, typed |> InlineEditing.editable_blocks() |> put_read_only_views(record))
  end

  # The view maps a read-only block renders (see `block/1`), built once per
  # load rather than on every render: a fragment is inlined here, which reads
  # its target (#2767). Carried on the descriptor, so a reorder keeps them; a
  # block added in this session is always an inline-editable one, with none.
  defp put_read_only_views(blocks, record) do
    Enum.map(blocks, fn
      %{field: nil, struct: struct} = block ->
        Map.put(block, :views, BlockViews.document_view_blocks([struct], record))

      block ->
        block
    end)
  end

  # ── events ────────────────────────────────────────────────────────────────

  @impl true
  # An inline region reports its edited text/HTML. Update just that block's field
  # in the working set (every other block and its stable id untouched) and persist
  # as a draft autosave, or mark it for an explicit Save on non-draft content.
  #
  # `value` is a binary for a plain-text region and a TipTap document (a map)
  # for a rich one, so both shapes are the contract. A LIST is not, and is the
  # shape worth excluding: `PortableText.from_tiptap/1` returns a list
  # unchanged, so `"value" => [%{"_type" => "block", ...}]` would have written
  # a client-authored body straight into the block without normalisation.
  def handle_event("update_block", %{"id" => id, "value" => value}, socket)
      when is_binary(id) and (is_binary(value) or is_map(value)) do
    case put_text(socket, id, value) do
      {:ok, socket} -> {:reply, %{taken: true}, socket}
      # A block that is no longer on the page.
      :error -> {:reply, %{taken: true}, socket}
    end
  end

  # The text the browser sends again (`KilnCMSWeb.InlineResend`), and the order on
  # screen.
  def handle_event("resend_blocks", params, socket) do
    {socket, taken} =
      socket |> take_order(params["order"]) |> InlineResend.take(params, &put_text/3)

    {:reply, %{taken: taken},
     if(params["rejoined"] == true, do: show_taken(socket), else: socket)}
  end

  # Drag-and-drop reorder (the `Sortable` hook pushes the new order of block ids).
  # Reordering is a structural edit, but a single-block move is cheap and stays on
  # the inline surface; add/remove of blocks remains in the full editor (#335).
  def handle_event("reorder", %{"order" => order}, socket) when is_list(order) do
    case reordered(socket, order) do
      {:ok, socket} -> {:noreply, mark_dirty(socket)}
      :noop -> {:noreply, socket}
    end
  end

  # Keyboard-accessible reorder (the up/down buttons), so reordering isn't
  # drag-only (mirrors the block editor's #171 controls). Announces the move.
  def handle_event("move_block", %{"id" => id, "dir" => dir}, socket)
      when is_binary(id) and is_binary(dir) do
    ids = Enum.map(socket.assigns.blocks, &to_string(&1.id))

    with {order, pos} <- neighbor_swap(ids, id, dir),
         {:ok, socket} <- reordered(socket, order) do
      {:noreply,
       socket
       |> mark_dirty()
       |> assign(
         :moved_announcement,
         gettext("Moved block to position %{pos} of %{count}", pos: pos + 1, count: length(ids))
       )}
    else
      _ -> {:noreply, socket}
    end
  end

  # Open / close the "Add a block" menu at a position (#1801): after the block
  # `at`, or at the end of the page.
  def handle_event("open_add", %{"at" => at}, socket) when is_binary(at) do
    {:noreply, assign(socket, :add_at, at)}
  end

  def handle_event("close_add", _params, socket), do: {:noreply, assign(socket, :add_at, nil)}

  # Insert an empty inline-editable block after `at` (a block id) or at the
  # end. It goes into the working set only; it is not written until it has
  # text (see `split_held/1`), so adding one never marks the page dirty.
  def handle_event("add_block", %{"type" => type, "at" => at}, socket)
      when is_binary(type) and is_binary(at) do
    with true <- socket.assigns.may_write?,
         true <- Map.has_key?(InlineEditing.inline_fields(), type),
         index when is_integer(index) <- insert_index(socket.assigns.blocks, at) do
      id = Ash.UUID.generate()
      input = new_block_input(type, id)
      [descriptor] = InlineEditing.editable_blocks(TypedBlocks.to_typed([input]))

      {:noreply,
       socket
       |> insert_block(index, input, descriptor)
       |> update(:new_block_ids, &MapSet.put(&1, id))
       |> assign(:add_at, nil)
       |> assign(:moved_announcement, added_label(type))
       |> push_event("kiln:focus-block", %{id: id})}
    else
      _ -> {:noreply, assign(socket, :add_at, nil)}
    end
  end

  # Remove a block added in this session. Any other block is left alone: taking
  # an existing block off the page stays with the full editor.
  def handle_event("remove_block", %{"id" => id}, socket) when is_binary(id) do
    index = Enum.find_index(socket.assigns.blocks, &(to_string(&1.id) == id))

    if index && MapSet.member?(socket.assigns.new_block_ids, id) do
      blank? = blank_block?(Enum.at(socket.assigns.block_inputs, index))

      socket =
        socket
        |> assign(:block_inputs, List.delete_at(socket.assigns.block_inputs, index))
        |> assign(:blocks, reindex(List.delete_at(socket.assigns.blocks, index)))
        |> update(:new_block_ids, &MapSet.delete(&1, id))
        |> assign(:moved_announcement, gettext("Block removed"))

      # A held (empty) block was never written, so there is nothing to save.
      {:noreply, if(blank?, do: socket, else: mark_dirty(socket))}
    else
      {:noreply, socket}
    end
  end

  # Explicit save (the toolbar Save button, and the only save path for non-draft
  # content). Optimistic-lock conflicts pause with a banner rather than clobbering
  # a concurrent edit.
  def handle_event("save", _params, socket) do
    socket = cancel_autosave_timer(socket)

    case persist(socket, :update) do
      {:ok, socket} -> {:noreply, put_flash(socket, :info, gettext("Saved."))}
      {:conflict, socket} -> {:noreply, socket}
      {:error, socket} -> {:noreply, put_flash(socket, :error, gettext("Couldn't save."))}
    end
  end

  # Discard local edits and reload the latest saved version, clearing a conflict.
  # A record trashed or deleted meanwhile (#2332) has no latest version: the
  # edits stay on the page and the bar says what happened.
  def handle_event("reload", _params, socket) do
    case fetch(socket, socket.assigns.record.id) do
      {:ok, record} ->
        {:noreply,
         socket
         |> cancel_autosave_timer()
         |> assign_record(record)
         |> reset_regions()
         |> assign(:new_block_ids, MapSet.new())
         |> assign(:add_at, nil)
         |> assign(:conflict, false)
         |> assign(:restored, false)
         |> assign(:save_state, :saved)
         |> put_flash(:info, gettext("Reloaded the latest version."))}

      :gone ->
        {:noreply, flag_gone(socket)}

      {:error, error} ->
        raise Ash.Error.to_error_class(error)
    end
  end

  @impl true
  def handle_info(:autosave, socket), do: {:noreply, perform_autosave(socket)}

  # Trashed or purged anywhere (#2529). Only a cue: the record is re-read with
  # this page's actor, and only a read that finds nothing makes it gone. A
  # page already gone ignores it.
  def handle_info({:content_lifecycle, event, id}, socket) when event in [:trashed, :purged] do
    if id == socket.assigns.record.id and not socket.assigns.gone and
         fetch(socket, id) == :gone,
       do: {:noreply, flag_gone(socket)},
       else: {:noreply, socket}
  end

  # Restored (#2529): a gone page whose re-read finds the row again becomes a
  # reload offer. No reload of its own (the typed edits stay to copy) and no
  # resumed autosave.
  def handle_info({:content_lifecycle, :restored, id}, socket) do
    with true <- id == socket.assigns.record.id and socket.assigns.gone,
         {:ok, _record} <- fetch(socket, id) do
      {:noreply, flag_restored(socket)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The rest of the collab topic's traffic (typing indicators, block ops,
  # thread and task changes) is for the block editor.
  def handle_info(_collab_traffic, socket), do: {:noreply, socket}

  # ── save-state machine (mirrors ContentEditorLive) ──────────────────────────

  # A record gone from under the page (#2332) takes no autosave, nor a restored
  # one before "Reload latest" (#2529): an autosave of this page would
  # overwrite what came back.
  defp mark_dirty(%{assigns: %{gone: true}} = socket), do: assign(socket, :save_state, :unsaved)

  defp mark_dirty(%{assigns: %{restored: true}} = socket),
    do: assign(socket, :save_state, :unsaved)

  defp mark_dirty(socket) do
    if draft?(socket) do
      socket
      |> cancel_autosave_timer()
      |> assign(:autosave_timer, Process.send_after(self(), :autosave, @autosave_debounce_ms))
      |> assign(:save_state, :saving)
    else
      assign(socket, :save_state, :unsaved)
    end
  end

  defp perform_autosave(%{assigns: %{gone: true}} = socket),
    do: assign(socket, :autosave_timer, nil)

  defp perform_autosave(%{assigns: %{restored: true}} = socket),
    do: assign(socket, :autosave_timer, nil)

  defp perform_autosave(%{assigns: %{save_state: :saving}} = socket) do
    socket = assign(socket, :autosave_timer, nil)

    if draft?(socket) do
      {_, socket} = persist(socket, :autosave)
      socket
    else
      socket
    end
  end

  # Stale timer (already saved, or an intervening explicit save) — no-op.
  defp perform_autosave(socket), do: assign(socket, :autosave_timer, nil)

  # Write the current working block set through Ash. `:update` (explicit Save) and
  # `:autosave` (debounced draft) share this — the `:autosave` action tags and
  # coalesces its PaperTrail versions so an edit-per-pause doesn't flood history.
  # Returns `{:ok | :conflict | :error, socket}` with the save state applied.
  # The mount decision, re-asserted at the write. `mount/3` refuses with
  # `push_navigate`, which ends the LiveView — so the guarantee holds only by
  # accident of how the refusal is spelled. Render a "read-only" panel instead,
  # an ordinary refactor, and every write below becomes reachable. This is the
  # one funnel they all pass through (#1159).
  #
  # The ASSIGN, not a fresh `Ash.can?`. Recomputing it here would rebuild the
  # whole `:autosave` changeset — a `field_definitions` read plus the policy
  # chain — on every debounce, which is the editor's hottest path, and would
  # answer from the same mount-time actor regardless. `ContentEditorLive`
  # computes it once per record load for the same reason.
  #
  # Be exact about what it therefore does NOT do: a scope narrowed mid-session
  # is invisible. Measured — the save still lands. Catching that needs the actor
  # re-read per write, which no console does; diverging from them would be worse
  # than the gap. This guards the refactor, not the revocation.
  defp persist(socket, action) do
    if socket.assigns.may_write? do
      do_persist(socket, action)
    else
      # Same shape as `do_persist/2`'s own error branch, so a refusal cannot
      # leave the toolbar stuck on "Saving…" with nothing said — which is what
      # `perform_autosave/1` would do with a bare `{:error, socket}`, since it
      # discards the tag.
      {:error, assign(socket, :save_state, :error)}
    end
  end

  defp do_persist(socket, action) do
    # `:update` shares the `:save` telemetry event with the structured editor.
    event = if action == :autosave, do: :autosave, else: :save

    {inputs, held} = split_held(socket)

    result =
      EditorTelemetry.span(event, %{kind: socket.assigns.kind}, fn ->
        InlineEditing.write(socket.assigns.record, action, inputs, socket.assigns.actor)
      end)

    case result do
      {:ok, record} ->
        {:ok,
         socket
         |> assign_record(reload(socket, record.id))
         |> restore_held(held)
         |> reset_regions()
         |> assign(:save_state, :saved)}

      :conflict ->
        {:conflict, flag_conflict(socket)}

      {:error, _error} ->
        {:error, assign(socket, :save_state, :error)}
    end
  end

  # A stale write is also what a record trashed or purged since load gets
  # (#2332); reloading cannot help then, so look for it first.
  defp flag_conflict(socket) do
    if fetch(socket, socket.assigns.record.id) == :gone do
      flag_gone(socket)
    else
      socket
      |> cancel_autosave_timer()
      |> assign(:conflict, true)
      |> assign(:save_state, :unsaved)
      |> put_flash(
        :error,
        gettext("This content changed elsewhere. Reload to get the latest before saving.")
      )
    end
  end

  # The record was moved to the trash or deleted while open (#2332). The edits
  # stay on the page to copy; `@conflict` keeps Save disabled, and `@gone`
  # swaps the bar's "Reload latest" for a way back to the content list.
  defp flag_gone(socket) do
    socket
    |> cancel_autosave_timer()
    |> assign(:conflict, true)
    |> assign(:gone, true)
    |> assign(:restored, false)
    |> assign(:save_state, :unsaved)
    |> put_flash(:error, gettext("This content was moved to the trash or deleted."))
  end

  # A gone record came back from the trash (#2529). Still in conflict, so Save
  # stays disabled until "Reload latest" clears both flags.
  defp flag_restored(socket) do
    socket
    # The gone state's "moved to the trash" error would sit beside this info.
    |> clear_flash(:error)
    |> assign(:gone, false)
    |> assign(:conflict, true)
    |> assign(:restored, true)
    |> assign(:save_state, :unsaved)
    |> put_flash(:info, gettext("This content was restored from the trash."))
  end

  defp cancel_autosave_timer(socket) do
    if ref = socket.assigns.autosave_timer, do: Process.cancel_timer(ref)
    assign(socket, :autosave_timer, nil)
  end

  # Bump the region key so every editable region remounts and reloads its content
  # from the freshly-saved form (the regions are otherwise browser-owned).
  defp reset_regions(socket), do: update(socket, :region_version, &(&1 + 1))

  defp reload(socket, id),
    do:
      ContentTypes.get_record!(socket.assigns.kind, id,
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org
      )

  # `reload/2` for a record that may be gone (#2332): `:gone` when the read
  # finds nothing, any other failure returned.
  defp fetch(socket, id) do
    case ContentTypes.get_record(socket.assigns.kind, id,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, record} -> {:ok, record}
      {:error, error} -> if InlineEditing.not_found?(error), do: :gone, else: {:error, error}
    end
  end

  defp draft?(socket), do: socket.assigns.record.state == :draft

  # {block index, field name} for the edited block id, or :error if it isn't an
  # inline-editable block on this record.
  defp block_target(socket, id) do
    case Enum.find(socket.assigns.blocks, &(&1.id == id and &1.field != nil)) do
      %{index: index, field: field} -> {index, field}
      _ -> :error
    end
  end

  defp put_text(socket, id, value) do
    case block_target(socket, id) do
      {index, field} ->
        inputs = InlineEditing.put_block_field(socket.assigns.block_inputs, index, field, value)
        {:ok, socket |> assign(:block_inputs, inputs) |> mark_dirty()}

      :error ->
        :error
    end
  end

  # ── text sent again ─────────────────────────────────────────────────────────

  defp take_order(socket, order) when is_list(order) do
    with false <- order == Enum.map(socket.assigns.blocks, &to_string(&1.id)),
         {:ok, socket} <- reordered(socket, order) do
      mark_dirty(socket)
    else
      _as_it_was -> socket
    end
  end

  defp take_order(socket, _order), do: socket

  # The regions draw from `@blocks`, which otherwise follow the saved record.
  defp show_taken(socket) do
    blocks =
      Enum.zip_with(socket.assigns.blocks, socket.assigns.block_inputs, fn
        %{field: nil} = block, _input ->
          block

        %{field: field} = block, input ->
          %{block | value: InlineEditing.input_value(input, field)}
      end)

    assign(socket, :blocks, blocks)
  end

  # The id order that swaps block `id` with its neighbour in `dir` (`"up"`/down),
  # plus the target position, or nil if there's no neighbour that way.
  defp neighbor_swap(ids, id, dir) do
    i = Enum.find_index(ids, &(&1 == id))
    j = if dir == "up", do: i && i - 1, else: i && i + 1

    # `is_integer/1` first: an id that is no longer in the working set gives a
    # nil index, and `nil and …` raises rather than answering false.
    if is_integer(i) and j >= 0 and j < length(ids) do
      {ids |> List.replace_at(i, Enum.at(ids, j)) |> List.replace_at(j, id), j}
    end
  end

  # Reorder the working set (both the save inputs and the render descriptors) to
  # match `order`, a list of block-id strings. Returns `:noop` — never a partial
  # order — unless `order` is exactly a permutation of the current block ids, so a
  # stray/missing id (e.g. a not-yet-backfilled null-id block whose sort key is "")
  # can never silently drop a block on the next save.
  defp reordered(socket, order) do
    inputs_by_id = Map.new(socket.assigns.block_inputs, &{to_string(&1["id"]), &1})
    blocks_by_id = Map.new(socket.assigns.blocks, &{to_string(&1.id), &1})
    current = MapSet.new(Map.keys(blocks_by_id))

    if length(order) == map_size(blocks_by_id) and MapSet.equal?(MapSet.new(order), current) do
      inputs = Enum.map(order, &Map.fetch!(inputs_by_id, &1))

      blocks =
        order
        |> Enum.map(&Map.fetch!(blocks_by_id, &1))
        |> Enum.with_index()
        |> Enum.map(fn {block, index} -> %{block | index: index} end)

      {:ok, socket |> assign(:block_inputs, inputs) |> assign(:blocks, blocks)}
    else
      :noop
    end
  end

  # ── adding blocks (#1801) ──────────────────────────────────────────────────

  # The working-set position a new block goes to: after block `at`, or last.
  defp insert_index(blocks, "end"), do: length(blocks)

  defp insert_index(blocks, at) do
    case Enum.find_index(blocks, &(to_string(&1.id) == at)) do
      nil -> nil
      index -> index + 1
    end
  end

  # An empty block of `type` as a `BlockUnion` input map, carrying its stable id.
  defp new_block_input("heading", id), do: %{"id" => id, "_type" => "heading", "level" => 2}
  defp new_block_input("rich_text", id), do: %{"id" => id, "_type" => "rich_text", "body" => []}
  defp new_block_input(type, id), do: %{"id" => id, "_type" => type}

  defp insert_block(socket, index, input, descriptor) do
    socket
    |> update(:block_inputs, &List.insert_at(&1, index, input))
    |> update(:blocks, &reindex(List.insert_at(&1, index, descriptor)))
  end

  defp reindex(blocks) do
    blocks |> Enum.with_index() |> Enum.map(fn {block, index} -> %{block | index: index} end)
  end

  # The working set to write, and the held blocks left out of it: blocks added
  # in this session that are still empty, each with its position so it can go
  # back on the page after the save reloads the record. Heading and quote text
  # is required, so an empty one would fail the whole write — and an empty
  # paragraph is not worth a version. Only NEW blocks are held: an existing
  # heading emptied by its author still fails the save as before, rather than
  # quietly disappearing from the page.
  defp split_held(socket) do
    new_ids = socket.assigns.new_block_ids

    socket.assigns.block_inputs
    |> Enum.zip(socket.assigns.blocks)
    |> Enum.with_index()
    |> Enum.reduce({[], []}, fn {{input, descriptor}, index}, {inputs, held} ->
      if MapSet.member?(new_ids, to_string(input["id"])) and blank_block?(input) do
        {inputs, [{index, input, descriptor} | held]}
      else
        {[input | inputs], held}
      end
    end)
    |> then(fn {inputs, held} -> {Enum.reverse(inputs), Enum.reverse(held)} end)
  end

  # Put held blocks back at their positions, in ascending order so each index
  # is right once the ones before it are in.
  defp restore_held(socket, held) do
    Enum.reduce(held, socket, fn {index, input, descriptor}, socket ->
      index = min(index, length(socket.assigns.blocks))
      insert_block(socket, index, input, descriptor)
    end)
  end

  defp blank_block?(%{"_type" => "rich_text"} = input) do
    blank_text?(KilnCMS.Blocks.PortableText.to_plain_text(input["body"])) and
      blank_text?(input["legacy_html"])
  end

  defp blank_block?(%{"_type" => type} = input) when type in ["heading", "quote"],
    do: blank_text?(input["text"])

  defp blank_block?(_input), do: false

  defp blank_text?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_text?(_value), do: true

  # The block types the add menu offers, in the order shown.
  defp add_choices do
    [
      {"rich_text", gettext("Paragraph"), "hero-bars-3-bottom-left"},
      {"heading", gettext("Heading"), "hero-hashtag"},
      {"quote", gettext("Quote"), "hero-chat-bubble-bottom-center-text"}
    ]
  end

  defp added_label("heading"), do: gettext("Added a heading")
  defp added_label("quote"), do: gettext("Added a quote")
  defp added_label(_type), do: gettext("Added a paragraph")

  defp redirect_to_editor(socket, message) do
    socket |> put_flash(:error, message) |> push_navigate(to: ~p"/editor")
  end

  # ── render ──────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.public locale_links={[]} locale={@record.locale} current_org={@current_org}>
      <%!-- This page renders in the *public* layout so the editor sees the real
            page, which means it inherits none of the console chrome — including
            the environment strip. Typing straight into live content is the last
            place you want to be unsure which deployment you are on (#469). --%>
      <Layouts.environment_banner />
      <Layouts.flash_group flash={@flash} />
      <.edit_bar
        record={@record}
        kind={@kind}
        ct={@ct}
        save_state={@save_state}
        conflict={@conflict}
        gone={@gone}
        restored={@restored}
      />

      <article
        id="in-context-article"
        phx-hook="FocusBlock"
        data-kiln-focus={@focus_block_id}
        class="public-article prose max-w-none"
      >
        <%!-- The delivery templates' `public-*` hooks, so the page being edited
              wears the site's theme preset like the live one (#1682).
              `public-body` is left off the block list on purpose: a preset may
              make it `display: contents`, and the Sortable container needs a
              box of its own to drag within. --%>
        <h1 class="public-title text-3xl font-bold tracking-tight">{@record.title}</h1>

        <p :if={@blocks == []} class="mt-6 text-base-content/70">
          {gettext("This page has no blocks yet. Add one below.")}
        </p>

        <%!-- Announces keyboard reorder moves to screen readers (mirrors #171). --%>
        <p class="sr-only" role="status" aria-live="polite">{@moved_announcement}</p>

        <div id="in-context-blocks" phx-hook="Sortable" class="mt-6 space-y-4">
          <div
            :for={block <- @blocks}
            id={"block-wrap-#{block.id}"}
            data-sort-id={block.id}
            class="group relative"
          >
            <div class="absolute -left-9 top-0 hidden items-center gap-0.5 pr-1 group-hover:flex group-focus-within:flex">
              <span
                data-drag-handle
                aria-label={gettext("Drag to reorder")}
                class="cursor-grab active:cursor-grabbing text-base-content/40 hover:text-base-content/70"
              >
                <.icon name="hero-bars-3" class="size-5" />
              </span>
              <div class="flex flex-col">
                <button
                  type="button"
                  phx-click="move_block"
                  phx-value-id={block.id}
                  phx-value-dir="up"
                  disabled={block.index == 0}
                  aria-label={gettext("Move block up")}
                  class="text-base-content/40 hover:text-base-content/70 disabled:opacity-30"
                >
                  <.icon name="hero-chevron-up" class="size-4" />
                </button>
                <button
                  type="button"
                  phx-click="move_block"
                  phx-value-id={block.id}
                  phx-value-dir="down"
                  disabled={block.index == length(@blocks) - 1}
                  aria-label={gettext("Move block down")}
                  class="text-base-content/40 hover:text-base-content/70 disabled:opacity-30"
                >
                  <.icon name="hero-chevron-down" class="size-4" />
                </button>
              </div>
              <button
                :if={MapSet.member?(@new_block_ids, to_string(block.id))}
                type="button"
                phx-click="remove_block"
                phx-value-id={block.id}
                aria-label={gettext("Remove this new block")}
                title={gettext("Remove this new block")}
                class="text-base-content/40 hover:text-error"
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>
            <.block block={block} region_version={@region_version} />
            <%!-- Inside the wrap, not beside it: the Sortable container's
                  direct children are the draggable blocks. --%>
            <.add_control at={to_string(block.id)} add_at={@add_at} kind={@kind} record={@record} />
          </div>
        </div>

        <.add_control
          at="end"
          add_at={@add_at}
          kind={@kind}
          record={@record}
          prominent
        />
      </article>
    </Layouts.public>
    """
  end

  # A fixed toolbar naming what's being edited, its save state, and the escape
  # hatches to the structured editor / published page.
  attr :record, :any, required: true
  attr :kind, :any, required: true
  attr :ct, :map, required: true
  attr :save_state, :atom, required: true
  attr :conflict, :boolean, required: true
  attr :gone, :boolean, required: true
  attr :restored, :boolean, required: true

  defp edit_bar(assigns) do
    ~H"""
    <div
      id="in-context-edit-bar"
      phx-hook="InlineUnsaved"
      data-state={@save_state}
      data-version={@record.lock_version}
      class="sticky top-0 z-40 -mx-4 mb-6 flex flex-wrap items-center justify-between gap-3 border-b border-base-content/10 bg-base-100/95 px-4 py-3 backdrop-blur sm:-mx-6 sm:px-6 lg:-mx-8 lg:px-8"
    >
      <div class="flex items-center gap-2 text-sm">
        <span class="inline-flex items-center gap-1.5 rounded bg-primary/10 px-2 py-1 font-medium text-primary-ink">
          <.icon name="hero-pencil-square" class="size-4" />
          {gettext("Editing in place")}
        </span>
        <span class="text-base-content/70">
          {gettext("State:")} <span class="font-medium">{@record.state}</span>
        </span>
        <%!-- The variant being edited (#3370): a locale-less link opens a
             slug's one readable variant whatever its locale, so say which. --%>
        <span
          id="in-context-locale"
          class="rounded border border-base-content/15 px-1.5 py-0.5 font-mono text-xs uppercase text-base-content/70"
        >
          {@record.locale}
        </span>
        <span
          id="in-context-save-state"
          data-state={@save_state}
          class="text-xs text-base-content/60"
        >
          {save_label(@save_state)}
        </span>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <button
          type="button"
          phx-click="save"
          disabled={@conflict}
          title={@restored && gettext("Reload to keep editing; saving is paused after a restore.")}
          class="btn btn-sm btn-primary disabled:opacity-50"
        >
          {gettext("Save")}
        </button>
        <.link
          navigate={~p"/editor/content/#{@kind}/#{@record.id}"}
          class="btn btn-sm btn-default"
        >
          {gettext("Open full editor")}
        </.link>
        <.link
          :if={@record.state == :published}
          href={published_path(@ct, @record)}
          target="_blank"
          rel="noopener noreferrer"
          class="btn btn-sm btn-default"
        >
          {gettext("View published")} &nearr;
          <span class="sr-only">{gettext("(opens in a new tab)")}</span>
        </.link>
      </div>

      <div
        :if={@conflict}
        id="in-context-conflict"
        role="alert"
        class="w-full rounded border border-warning/50 bg-warning/10 px-3 py-2 text-sm"
      >
        <%= if @gone do %>
          {gettext(
            "This content was moved to the trash or deleted, so your changes can't be saved. Copy anything you need before leaving."
          )}
          <.link navigate={~p"/editor"} class="btn-link ml-2 font-medium underline">
            {gettext("Back to content")}
          </.link>
        <% else %>
          <span :if={@restored} id="in-context-restored">
            {gettext(
              "This content was restored from the trash. Reload to keep editing. Copy anything you typed since it was trashed first: Reload replaces it."
            )}
          </span>
          <span :if={!@restored}>{gettext("Someone else saved changes to this content.")}</span>
          <button type="button" phx-click="reload" class="btn-link ml-2 font-medium underline">
            {gettext("Reload latest")}
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  # "Add a block" (#1801): a button that opens a small menu of the block types
  # that can be written in place, at one position. Between blocks it stays
  # quiet until the block is hovered or focused; at the end of the page
  # (`prominent`) it is always visible, since that is where authors look.
  attr :at, :string, required: true
  attr :add_at, :string, default: nil
  attr :kind, :any, required: true
  attr :record, :any, required: true
  attr :prominent, :boolean, default: false

  defp add_control(%{add_at: at, at: at} = assigns) do
    ~H"""
    <div
      id={"add-menu-#{@at}"}
      role="group"
      aria-label={gettext("Add a block")}
      phx-window-keydown="close_add"
      phx-key="Escape"
      class="not-prose mt-3 flex flex-wrap items-center gap-2 rounded-lg border border-base-content/15 bg-base-100 p-2 text-sm shadow-sm"
    >
      <span class="px-1 text-base-content/60">{gettext("Add:")}</span>
      <button
        :for={{type, label, icon} <- add_choices()}
        type="button"
        phx-click="add_block"
        phx-value-type={type}
        phx-value-at={@at}
        class="btn btn-sm btn-default"
      >
        <.icon name={icon} class="size-4" /> {label}
      </button>
      <.link
        navigate={~p"/editor/content/#{@kind}/#{@record.id}"}
        class="px-1 text-base-content/70 underline hover:text-base-content"
      >
        {gettext("Other block types (full editor)")}
      </.link>
      <button
        type="button"
        phx-click="close_add"
        aria-label={gettext("Close")}
        class="ml-auto text-base-content/50 hover:text-base-content"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </button>
    </div>
    """
  end

  defp add_control(assigns) do
    ~H"""
    <div class={
      [
        "not-prose",
        if(@prominent,
          do: "mt-6",
          # Absolutely placed in the gap below the block, so the page being
          # edited keeps the live page's spacing until the author reaches for it.
          else:
            "absolute left-0 top-full z-10 -translate-y-1 opacity-0 transition-opacity group-hover:opacity-100 group-focus-within:opacity-100 focus-within:opacity-100"
        )
      ]
    }>
      <button
        id={"add-block-#{@at}"}
        type="button"
        phx-click="open_add"
        phx-value-at={@at}
        class={[
          "inline-flex items-center gap-1.5 rounded text-sm transition-colors",
          if(@prominent,
            do:
              "w-full justify-center border border-dashed border-base-content/25 px-3 py-2 text-base-content/70 hover:border-primary/60 hover:text-base-content",
            else: "bg-base-100 px-1.5 py-0.5 text-base-content/50 shadow-sm hover:text-base-content"
          )
        ]}
      >
        <.icon name="hero-plus" class="size-4" />
        {if @prominent, do: gettext("Add a block"), else: gettext("Add a block here")}
      </button>
    </div>
    """
  end

  attr :block, :map, required: true
  attr :region_version, :integer, required: true

  # Inline heading — a `contenteditable` heading at the block's own level
  # (#2769), sized by the same `.kiln-block h1`..`h6` rules as the public page.
  # No whitespace inside the tag (`phx-no-format`): the InlineText hook reads
  # the region's text back, and the `:empty` placeholder needs a truly empty
  # element.
  defp block(%{block: %{type: "heading"}} = assigns) do
    assigns = assign(assigns, :tag, "h#{KilnCMS.Blocks.Heading.level(assigns.block.struct)}")

    ~H"""
    <div class="kiln-block">
      <.dynamic_tag
        phx-no-format
        tag_name={@tag}
        id={InlineEditing.region_id(@block, @region_version)}
        phx-hook="InlineText"
        phx-update="ignore"
        contenteditable="true"
        role="textbox"
        aria-label={gettext("Edit heading")}
        data-kiln-block-id={@block.id}
        data-placeholder={gettext("Type a heading")}
        class="min-h-[1.5em] outline-none focus:ring-2 focus:ring-primary/40 focus:ring-offset-2 empty:before:text-base-content/40 empty:before:content-[attr(data-placeholder)]"
      >{@block.value}</.dynamic_tag>
    </div>
    """
  end

  defp block(%{block: %{type: "quote"}} = assigns) do
    ~H"""
    <div class="kiln-block">
      <blockquote
        id={InlineEditing.region_id(@block, @region_version)}
        phx-hook="InlineText"
        phx-update="ignore"
        contenteditable="true"
        role="textbox"
        aria-label={gettext("Edit quote")}
        data-kiln-block-id={@block.id}
        data-placeholder={gettext("Type a quote")}
        class="min-h-[1.5em] border-l-4 border-base-300 pl-3 italic outline-none focus:ring-2 focus:ring-primary/40 empty:before:text-base-content/40 empty:before:content-[attr(data-placeholder)]"
      >{@block.value}</blockquote>
    </div>
    """
  end

  # Inline rich text — a TipTap editor is mounted into this region (seeded from
  # `data-content`); a floating toolbar appears on focus. `phx-update="ignore"`
  # hands the DOM to TipTap; the seed HTML keeps the region readable without JS.
  # The value is rich-text HTML the `BlockUnion` cast sanitized on write (same
  # allowlist as public delivery), so raw rendering is safe here.
  # sobelow_skip ["XSS.Raw"]
  defp block(%{block: %{type: "rich_text"}} = assigns) do
    ~H"""
    <div class="kiln-block">
      <div
        id={InlineEditing.region_id(@block, @region_version)}
        phx-hook="InlineRichText"
        phx-update="ignore"
        data-kiln-block-id={@block.id}
        data-kiln-block-mode="html"
        data-content={@block.value}
        data-editor-label={gettext("Edit rich text")}
        class="rounded outline-none focus-within:ring-2 focus-within:ring-primary/40"
      >
        {Phoenix.HTML.raw(@block.value)}
      </div>
    </div>
    """
  end

  # Read-only blocks (image, divider, embed, form, media, custom): rendered
  # through the shared public component, un-editable in Phase 1. A fragment
  # shows its inlined body here, still one card that drags as one.
  defp block(assigns) do
    assigns = assign(assigns, :views, read_only_views(assigns.block))

    ~H"""
    <div class="kiln-block relative" title={gettext("Edit this block in the full editor")}>
      <BlockComponents.render_block :for={view <- @views} block={view} />
    </div>
    """
  end

  # A minimal legacy-shaped map for the public renderer. Media enrichment
  # (srcset/focal) is a delivery concern; the edit surface renders the plain
  # source, which is enough to keep the page's shape recognizable.
  #
  # Everything goes through the shared thin-map builder, so a block that carries
  # data-side fields — a `columns` container's children (#335), the GEO blocks'
  # items/steps/citation (#357), a gallery's images or an accordion's panels
  # (#482) — shows them here without this module knowing which blocks those are.
  #
  # This used to be a hardcoded `when mod in [...]` list beside a hand-written
  # fallback, which meant every new data-carrying block rendered blank on this
  # surface until someone remembered to add it. The builder already has a total
  # fallback of its own, so there is nothing for the list to protect.
  #
  # The views come from `put_read_only_views/2`; a descriptor without them
  # renders its struct un-expanded, which reads nothing.
  defp read_only_views(%{views: views}), do: views
  defp read_only_views(%{struct: struct}), do: BlockComponents.view_blocks([struct])

  # Stable-id region element id, keyed by `region_version` so a save/restore
  # remounts the region and reloads its content.

  defp published_path(ct, record) do
    prefix = if record.locale == KilnCMS.I18n.default_locale(), do: "", else: "/#{record.locale}"
    "#{prefix}#{ContentTypes.public_prefix(ct)}/#{record.slug}"
  end

  defp save_label(:saved), do: gettext("All changes saved")
  defp save_label(:saving), do: gettext("Saving…")
  defp save_label(:unsaved), do: gettext("Unsaved changes")
  defp save_label(:error), do: gettext("Save failed")
end
