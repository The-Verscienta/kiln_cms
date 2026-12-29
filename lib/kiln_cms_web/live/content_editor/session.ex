defmodule KilnCMSWeb.ContentEditor.Session do
  @moduledoc """
  Autosave, advisory collaboration state, and presence plumbing for the
  content editor, attached as `on_mount` lifecycle hooks (#1311): the
  `handle_info` traffic for presence diffs, typing indicators, field locks,
  peer saves and the autosave timer, plus the `handle_event` heads for field
  focus, the lock takeover and block presence — all intercepted before
  `KilnCMSWeb.ContentEditorLive`'s own callbacks. Messages and events this
  module doesn't own pass through untouched (`{:cont, socket}`).

  ## Field locks

  Focusing an input acquires an advisory lock on that field from
  `KilnCMS.Collab.FieldLock`, the per-record process that orders every
  session's focus events; blurring releases it. The lock map it announces is
  what `@field_locks` (and the derived `@cursors` badges) render from, so a
  field held by another session is readonly here until they blur, leave, go
  idle, or are taken over.

  The takeover runs in three messages. The taker's `confirm_takeover` asks the
  lock process, which sends the holder `{:lock_flush, _, field}`; the holder
  pushes `flush_body` to its client so the rich-text hook sends whatever still
  sits in its debounce (`rich_text_body`, then `body_flushed`), persists a
  pending draft autosave (the version snapshot), and answers `flushed/2` — or
  the `:flush_fallback` timer answers for a client that does not. Then the
  lock transfers: the holder gets `{:lock_taken, _, field, by}` and a note,
  the taker gets `{:lock_granted, _, field}`, and a taker with no unsaved
  text reloads the record so the flushed text is what it edits. Its unsaved
  Settings and record cards are kept, or the reload is held back for them.

  After a reconnect the page is on a new process while the old one may not have
  noticed yet, and still holds the field. The new one knows it for its own
  (`FieldLock.returns_to?/2`, #3978): its locks do not count here, and the
  `field_focus` the page sends as it comes back takes the field over from it and
  frees any other. In no field, the page sends `field_blur`, which frees all.

  ## Trash, purge and restore

  `{:content_lifecycle, event, id}` arrives on the collab topic when the
  document is trashed, purged or restored anywhere
  (`KilnCMS.CMS.Changes.BroadcastContentLifecycle`, #2529). The message is
  only a cue: the record is re-read with this session's actor. A trash or
  purge it can confirm puts the editor into the gone state (`flag_gone/1`)
  without waiting for a write; a restore turns a gone editor into a reload
  offer (`flag_restored/1`). A message that never arrives still leaves the
  next refused write to find out (#2332).

  The same message about another record, one open in a record card
  (#3582), passes through to the LiveView, which hands it to the card
  (`KilnCMSWeb.ContentEditor.InlineLifecycle`).

  The record lifecycle stays in the LiveView: actually persisting an autosave
  and taking in a peer's save — a rebuild for an idle session, a hold (and a
  conflict, for unsaved text) otherwise — re-enter it through
  `ContentEditorLive.do_autosave/1` and
  `ContentEditorLive.refresh_saved_record/2`.

  Function bodies are moved verbatim from `KilnCMSWeb.ContentEditorLive`.
  """

  import Phoenix.Component, only: [assign: 3]
  import KilnCMSWeb.AccessHold, only: [attach_hook: 4]
  import Phoenix.LiveView, only: [clear_flash: 2, push_event: 3, put_flash: 3]
  import KilnCMSWeb.ContentEditor.Preview, only: [broadcast_preview: 1, refresh_preview: 1]

  import KilnCMSWeb.ContentEditor.Shared,
    only: [changeset_errors: 1, cursors_from_locks: 2, field_label: 1]

  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Collab.FieldLock
  alias KilnCMSWeb.ContentEditorLive
  alias KilnCMSWeb.IdleSession
  alias KilnCMSWeb.Presence

  # Idle delay before a draft is autosaved after the last edit. Configurable so
  # tests can shorten it.
  @autosave_debounce_ms Application.compile_env(
                          :kiln_cms,
                          [:editor, :autosave_debounce_ms],
                          2_000
                        )

  # How long a "typing…" survives without another keystroke. Long enough to
  # bridge the gap between words, short enough that a closed tab stops typing
  # while the reader is still looking at the composer.
  @typing_ttl :timer.seconds(3)

  # How long a holder asked to flush waits for its client's `body_flushed`
  # before answering the lock anyway. Longer than the 300 ms `phx-debounce` /
  # rich-text push debounce, so a keystroke already typed reaches the server
  # first; well inside the lock's own 3 s flush timeout, so the lock never has
  # to give up on a healthy session.
  @flush_fallback_ms Application.compile_env(:kiln_cms, [:editor, :flush_fallback_ms], 700)

  # Longer than any field's name in the form: a reported name is kept.
  @max_field_name 500

  def on_mount(:default, _params, _session, socket) do
    {:cont,
     socket
     |> attach_hook(:editor_session_info, :handle_info, &info/2)
     |> attach_hook(:editor_session_events, :handle_event, &event/3)}
  end

  # ── handle_info hooks ───────────────────────────────────────────────────────

  # An unsaved new document (`/editor/content/:type/new`) has no record, and
  # every hook below is keyed on one (lock topic, presence, autosave). Pass
  # through; `ContentEditorLive` handles or drops it.
  defp info(_message, %{assigns: %{record: nil}} = socket), do: {:cont, socket}

  # A pop-out preview window opened or closed — flip the broadcast gate.
  defp info(
         %Phoenix.Socket.Broadcast{event: "presence_diff", topic: "previewing:" <> _},
         socket
       ) do
    open? = Presence.previews_open?(socket.assigns.kind, socket.assigns.record.id)
    socket = assign(socket, :preview_open?, open?)
    # Catch the window up with the latest unsaved edits the moment it opens.
    if open?, do: broadcast_preview(socket)
    {:halt, socket}
  end

  defp info(%Phoenix.Socket.Broadcast{event: "presence_diff"}, socket) do
    editors = Presence.editors(socket.assigns.kind, socket.assigns.record.id)
    # The focus badges are NOT pruned here: a lock outlives its holder's
    # presence entry by the grace period, and the badge should say so.
    socket = assign(socket, :editors, editors)

    # If the departing persister left us in charge while we hold live-synced
    # edits, take over persistence by scheduling the autosave we suppressed.
    socket =
      if socket.assigns.save_state == :synced and persister?(socket),
        do: mark_dirty(socket),
        else: socket

    {:halt, socket}
  end

  # Someone is typing into a block's composer. Transient: no row, no Presence
  # entry, just an assign that expires on its own (see `note_typing/3`). Our
  # own echo is dropped — a composer that told you *you* were typing would be
  # both useless and permanently on.
  defp info({:typing, user_id, name, block_id}, socket) do
    if user_id == socket.assigns.actor.id do
      {:halt, socket}
    else
      {:halt, note_typing(socket, block_id, name)}
    end
  end

  # A typing indicator aged out. Keyed on `{block_id, name}` rather than a
  # blanket clear, so one peer falling silent doesn't erase another who is
  # still going.
  defp info({:typing_expired, block_id, name}, socket),
    do: {:halt, clear_typing(socket, block_id, name)}

  # Coarse block ops from `Collab.apply_op/4` ride the topic the editor
  # subscribes to for discussions. It applies block edits through the form and
  # the CRDT channel rather than this message, so there is nothing to do — but
  # the clause has to exist, because an unmatched `handle_info` takes the
  # editor down with a `FunctionClauseError`.
  defp info({:block_op, _op}, socket), do: {:halt, socket}

  # The record's lock map changed — somebody focused, blurred, left, idled
  # out, or was taken over. The full map arrives every time, so nothing here
  # has to be reconciled.
  defp info({:field_locks, topic, locks}, socket) do
    if topic == lock_topic(socket),
      do: {:halt, assign_locks(socket, locks)},
      else: {:halt, socket}
  end

  # The lock asks this holder to flush before a takeover: first the client
  # hands over what still sits in its debounce (`flush_body` → the rich-text
  # hook answers `rich_text_body` then `body_flushed`), then the pending
  # autosave persists it, only then the transfer. A client that does not
  # answer within the fallback window is not waited for.
  defp info({:lock_flush, _topic, field}, socket) do
    Process.send_after(self(), :flush_fallback, @flush_fallback_ms)

    {:halt,
     socket
     |> assign(:flushing, [field | socket.assigns.flushing])
     |> push_event("flush_body", %{field: field})}
  end

  defp info(:flush_fallback, socket) do
    if socket.assigns.flushing == [],
      do: {:halt, socket},
      else: {:halt, finish_flush(socket)}
  end

  # Somebody took a field from this session. The lock map broadcast has
  # already made it readonly; this is the note saying who, and where the text
  # this session had typed now stands. Only `:saved` earns "saved": a collab
  # non-persister's `:synced` covers the shared prose, not a title it typed.
  defp info({:lock_taken, _topic, field, by}, socket) do
    label = field_label(field)

    note =
      if socket.assigns.save_state == :saved,
        do:
          gettext("%{name} took over “%{field}”. Your changes are saved.",
            name: by.name,
            field: label
          ),
        else:
          gettext(
            "%{name} took over “%{field}”. Your unsaved changes are still in this form.",
            name: by.name,
            field: label
          )

    {:halt, put_flash(socket, :info, note)}
  end

  # The takeover this session asked for went through. The displaced holder's
  # flush persisted whatever it had (a draft autosaves), so a session with no
  # unsaved text of its own reloads the record and edits the flushed text,
  # unless that would drop unsaved Settings or a record card's edits
  # (`ContentEditorLive.reload_taken_over/1`, #3771). A session with unsaved
  # text keeps its form, since reloading would throw it away, and its next
  # save meets the optimistic lock as any stale writer does. Either way the
  # client is told to put the caret in the field.
  # A live document autosaves into its working copy the way a draft does into
  # its row, so it reloads the same way (#2786).
  defp info({:lock_granted, _topic, field}, socket) do
    socket =
      if autosaves?(socket) and socket.assigns.save_state == :saved,
        do: ContentEditorLive.reload_taken_over(socket),
        else: socket

    {:halt, push_event(socket, "lock_granted", %{field: field})}
  end

  # Another editor of this item persisted a write (#694).
  #
  # In a collaborative session only the elected persister autosaves — everyone
  # else stands down, so their `assign_record/2` never runs again and their
  # `@record` and `@versions` stay at whatever they were on mount. The version
  # list silently stopped growing, and #467 turned that into a confidently wrong
  # statement: pick the creation version against **Current draft** and the modal
  # says "These two versions are identical" while the live document says
  # otherwise. That is exactly the wrong-document diff the compare path refuses
  # to show everywhere else.
  #
  # The version list always follows (it drags an open comparison along with it
  # through `refresh_compare/2`). The record itself moves only together with
  # the form built from it: an idle session is rebuilt from the save, and a
  # session with edits of its own keeps both, so nothing it is typing is
  # thrown away and its next save still meets the optimistic lock (#2775).
  # The full rule is `ContentEditorLive.refresh_saved_record/2`'s.
  defp info({:record_saved, from}, socket) do
    # `{pid, nonce}` since #3972; a bare pid from a node still on the release
    # before, or from the SEO table, which has no form.
    {pid, nonce} = if is_tuple(from), do: from, else: {from, nil}

    if pid == self() do
      # Our own echo; `assign_record/2` already ran. Keyed on the PID, not the
      # actor id: one person with the document open in two tabs is two sessions
      # with two stale views, and an actor-id guard silently excluded exactly
      # that case — the reported symptom reproduces for one person in two
      # windows.
      {:halt, socket}
    else
      {:halt, ContentEditorLive.refresh_saved_record(socket, nonce)}
    end
  end

  # Debounced draft autosave fired by the timer scheduled in `mark_dirty/1`.
  defp info(:autosave, socket), do: {:halt, perform_autosave(socket)}

  # This session's own `broadcast_preview/1` echoing back (or another
  # editor's) — `PreviewLive` is the intended audience, not us.
  defp info({:preview_update, _payload}, socket), do: {:halt, socket}

  # `PreviewLive`'s own "switch locale variant" broadcast (#1252 review), sent
  # on the same topic the editor subscribes to so it can pick up comments
  # written elsewhere (#946) — that pop-out's audience, not this LiveView's.
  # Left unhandled before this, a variant switch in the preview pane crashed
  # every open editor subscribed to the same content with a
  # `FunctionClauseError`; ignored here the same way `{:preview_update, _}`
  # already is.
  defp info({:preview_switch, _id}, socket), do: {:halt, socket}

  # About another record: one open in a reference field's record card, whose
  # topic this session also listens on while the card is open (#3582). The
  # LiveView hands it to that card (`InlineLifecycle.route/3`).
  defp info({:content_lifecycle, _event, id}, %{assigns: %{record: %{id: own}}} = socket)
       when id != own,
       do: {:cont, socket}

  # The document was trashed or purged somewhere — another tab, the bulk bar,
  # the API, a background sweep (#2529, `Changes.BroadcastContentLifecycle`).
  # The message carries no row, so it is only a cue: the record is re-read
  # with this session's own actor, and only a read that finds nothing puts the
  # editor into the gone state. A restore that overtook the message leaves it
  # as it was. A session already gone (its own trash included) ignores it.
  defp info({:content_lifecycle, event, id}, socket) when event in [:trashed, :purged] do
    %{record: record, gone: gone} = socket.assigns

    if id == record.id and not gone and ContentEditorLive.gone?(socket),
      do: {:halt, flag_gone(socket)},
      else: {:halt, socket}
  end

  # The document came back from the trash (#2529). Only a gone session
  # reacts, and only once its re-read finds the row: it becomes a reload
  # offer (the banner's "Reload latest", which asks before discarding). No
  # reload of its own, which would throw away what the person typed, and no
  # resumed autosave, whose saves would overwrite the restored document.
  defp info({:content_lifecycle, :restored, id}, socket) do
    %{kind: kind, record: record, actor: actor, current_org: org, gone: gone} = socket.assigns

    with true <- id == record.id and gone,
         {:ok, _record} <- ContentEditorLive.fetch(kind, id, actor, org) do
      {:halt, flag_restored(socket)}
    else
      _ -> {:halt, socket}
    end
  end

  # Not ours — the LiveView's own `handle_info` heads (discussions, comment
  # reloads) take it from here.
  defp info(_message, socket), do: {:cont, socket}

  # ── handle_event hooks ──────────────────────────────────────────────────────

  # No record, no lock topic: see the matching `info/2` guard above.
  defp event(_event, _params, %{assigns: %{record: nil}} = socket), do: {:cont, socket}

  # Said again by the page as it comes back, it keeps a lock but takes none: a
  # tab left open must not hold a field past the idle rule (#3978).
  defp event("field_focus", %{"field" => field} = params, socket) when is_binary(field) do
    ask = if IdleSession.resent?(params), do: &FieldLock.resume/4, else: &FieldLock.acquire/4
    {:halt, focus_field(socket, field, ask)}
  end

  # An input's blur names its field. One this session has already moved on from
  # is no news, and must not cost it the field it is in now.
  defp event("field_blur", %{"field" => field}, %{assigns: %{self_field: current}} = socket)
       when field != current,
       do: {:halt, socket}

  defp event("field_blur", _params, socket) do
    release_earlier(socket, nil)
    {:halt, blur_field(socket)}
  end

  # Which field holds typing the browser has not sent (`FormFocus`, #3877).
  # A note for the next rebuild and nothing else: it takes and moves no field
  # lock, so a name no field has costs its sender a needless banner at most.
  defp event("unsent_field", %{"field" => field, "stamp" => stamp}, socket)
       when (is_nil(field) or (is_binary(field) and byte_size(field) <= @max_field_name)) and
              is_binary(stamp),
       do: {:halt, ContentEditorLive.note_unsent_field(socket, field, stamp)}

  defp event("unsent_field", _params, socket), do: {:halt, socket}

  # A click on a locked field (or its badge): open the takeover dialog for it,
  # with the holder as it stands. Nothing to ask about a field nobody else
  # holds — a stale click after the holder blurred is just a click.
  defp event("ask_takeover", %{"field" => field}, socket) when is_binary(field) do
    case Map.get(socket.assigns.field_locks, field) do
      %{pid: pid} = holder when pid != self() ->
        {:halt, assign(socket, :takeover, %{field: field, holder: holder})}

      _free_or_mine ->
        {:halt, socket}
    end
  end

  defp event("ask_takeover", _params, socket), do: {:halt, socket}

  defp event("cancel_takeover", _params, socket), do: {:halt, assign(socket, :takeover, nil)}

  # The dialog closes at once either way: `:ok` means the field was free (or
  # its holder gone) and the lock map broadcast already made it ours;
  # `:pending` means the holder is flushing and `{:lock_granted, _, _}` follows.
  defp event("confirm_takeover", _params, socket) do
    case socket.assigns.takeover do
      nil ->
        {:halt, socket}

      %{field: field} ->
        FieldLock.takeover(lock_topic(socket), field, lock_user(socket), self())
        {:halt, assign(socket, :takeover, nil)}
    end
  end

  # The rich-text hook's answer to `flush_body`: its `rich_text_body` (if it
  # had one pending) is already in, so the flush can settle now rather than
  # on the fallback timer.
  defp event("body_flushed", %{"field" => field}, socket) when is_binary(field) do
    if field in socket.assigns.flushing,
      do: {:halt, finish_flush(socket)},
      else: {:halt, socket}
  end

  # A keystroke: activity for the idle rule and the takeover dialog's
  # "is typing right now" — then on to the LiveView's own handler. Not one the
  # page sends again by itself after a reconnect (#3972).
  defp event(event, params, socket) when event in ["validate", "rich_text_body"] do
    if IdleSession.resent?(params), do: {:cont, socket}, else: {:cont, touch_lock(socket)}
  end

  # Block-scoped presence (advisory only — nothing here locks a block). The
  # browser sends the focused block on `focusin` and an explicit `nil` on
  # `focusout`, so both shapes are legitimate and each gets its own guarded
  # head rather than one that binds whatever arrives (#764). An empty string is
  # a blur too — a card rendered before its block had an id.
  defp event("presence_focus", %{"bid" => block_id}, socket)
       when is_binary(block_id) and block_id != "",
       do: {:halt, focus_block(socket, block_id)}

  defp event("presence_focus", %{"bid" => block_id}, socket)
       when is_binary(block_id) or is_nil(block_id),
       do: {:halt, focus_block(socket, nil)}

  defp event("presence_focus", _params, socket), do: {:halt, socket}

  defp event(_event, _params, socket), do: {:cont, socket}

  # ── dirty tracking + draft autosave ─────────────────────────────────────────

  # Every form-mutating event funnels through here. Drafts autosave. A LIVE
  # document autosaves its text too — into the working copy, never the
  # published columns (docs/working-copy.md) — while its settings are changed
  # deliberately via the explicit Save button and go live at once; `scope`
  # says which kind of edit this was (`:text` is the title or the body,
  # `:settings` everything else; `:room_text` is a rich-text body, which the
  # collaboration room holds too). In-review/archived content only flips the
  # dirty indicator (and the UnsavedGuard hook warns before navigating away).
  #
  # Under active collaboration (CRDT prototype), only ONE editor persists:
  # concurrent autosaves would race the optimistic lock even though the
  # rich-text content has already converged. The persister's TipTap mirrors
  # remote CRDT edits into its own form, so its autosave covers everyone's
  # typing; the others show `:synced` instead of autosaving (their edits to
  # non-CRDT fields still save via the explicit Save button). `synced_own?`
  # says there are such edits: the page may be sent away without a question
  # only when there are none (#3941, `data-synced`).
  def mark_dirty(socket, scope \\ :text) do
    socket = refresh_preview(socket)

    cond do
      # Saving is paused until "Reload latest" (#3877), so no autosave is
      # scheduled and the edit stays in the form. The lock would not always
      # refuse it: a hold can leave this session on the current lock version,
      # and so can a restore from the trash (#2529). Nor for a gone record
      # (#2332): there is nothing to save to.
      socket.assigns.conflict or socket.assigns.gone ->
        assign(socket, :save_state, :unsaved)

      published?(socket) and scope == :settings ->
        assign(socket, :settings_dirty?, true)

      not autosaves?(socket) ->
        assign(socket, :save_state, :unsaved)

      collab_active?(socket) and not persister?(socket) ->
        socket
        |> cancel_autosave_timer()
        |> assign(:synced_own?, holds_own_edits?(socket, scope))
        |> assign(:save_state, :synced)

      true ->
        socket
        |> cancel_autosave_timer()
        |> assign(:autosave_timer, Process.send_after(self(), :autosave, @autosave_debounce_ms))
        # `:pending` from the moment of edit: the change is queued behind the
        # debounce, and the indicator keeps showing the last save's stamp
        # rather than a "Saving…" that no request is behind yet. Resolves to
        # `:saved`/`:error` when the flush lands.
        |> assign(:save_state, :pending)
    end
  end

  # Whether the form holds edits nobody else saves, this one (`scope`) included.
  # Any unsaved state but `:synced` doesn't say what it holds, so it counts.
  defp holds_own_edits?(_socket, scope) when scope != :room_text, do: true
  defp holds_own_edits?(%{assigns: %{save_state: :saved}}, _scope), do: false
  defp holds_own_edits?(%{assigns: %{save_state: :synced, synced_own?: own?}}, _scope), do: own?
  defp holds_own_edits?(_socket, _scope), do: true

  # More than one editor present with the CRDT prototype on — text edits flow
  # through the shared Y.Doc rather than each session's form. Public for
  # `ContentEditorLive.refresh_saved_record/2`, which must not raise a conflict
  # on a session whose text another editor persists for it. Not for a tab whose
  # blocks fell back to single-user editors (#2772): its text never reached the
  # room, so nobody else can persist it. Nor when every other editor present is
  # such a tab (#3387): the room then has no other writer to persist this
  # session's text, and a solo peer's save is a real conflict for it.
  @doc false
  def collab_active?(socket),
    do:
      socket.assigns.collab_token != nil and not socket.assigns.collab_solo? and
        length(collab_peers(socket.assigns.editors)) > 1

  # The designated persisting editor: lowest user id among those present — the
  # same deterministic tie-break the advisory field locks use, so every
  # session elects the same one without coordination.
  #
  # Only users with a tab in the room stand (#3387). A user whose every tab
  # fell back to single-user editing (`collab_unavailable`, #2772; the
  # presence meta's `solo`) holds none of the room's text, so electing them
  # would leave the room with nobody saving it. They stay in the roster.
  #
  # Known and not fixed (#3387): the room's server-side checkpoint
  # (`Crdt.Checkpoint`, run when the last *room* client leaves) and a solo
  # tab's own autosave are two writers of the same rich-text blocks, and a
  # solo tab never attaches to the room, so the checkpoint does not wait for
  # it. The checkpoint reads the record fresh, so it replaces the bodies a
  # solo tab saved before it with the room's text (the solo save stays in the
  # version history); the solo tab's next save then fails the optimistic lock
  # and shows the conflict banner. See `docs/collaborative-editing-spike.md`.
  defp persister?(%{assigns: %{actor: actor, editors: editors}}), do: persister?(actor, editors)

  # The same election from the render's assigns: the rich-text host carries it
  # as `data-collab-persister`, so only the persister's tab mirrors the edits
  # other peers make into its form (`rich_text_mirror`, #3462). Every other
  # tab has nothing to save them for.
  @doc false
  def persister?(actor, editors) do
    case collab_peers(editors) do
      [] -> true
      peers -> actor.id == peers |> Enum.map(& &1.id) |> Enum.min()
    end
  end

  # The editors whose text is in the room: everyone but users whose every tab
  # edits single-user (`Presence.editors/2`'s `solo?`).
  defp collab_peers(editors), do: Enum.reject(editors, &Map.get(&1, :solo?, false))

  # A timer scheduled before the record went (#2332): there is no row to save to.
  @doc false
  def perform_autosave(%{assigns: %{gone: true}} = socket),
    do: assign(socket, :autosave_timer, nil)

  # Nor while saving is paused, before "Reload latest" (see `mark_dirty/2`).
  def perform_autosave(%{assigns: %{conflict: true}} = socket),
    do: assign(socket, :autosave_timer, nil)

  # Nor while a Save cascade (#2283) is saving the record cards (#3248): the
  # parent is written once they are, and a second write now would race it.
  # The text stays `:pending`; the cascade's own write takes it, and a stopped
  # cascade re-arms the timer (`ContentEditorLive`'s `resume_autosave/1`).
  def perform_autosave(%{assigns: %{cascade: %{}}} = socket),
    do: assign(socket, :autosave_timer, nil)

  def perform_autosave(%{assigns: %{save_state: :pending}} = socket) do
    cond do
      not autosaves?(socket) ->
        assign(socket, :autosave_timer, nil)

      # A lower-id editor joined between scheduling and firing — stand down;
      # they persist from here.
      collab_active?(socket) and not persister?(socket) ->
        # What is waiting may be a title, which they don't have.
        socket
        |> assign(:autosave_timer, nil)
        |> assign(:synced_own?, true)
        |> assign(:save_state, :synced)

      true ->
        ContentEditorLive.do_autosave(socket)
    end
  end

  # Stale timer (already saved, or state moved on) — no-op.
  def perform_autosave(socket), do: assign(socket, :autosave_timer, nil)

  # Stop autosaving and put the editor into a conflict state until the user
  # reloads. Surface a flash so a blocked Save gets immediate feedback (#137) —
  # the Save button is also disabled while `@conflict` is set.
  #
  # A write is also refused with `StaleRecord` when the record was moved to the
  # trash or purged since this session loaded it (#2332). Reloading cannot help
  # then, so the record is looked for first and a gone one gets `flag_gone/1`.
  #
  # `message` replaces the flash for a caller whose refused write was not a
  # save — a version restore (#2618). The gone branch keeps its own message.
  def flag_conflict(socket, message \\ nil) do
    if ContentEditorLive.gone?(socket) do
      flag_gone(socket)
    else
      socket
      |> cancel_autosave_timer()
      |> assign(:conflict, true)
      |> assign(:save_state, :unsaved)
      |> put_flash(
        :error,
        message ||
          gettext("This content changed elsewhere. Reload to get the latest before saving.")
      )
    end
  end

  # The record was moved to the trash or deleted while this session had it
  # open (#2332). The form and its unsaved text stay, so the person can copy
  # what they need. `@conflict` stays set, so every guard that pauses a
  # conflicted editor holds here too, and `@gone` swaps the banner's "Reload
  # latest" (there is nothing to reload) for a way back to the content list
  # and stops the autosave (`mark_dirty/2`).
  def flag_gone(socket) do
    socket
    |> cancel_autosave_timer()
    |> assign(:conflict, true)
    |> assign(:gone, true)
    |> assign(:restored, false)
    |> assign(:save_state, :unsaved)
    |> put_flash(:error, gettext("This content was moved to the trash or deleted."))
  end

  # A gone record came back from the trash while this session had it open
  # (#2529). Out of the gone state, but still in conflict: the form holds what
  # was on screen when it went, which may not be what was restored, so saving
  # stays paused until the person takes "Reload latest" (`reload_conflict`
  # clears both flags). Their unsaved text stays to copy until then.
  def flag_restored(socket) do
    socket
    # The gone state's "moved to the trash" error would sit beside this info.
    |> clear_flash(:error)
    |> assign(:gone, false)
    |> assign(:conflict, true)
    |> assign(:restored, true)
    |> assign(:save_state, :unsaved)
    |> put_flash(:info, gettext("This content was restored from the trash."))
  end

  # True when a failed submit was rejected by the optimistic lock (the record
  # changed underneath us), as opposed to ordinary validation errors. The
  # `StaleRecord` error has no form-field representation, so unwrap the
  # Phoenix.HTML.Form → AshPhoenix.Form → Ash.Changeset to read its errors.
  # A code interface's error (a workflow transition, a version restore, a
  # trash) is read directly.
  def stale_conflict?(%{__exception__: true} = error), do: stale_error?(error)
  def stale_conflict?(form), do: form |> changeset_errors() |> Enum.any?(&stale_error?/1)

  defp stale_error?(%Ash.Error.Changes.StaleRecord{}), do: true

  defp stale_error?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &stale_error?/1)

  defp stale_error?(_other), do: false

  def cancel_autosave_timer(socket) do
    if ref = socket.assigns.autosave_timer, do: Process.cancel_timer(ref)
    assign(socket, :autosave_timer, nil)
  end

  defp draft?(socket), do: socket.assigns.record.state == :draft
  defp published?(socket), do: socket.assigns.record.state == :published

  # The two states whose text autosaves: a draft into its own row, a live
  # document into its working copy (`ContentEditorLive.do_autosave/1` picks).
  defp autosaves?(socket), do: draft?(socket) or published?(socket)

  # ── presence helpers ────────────────────────────────────────────────────────

  defp note_typing(socket, block_id, name) do
    for_block = Map.get(socket.assigns.typing, block_id, %{})

    # One timer per {block, person}: a new keystroke replaces the old timer, so
    # the indicator rides continuous typing rather than blinking every 3s.
    case Map.get(for_block, name) do
      nil -> :noop
      old_ref -> Process.cancel_timer(old_ref)
    end

    ref = Process.send_after(self(), {:typing_expired, block_id, name}, @typing_ttl)

    assign(
      socket,
      :typing,
      Map.put(socket.assigns.typing, block_id, Map.put(for_block, name, ref))
    )
  end

  # `focus_block/5` fails harmlessly when this session isn't tracked yet (a
  # still-connecting mount, or a focus arriving after the entry went), which is
  # why its result is discarded rather than matched on: block focus is
  # advisory, and there is nothing useful to do about a miss.
  defp focus_block(socket, block_id) do
    Presence.focus_block(
      self(),
      socket.assigns.kind,
      socket.assigns.record.id,
      socket.assigns.actor.id,
      block_id
    )

    socket
  end

  # The peers focused on one block, never including ourselves — the pin is
  # there to say who *else* is looking, and an avatar of your own face beside
  # the block you are editing is noise.
  def block_viewers(editors, self_id, block_id) do
    Enum.filter(editors, &(&1.id != self_id and &1.block_id == block_id))
  end

  def typing_names(typing, block_id) do
    typing |> Map.get(block_id, %{}) |> Map.keys() |> Enum.sort()
  end

  defp clear_typing(socket, block_id, name) do
    for_block = socket.assigns.typing |> Map.get(block_id, %{}) |> Map.delete(name)

    typing =
      if for_block == %{},
        do: Map.delete(socket.assigns.typing, block_id),
        else: Map.put(socket.assigns.typing, block_id, for_block)

    assign(socket, :typing, typing)
  end

  # ── field locks ─────────────────────────────────────────────────────────────

  # The lock map, and the badges derived from it, in one move — so the two
  # can never disagree about who holds what. Without what an earlier process of
  # this very page still holds (#3978): shown as somebody's, the field would be
  # readonly under the person typing in it.
  def assign_locks(socket, locks) do
    user = lock_user(socket)

    locks =
      Map.reject(locks, fn {_field, holder} -> FieldLock.returns_to?(holder, user) end)

    socket
    |> assign(:field_locks, locks)
    |> assign(:cursors, cursors_from_locks(locks, self()))
  end

  def lock_topic(socket), do: Presence.topic(socket.assigns.kind, socket.assigns.record.id)

  defp lock_user(%{assigns: assigns}) do
    %{
      id: assigns.actor.id,
      name: Presence.display_name(assigns.actor),
      page: %{
        nonce: assigns.form_nonce,
        earlier: assigns.earlier_pages,
        opened_at: assigns.opened_at
      }
    }
  end

  # Focus: ask for the field. A `{:held, _}` answer changes nothing here — the
  # input is readonly through the lock map already, and the dialog is opened
  # by a click, not by focus, so tabbing through a locked field stays quiet.
  # A focus that arrives without the blur before it (a browser quirk, a
  # dropped event) still lets go of the previous field first.
  defp focus_field(socket, field, ask) do
    socket = if socket.assigns.self_field in [nil, field], do: socket, else: blur_field(socket)
    ask.(lock_topic(socket), field, lock_user(socket), self())
    release_earlier(socket, field)
    socket |> assign(:self_field, field) |> assign(:caret_field, field)
  end

  # Nothing to ask for on a page that never lost its line.
  defp release_earlier(%{assigns: %{earlier_pages: []}}, _field), do: :ok

  defp release_earlier(socket, field),
    do: FieldLock.release_earlier(lock_topic(socket), lock_user(socket), field)

  # A blur lets go of the lock but leaves `caret_field`: switching windows or
  # tabs blurs the input too, while it stays the document's active element,
  # which LiveView does not patch (#3284).
  defp blur_field(%{assigns: %{self_field: nil}} = socket), do: socket

  defp blur_field(socket) do
    FieldLock.release(lock_topic(socket), socket.assigns.self_field, self())
    assign(socket, :self_field, nil)
  end

  # A keystroke in the focused field. Holding it: a ping, so the idle clock
  # restarts and the takeover dialog says "typing right now". Not holding it
  # and nobody else does either (the idle rule let it go while the tab sat
  # there, and the person is back): take it again. Held by somebody else: the
  # input is readonly and this keystroke is a stale event — nothing to do.
  defp touch_lock(%{assigns: %{self_field: nil}} = socket), do: socket

  defp touch_lock(socket) do
    field = socket.assigns.self_field

    case Map.get(socket.assigns.field_locks, field) do
      %{pid: pid} when pid == self() -> FieldLock.ping(lock_topic(socket), self())
      nil -> FieldLock.acquire(lock_topic(socket), field, lock_user(socket), self())
      _held_by_other -> :ok
    end

    socket
  end

  # Settle every flush in flight: persist a pending autosave (the version
  # snapshot a takeover promises), then tell the lock. Only a document that
  # autosaves (a draft into its row, a live one into its working copy, #2786)
  # with an autosave queued (`:pending`) has anything to persist — anything
  # else saves by hand, and a collab non-persister's text lives in the shared
  # document — so for those the flush is the client push alone.
  defp finish_flush(socket) do
    fields = socket.assigns.flushing
    socket = assign(socket, :flushing, [])

    socket =
      if autosaves?(socket) and socket.assigns.save_state == :pending,
        do: socket |> cancel_autosave_timer() |> ContentEditorLive.do_autosave(),
        else: socket

    Enum.each(fields, &FieldLock.flushed(lock_topic(socket), &1))
    socket
  end

  # Tell the other editors of this item that the record on disk moved (#694).
  # Reuses the Presence editing topic every session already subscribes to, so
  # this costs no new subscription and no new fan-out.
  #
  # Carries the writing session's PID and form nonce (#3972: a page's new
  # process knows the old one's save by it) and nothing else. In one element,
  # which a node on the release before still matches. The payload is
  # deliberately not the record: a broadcast body would have to be authorized per
  # recipient, and each session re-reads through `fetch!/4` with its OWN actor
  # and tenant anyway — so a session that may no longer read the record simply
  # keeps what it has.
  def broadcast_saved(socket) do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      Presence.topic(socket.assigns.kind, socket.assigns.record.id),
      {:record_saved, {self(), socket.assigns.form_nonce}}
    )

    socket
  end
end
