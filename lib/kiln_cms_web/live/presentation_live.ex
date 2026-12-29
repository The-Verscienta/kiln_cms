defmodule KilnCMSWeb.PresentationLive do
  @moduledoc """
  Visual-editing **Presentation console** (#355) — side-by-side editing of an
  external headless front end.

  The left pane iframes the front end's preview URL (see `KilnCMSWeb.Presentation`);
  the front end runs `bridge.js` in edit mode, so clicking a rendered region
  `postMessage`s `{source: "kiln-bridge", event: "edit", payload}` up to this
  console (relayed by the `PresentationFrame` hook, origin-validated). The console
  opens that block's field in the right-hand pane, edits it with the same
  contenteditable hooks the in-context editor uses, and Save writes through the
  shared `KilnCMSWeb.InlineEditing` engine (Ash `:update`, policies + PaperTrail
  native). On save it broadcasts on the `content_preview:<kind>:<id>` topic — the
  `/ws/bridge` socket forwards an update to `bridge.js`, which re-fetches — and
  also nudges the iframe to refresh directly.

  Kiln *enables* this; the external front end opts in (embed the SDK, render the
  annotated preview). For Kiln's own site, editing is in-app (#354).
  """
  use KilnCMSWeb, :live_view

  @behaviour KilnCMSWeb.AccessHold
  @behaviour KilnCMSWeb.RoleExpiry

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMS.Collab
  alias KilnCMSWeb.InlineEditing
  alias KilnCMSWeb.InlineResend
  alias KilnCMSWeb.Presentation
  alias KilnCMSWeb.PreviewLive
  alias KilnCMSWeb.VariantLookup

  # Document scalars the console can edit inline (clicked when they have no block
  # in the stega payload). Whether a given scalar is actually editable for THIS
  # type is decided by `scalar_supported?/2` — `excerpt` only exists on types
  # declared with `excerpt?: true` (e.g. Post, not Page).
  @scalar_fields ~w(title excerpt)

  @impl true
  def mount(%{"type" => type, "slug" => slug} = params, _session, socket) do
    actor = socket.assigns.current_user
    org = socket.assigns.current_org
    locale = KilnCMSWeb.Params.string(params, "locale")

    with ct when not is_nil(ct) <- ContentTypes.get(type, org),
         # Scoped to the current site's org (epic #336), so the console on one
         # site's host only resolves that site's content.
         {:ok, record} <-
           VariantLookup.fetch(ct, slug, locale,
             actor: actor,
             tenant: org,
             load: [:featured_image]
           ),
         # `{false, ct, record}` rather than a bare `false`: the else-branch
         # needs the record's ID to send the reader to the read-only surface,
         # and a `with` clause that fails hands on only what it matched.
         {true, _ct, _record} <-
           {may_write?(record, actor, socket.assigns.current_org), ct, record} do
      same_origin? = Presentation.same_origin_preview?(socket.host_uri)

      # Trash, purge and restore of this record, from anywhere (#2529,
      # `Changes.BroadcastContentLifecycle`). The rest of the collab topic's
      # traffic falls to the catch-all `handle_info/2`.
      if connected?(socket), do: Collab.subscribe(ct.type, record.id)

      {:ok,
       socket
       # Decided once, re-asserted at the write — see `save` below.
       |> assign(:may_write?, true)
       |> assign(:kind, ct.type)
       |> assign(:ct, ct)
       |> assign(:actor, actor)
       |> assign(:preview_url, Presentation.preview_url(ct, record))
       |> assign(:frontend_origin, Presentation.frontend_origin())
       # #1059: restrictive sandbox when the preview is same-origin as the
       # console; cross-origin keeps cookies via allow-same-origin.
       |> assign(:same_origin_preview?, same_origin?)
       |> assign(:iframe_sandbox, Presentation.iframe_sandbox(same_origin?))
       |> assign(:editing, nil)
       |> assign(:scalar_changes, %{})
       |> assign(:save_state, :saved)
       |> assign(:conflict, false)
       # Set, with `:conflict`, when the record was trashed or deleted while
       # open (#2332): nothing to reload, so saving stays paused.
       |> assign(:gone, false)
       # Set when a gone record came back from the trash (#2529): the pane
       # offers "Reload" again, and Save stays off until it is taken.
       |> assign(:restored, false)
       |> assign(:region_version, 0)
       |> assign_record(record)}
    else
      # Separated from "no such content" because it is a different answer, and
      # the reader gets the read-only surface rather than an editor that accepts
      # a page of typing and refuses all of it on Save (#1159).
      {false, ct, record} ->
        {:ok,
         socket
         |> put_flash(:info, gettext("You can view this content but not edit it."))
         |> push_navigate(to: ~p"/editor/preview/#{ct.type}/#{record.id}")}

      {:ambiguous, locales} ->
        {:ok, redirect_to_editor(socket, ambiguous_message(locales))}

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

  # Nothing in the console links here, so the address was typed, bookmarked or
  # built by a front end: say what to add to it.
  defp ambiguous_message(locales) do
    gettext(
      "This content exists in more than one language (%{locales}). Add the one you want to the end of the Presentation address, for example ?locale=%{example}.",
      locales: Enum.join(locales, ", "),
      example: List.last(locales)
    )
  end

  # Whether the actor may WRITE this record, the concept this console never had
  # (#1159). The editor-tier live_session is coarser than it looks:
  # `Checks.ReadableContentType` lets an editor restricted to other types read
  # this one as a signed-in consumer does, so they could open a published page
  # they may not author and find every inline field editable.
  #
  # Keyed on `:autosave`, the same action `ContentEditorLive` asks about, so the
  # consoles cannot disagree about who may edit a record.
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

  # The text typed into the pane, which its browser keeps
  # (`assets/js/inline_regions.js`). It brings it to a new process too.
  @impl KilnCMSWeb.RoleExpiry
  def resend_event(_socket), do: "resend_blocks"

  # After a time in which the person's access couldn't be read
  # (`KilnCMSWeb.AccessHold`). A Save stored then becomes the lock's basis; the pane
  # keeps what it shows, which may be newer. Over anybody else's save since, the page
  # is in conflict.
  @impl KilnCMSWeb.AccessHold
  def access_restored(%{assigns: %{conflict: true}} = socket, _missed), do: socket
  def access_restored(socket, %{stored: []}), do: socket

  def access_restored(socket, %{stored: [write]}) do
    case fetch(socket) do
      {:ok, %{lock_version: version} = record} when version == write.to ->
        adopt_stored(assign(socket, :record, record), write.changes)

      {:error, error} ->
        raise Ash.Error.to_error_class(error)

      :gone ->
        flag_gone(socket)

      _saved_since ->
        flag_conflict(socket)
    end
  end

  defp adopt_stored(socket, written) do
    stored? = pending_changes(socket) == written
    socket = push_event(socket, "presentation:refresh", %{})

    if stored? do
      socket
      |> assign(:scalar_changes, %{})
      |> assign(:save_state, :saved)
      |> broadcast_preview()
      |> clear_flash(:error)
      |> put_flash(:info, gettext("Saved."))
    else
      broadcast_preview(socket)
    end
  end

  defp pending_changes(%{assigns: assigns}) do
    assigns.scalar_changes
    |> Map.new(fn {field, value} -> {String.to_existing_atom(field), value} end)
    |> Map.put(:blocks, assigns.block_inputs)
  end

  defp flag_conflict(socket) do
    socket
    |> assign(:conflict, true)
    |> assign(:save_state, :unsaved)
    |> put_flash(:error, gettext("This content changed elsewhere. Reload before saving."))
  end

  defp reread(socket),
    do: KilnCMSWeb.RoleExpiry.reread(fn -> fetch(socket) end)

  defp do_save(socket) do
    case InlineEditing.write_changes(
           socket.assigns.record,
           :update,
           pending_changes(socket),
           socket.assigns.actor
         ) do
      {:ok, record} ->
        {:noreply,
         socket
         |> assign_record(record)
         |> refresh_editing()
         |> update(:region_version, &(&1 + 1))
         |> assign(:save_state, :saved)
         |> assign(:conflict, false)
         |> assign(:restored, false)
         |> broadcast_preview()
         |> push_event("presentation:refresh", %{})
         |> put_flash(:info, gettext("Saved."))}

      # Also what a record trashed or purged since load gets (#2332), where a
      # reload cannot help; so look for it first.
      :conflict ->
        if fetch(socket) == :gone do
          {:noreply, flag_gone(socket)}
        else
          {:noreply, flag_conflict(socket)}
        end

      {:error, _error} ->
        {:noreply,
         socket
         |> assign(:save_state, :error)
         |> put_flash(:error, gettext("Could not save. Please try again."))}
    end
  end

  defp assign_record(socket, record) do
    typed = TypedBlocks.to_typed(record.blocks)

    socket
    |> assign(:record, record)
    |> assign(:page_title, gettext("Presentation: %{title}", title: record.title))
    |> assign(:scalar_changes, %{})
    |> assign(:block_inputs, InlineEditing.block_inputs(typed))
    |> assign(:blocks, InlineEditing.editable_blocks(typed))
  end

  # The open pane, re-read from the record just assigned (#2759). `@editing`
  # holds a copy of the block descriptor taken when it was opened, and the
  # region bumped by `region_version` remounts from it: left stale, it shows
  # the pre-save text, and the next keystroke pushes that text back. A block
  # the save no longer holds closes the pane, as `reload` does.
  defp refresh_editing(socket) do
    update(socket, :editing, fn
      %{id: id} -> Enum.find(socket.assigns.blocks, &(&1.id == id and &1.field != nil))
      {:scalar, field, _value} -> {:scalar, field, scalar_value(socket, field)}
      other -> other
    end)
  end

  # ── events ──────────────────────────────────────────────────────────────────

  @impl true
  # The bridge posts the stega payload `{type, id, slug, locale, field, block}`.
  # Open the clicked block in the pane when it's inline-editable; a document
  # scalar (no block — e.g. `title`) opens a scalar input; anything else offers
  # the full editor. A payload naming a different document is refused (#1104) —
  # shared block ids across locale variants must not write into the wrong one.
  def handle_event("edit_field", payload, socket) when is_map(payload) do
    if foreign_record_payload?(payload, socket) do
      {:noreply, assign(socket, :editing, {:unsupported, payload["field"] || "content"})}
    else
      open_edit_field(payload, socket)
    end
  end

  # A document scalar input (title/excerpt) changed.
  def handle_event("update_scalar", %{"field" => field, "value" => value}, socket)
      when field in @scalar_fields and is_binary(value) do
    {:reply, %{taken: true}, put_scalar(socket, field, value)}
  end

  # A contenteditable region (InlineText/InlineRichText hook) pushed a new value.
  # Binary for a plain region, a TipTap document (a map) for a rich one — both
  # are the contract, a list is not. See `InContextEditLive.handle_event/3` for
  # why that one shape matters.
  def handle_event("update_block", %{"id" => id, "value" => value}, socket)
      when is_binary(id) and (is_binary(value) or is_map(value)) do
    case put_block(socket, id, value) do
      {:ok, socket} -> {:reply, %{taken: true}, socket}
      # A block that is no longer in the document.
      :error -> {:reply, %{taken: true}, socket}
    end
  end

  # The text the browser sends again (`KilnCMSWeb.InlineResend`). A new process has
  # no pane open, and Save is in it, so the last text taken in opens there.
  def handle_event("resend_blocks", params, socket) do
    {socket, taken} = InlineResend.take(socket, params, &put_text/3)

    if params["rejoined"] == true and taken != [] and is_nil(socket.assigns.editing) do
      {:noreply, socket} = taken |> List.last() |> as_payload() |> open_edit_field(socket)
      {:reply, %{taken: taken}, socket}
    else
      {:reply, %{taken: taken}, socket}
    end
  end

  # The mount decision, re-asserted at the write, for the reason
  # `InContextEditLive.persist/2` states: the mount refusal ends the LiveView,
  # so it holds only by accident of how it is spelled. Same caveat too — the
  # decision was taken from a mount-time actor, so this guards a future
  # refactor of that refusal, not a scope narrowed mid-session.
  #
  # It says so rather than returning silently: a Save button that does nothing
  # at all is indistinguishable from a broken one.
  def handle_event("save", _params, socket) do
    if socket.assigns.may_write? do
      do_save(socket)
    else
      {:noreply,
       socket
       |> assign(:save_state, :error)
       |> put_flash(:error, gettext("You can view this content but not edit it."))}
    end
  end

  def handle_event("close_panel", _params, socket), do: {:noreply, assign(socket, :editing, nil)}

  # A record trashed or deleted meanwhile (#2332) has no latest version: the
  # pane keeps the edits and says what happened.
  def handle_event("reload", _params, socket) do
    case fetch(socket) do
      {:ok, record} ->
        {:noreply,
         socket
         |> assign_record(record)
         |> update(:region_version, &(&1 + 1))
         |> assign(:conflict, false)
         |> assign(:restored, false)
         |> assign(:save_state, :saved)
         |> assign(:editing, nil)}

      :gone ->
        {:noreply, flag_gone(socket)}

      {:error, error} ->
        raise Ash.Error.to_error_class(error)
    end
  end

  # This session's record, re-read: `:gone` when the read finds nothing
  # (#2332), any other failure returned. Scoped to the current site's org as
  # the mount's read is.
  defp fetch(socket) do
    case ContentTypes.get_record(socket.assigns.kind, socket.assigns.record.id,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, record} -> {:ok, record}
      {:error, error} -> if InlineEditing.not_found?(error), do: :gone, else: {:error, error}
    end
  end

  # The record was moved to the trash or deleted while open (#2332). The pane
  # keeps the edits to copy; `@gone` disables Save and swaps "Reload" for a
  # way back to the content list.
  defp flag_gone(socket) do
    socket
    |> assign(:conflict, true)
    |> assign(:gone, true)
    |> assign(:restored, false)
    |> assign(:save_state, :unsaved)
    |> put_flash(:error, gettext("This content was moved to the trash or deleted."))
  end

  # A gone record came back from the trash (#2529). Still in conflict, and
  # Save stays off, until "Reload" re-reads it: the pane's edits were made
  # against what went, and a save would overwrite what came back.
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

  # Trashed or purged anywhere (#2529). Only a cue: the record is re-read with
  # this console's actor, and only a read that finds nothing makes it gone.
  @impl true
  def handle_info({:content_lifecycle, event, id}, socket) when event in [:trashed, :purged] do
    if id == socket.assigns.record.id and not socket.assigns.gone and fetch(socket) == :gone,
      do: {:noreply, flag_gone(socket)},
      else: {:noreply, socket}
  end

  # Restored (#2529): a gone console whose re-read finds the row again becomes
  # a reload offer. No reload of its own; the edits stay to copy.
  def handle_info({:content_lifecycle, :restored, id}, socket) do
    with true <- id == socket.assigns.record.id and socket.assigns.gone,
         {:ok, _record} <- fetch(socket) do
      {:noreply, flag_restored(socket)}
    else
      _ -> {:noreply, socket}
    end
  end

  # The rest of the collab topic's traffic (typing indicators, block ops,
  # thread and task changes) is for the block editor.
  def handle_info(_collab_traffic, socket), do: {:noreply, socket}

  # What a region or the scalar input sends under the id it goes by.
  defp put_text(socket, field, value) when field in @scalar_fields do
    if is_binary(value) and scalar_supported?(socket, field),
      do: {:ok, put_scalar(socket, field, value)},
      else: :error
  end

  defp put_text(socket, id, value), do: put_block(socket, id, value)

  defp put_scalar(socket, field, value) do
    socket
    |> update(:scalar_changes, &Map.put(&1, field, value))
    |> update(:editing, fn
      {:scalar, ^field, _old} -> {:scalar, field, value}
      other -> other
    end)
    |> assign(:save_state, :unsaved)
  end

  defp put_block(socket, id, value) do
    case block_index(socket, id) do
      {:ok, index, field} ->
        inputs = InlineEditing.put_block_field(socket.assigns.block_inputs, index, field, value)
        {:ok, socket |> assign(:block_inputs, inputs) |> assign(:save_state, :unsaved)}

      :error ->
        :error
    end
  end

  defp as_payload(field) when field in @scalar_fields, do: %{"field" => field}
  defp as_payload(id), do: %{"block" => id}

  defp open_edit_field(%{"block" => block_id} = payload, socket) when is_binary(block_id) do
    case Enum.find(socket.assigns.blocks, &(&1.id == block_id and &1.field != nil)) do
      nil -> {:noreply, assign(socket, :editing, {:unsupported, payload["field"] || "content"})}
      block -> {:noreply, assign(socket, :editing, with_pending_value(socket, block))}
    end
  end

  defp open_edit_field(%{"field" => field}, socket) when field in @scalar_fields do
    if scalar_supported?(socket, field) do
      {:noreply, assign(socket, :editing, {:scalar, field, scalar_value(socket, field)})}
    else
      # e.g. clicking `excerpt` on a type without one — the `:update` action
      # wouldn't accept it, so offer the full editor instead of a panel that
      # can't save.
      {:noreply, assign(socket, :editing, {:unsupported, field})}
    end
  end

  defp open_edit_field(payload, socket) do
    {:noreply, assign(socket, :editing, {:unsupported, payload["field"] || "content"})}
  end

  # The block as its region should open: drawn from the working set when that
  # holds an unsaved edit (#3376). `@blocks` is the record's value; a region
  # drawn from it over a pending edit shows the old text, and the hook's next
  # push (that text plus the keystroke) overwrites the edit.
  defp with_pending_value(socket, %{index: index, field: field, struct: struct} = block) do
    case Enum.at(socket.assigns.block_inputs, index) do
      nil ->
        block

      input ->
        if input == TypedBlocks.input_map(struct),
          do: block,
          else: %{block | value: InlineEditing.input_value(input, field)}
    end
  end

  defp foreign_record_payload?(%{"id" => id}, socket) when is_binary(id) do
    id != to_string(socket.assigns.record.id)
  end

  defp foreign_record_payload?(_payload, _socket), do: false

  # `title` is universal; `excerpt` exists only on types declared `excerpt?: true`.
  defp scalar_supported?(_socket, "title"), do: true
  defp scalar_supported?(socket, "excerpt"), do: socket.assigns.ct.excerpt?
  defp scalar_supported?(_socket, _field), do: false

  # The current value of a document scalar — a pending edit if any, else the record.
  defp scalar_value(socket, field) do
    case Map.fetch(socket.assigns.scalar_changes, field) do
      {:ok, pending} -> pending
      :error -> to_string(Map.get(socket.assigns.record, String.to_existing_atom(field)) || "")
    end
  end

  defp block_index(socket, id) do
    case Enum.find(socket.assigns.blocks, &(&1.id == id and &1.field != nil)) do
      %{index: index, field: field} -> {:ok, index, field}
      _ -> :error
    end
  end

  # Publish the working draft on the same topic the structured editor uses, so the
  # `/ws/bridge` socket forwards an update to bridge.js in the iframe.
  defp broadcast_preview(socket) do
    payload = %{
      title: socket.assigns.record.title,
      excerpt: Map.get(socket.assigns.record, :excerpt),
      # The view shape the previews render (`BlockComponents.render_block/1`),
      # as the structured editor broadcasts it — not the save inputs — with
      # fragments inlined, or every edit re-blanks them in the previews (#2767).
      blocks:
        KilnCMSWeb.BlockViews.document_view_blocks(
          socket.assigns.record.blocks,
          socket.assigns.record
        )
    }

    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      PreviewLive.topic(socket.assigns.kind, socket.assigns.record.id),
      {:preview_update, payload}
    )

    socket
  end

  defp redirect_to_editor(socket, message) do
    socket |> put_flash(:error, message) |> push_navigate(to: ~p"/editor")
  end

  # ── render ────────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-[calc(100vh-4rem)] flex-col">
      <%!-- The presentation console wraps no layout component, so the console's
            environment strip can never reach it — it has to be drawn here (#469).
            So do the messages, and the notice that nothing is being taken in. --%>
      <KilnCMSWeb.Layouts.environment_banner />
      <KilnCMSWeb.Layouts.flash_group flash={@flash} />
      <div
        id="presentation-bar"
        phx-hook="InlineUnsaved"
        data-state={@save_state}
        data-version={@record.lock_version}
        class="flex items-center justify-between border-b border-base-300 bg-base-100 px-4 py-2"
      >
        <div class="flex items-center gap-3">
          <.link navigate={~p"/editor/content/#{@kind}/#{@record.id}"} class="text-sm underline">
            {gettext("Full editor")}
          </.link>
          <span class="text-sm font-medium">{@record.title}</span>
          <.state_badge state={@record.state} />
        </div>
        <span class="text-xs text-base-content/60">{save_label(@save_state)}</span>
      </div>

      <div class="flex min-h-0 flex-1">
        <%!-- Left: the external front end, framed. --%>
        <div class="min-w-0 flex-1 bg-base-200">
          <div :if={is_nil(@preview_url)} class="flex h-full items-center justify-center p-8">
            <div class="max-w-md text-center text-sm text-base-content/70">
              <p class="font-medium">{gettext("No preview URL configured.")}</p>
              <p class="mt-2">
                {gettext(
                  "Set PRESENTATION_PREVIEW_URL to your front end (e.g. https://site.example.com{path}) to enable side-by-side editing."
                )}
              </p>
            </div>
          </div>

          <div :if={@preview_url} class="flex h-full min-h-0 flex-col">
            <p
              :if={@same_origin_preview?}
              class="shrink-0 border-b border-amber-500/30 bg-amber-500/10 px-3 py-2 text-xs text-amber-950 dark:text-amber-100"
              role="status"
            >
              {gettext(
                "Preview URL matches this console's origin, so the frame is sandboxed without cookies. Signed-in or member-only pages render as anonymous here. Point PRESENTATION_PREVIEW_URL at a separate front-end origin to keep preview authentication."
              )}
            </p>
            <iframe
              id="presentation-frame"
              phx-hook="PresentationFrame"
              data-frontend-origin={@frontend_origin}
              data-opaque-origin={to_string(@same_origin_preview?)}
              sandbox={@iframe_sandbox}
              src={@preview_url}
              title={gettext("Front-end preview")}
              class="min-h-0 w-full flex-1 border-0"
            ></iframe>
          </div>
        </div>

        <%!-- Right: the field edit pane. --%>
        <aside class="flex w-96 flex-col border-l border-base-300 bg-base-100">
          <div :if={is_nil(@editing)} class="flex h-full items-center justify-center p-6 text-center">
            <p class="text-sm text-base-content/60">
              {gettext("Click a highlighted region in your site to edit it here.")}
            </p>
          </div>

          <div :if={match?({:unsupported, _}, @editing)} class="p-6 text-sm">
            <p class="text-base-content/70">
              {gettext("This field isn't inline-editable here.")}
            </p>
            <.link
              navigate={~p"/editor/content/#{@kind}/#{@record.id}"}
              class="mt-3 inline-block underline"
            >
              {gettext("Open the full editor")}
            </.link>
          </div>

          <div :if={match?({:scalar, _, _}, @editing)} class="flex min-h-0 flex-1 flex-col">
            <% {:scalar, field, value} = @editing %>
            <div class="flex items-center justify-between border-b border-base-300 px-4 py-2">
              <span class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                {@kind} · {field}
              </span>
              <button type="button" phx-click="close_panel" class="btn-link text-xs underline">
                {gettext("Close")}
              </button>
            </div>
            <div class="min-h-0 flex-1 overflow-auto p-4">
              <form id="scalar-edit-form" phx-submit="save">
                <input
                  id={"scalar-#{field}"}
                  phx-hook="InlineField"
                  data-kiln-block-id={field}
                  type="text"
                  name="value"
                  value={value}
                  class="field-input w-full"
                  aria-label={field}
                />
              </form>
            </div>
            <.save_footer
              conflict={@conflict}
              gone={@gone}
              restored={@restored}
              save_state={@save_state}
            />
          </div>

          <div :if={is_map(@editing)} class="flex min-h-0 flex-1 flex-col">
            <div class="flex items-center justify-between border-b border-base-300 px-4 py-2">
              <span class="text-xs font-medium uppercase tracking-wide text-base-content/60">
                {@editing.type} · {@editing.field}
              </span>
              <button
                type="button"
                phx-click="close_panel"
                class="btn-link text-xs underline"
                aria-label={gettext("Close")}
              >
                {gettext("Close")}
              </button>
            </div>

            <div class="min-h-0 flex-1 overflow-auto p-4">
              <.edit_region block={@editing} version={@region_version} />
            </div>

            <.save_footer
              conflict={@conflict}
              gone={@gone}
              restored={@restored}
              save_state={@save_state}
            />
          </div>
        </aside>
      </div>
    </div>
    """
  end

  # Shared Save/Reload footer for the edit pane.
  defp save_footer(assigns) do
    ~H"""
    <div
      :if={@gone}
      id="presentation-gone"
      role="alert"
      class="border-t border-warning/50 bg-warning/10 px-4 py-3 text-sm"
    >
      {gettext(
        "This content was moved to the trash or deleted, so your changes can't be saved. Copy anything you need before leaving."
      )}
      <.link navigate={~p"/editor"} class="btn-link ml-1 font-medium underline">
        {gettext("Back to content")}
      </.link>
    </div>
    <div
      :if={@restored}
      id="presentation-restored"
      role="status"
      class="border-t border-warning/50 bg-warning/10 px-4 py-3 text-sm"
    >
      {gettext(
        "This content was restored from the trash. Reload to keep editing. Copy anything you typed since it was trashed first: Reload replaces it."
      )}
    </div>
    <div class="flex items-center justify-between gap-2 border-t border-base-300 px-4 py-3">
      <button
        :if={@conflict and not @gone}
        type="button"
        phx-click="reload"
        class="btn btn-sm btn-ghost"
      >
        {gettext("Reload")}
      </button>
      <button
        type="button"
        phx-click="save"
        disabled={@save_state == :saved or @gone or @restored}
        title={@restored && gettext("Reload to keep editing; saving is paused after a restore.")}
        class="btn btn-sm btn-primary ml-auto"
      >
        {gettext("Save")}
      </button>
    </div>
    """
  end

  # One editable region — the same contenteditable hooks the in-context editor
  # uses, so text/rich-text editing behaves identically.
  defp edit_region(%{block: %{mode: :html}} = assigns) do
    ~H"""
    <div
      id={InlineEditing.region_id(@block, @version)}
      phx-hook="InlineRichText"
      phx-update="ignore"
      data-kiln-block-id={@block.id}
      data-kiln-block-mode="html"
      data-content={@block.value}
      class="kiln-block min-h-24 rounded border border-base-300 p-2"
    >
      {KilnCMS.HTMLSanitizer.rich_text_raw(@block.value)}
    </div>
    """
  end

  defp edit_region(%{block: %{type: "quote"}} = assigns) do
    ~H"""
    <blockquote
      id={InlineEditing.region_id(@block, @version)}
      phx-hook="InlineText"
      phx-update="ignore"
      contenteditable="true"
      data-kiln-block-id={@block.id}
      class="min-h-16 rounded border border-base-300 p-2"
    >{@block.value}</blockquote>
    """
  end

  defp edit_region(assigns) do
    ~H"""
    <div
      id={InlineEditing.region_id(@block, @version)}
      phx-hook="InlineText"
      phx-update="ignore"
      contenteditable="true"
      data-kiln-block-id={@block.id}
      class="min-h-16 rounded border border-base-300 p-2 text-lg font-semibold"
    >{@block.value}</div>
    """
  end

  defp save_label(:saved), do: gettext("All changes saved")
  defp save_label(:unsaved), do: gettext("Unsaved changes")
  defp save_label(:error), do: gettext("Save failed")
  defp save_label(_), do: ""
end
