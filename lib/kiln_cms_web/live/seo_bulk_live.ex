defmodule KilnCMSWeb.SeoBulkLive do
  @moduledoc """
  The SEO bulk editor (`/editor/seo`, #2259): one content type's documents in
  a table, with the SEO title, meta description, keywords (the first is the
  focus keyphrase) and social image editable in place, filtered by locale,
  status and SEO problem.

  Every save is the content editor's own Save, row by row, through
  `KilnCMS.Seo.Bulk.save/4`: a draft through `:update`, a published document
  into its working copy (docs/working-copy.md), so policies, the optimistic
  lock, field grants and the version history all apply to each row, and a
  live page changes nothing readers see until **Publish changes**.

  ## What the screen decides, and what it doesn't

  The types offered are the ones the actor may author
  (`KilnCMSWeb.EditorLive.ListScope.types/2`, `editable_types`), the rows are
  read as the actor, a field the actor's `field_grants` withholds is rendered
  read-only, and a row the actor may not write has no inputs. None of that is
  the control. Each save is judged by the write itself, the type always comes
  from the server's own list (never from the client), and an event naming a
  row that is not on the page, or a field outside the four, is ignored.

  ## "Suggest with AI"

  Per row, when drafting is configured for the site (`KilnCMS.Seo.summary/1`).
  The proposal is shown under the row; **Use** copies it into the inputs as an
  unsaved edit, and nothing is saved until **Save changes**. It is drafted
  from the record re-read as the actor, through `KilnCMS.Seo.draft/2`, so the
  site's budget and per-user limits apply.
  """
  use KilnCMSWeb, :live_view

  @behaviour KilnCMSWeb.RoleExpiry

  alias KilnCMS.Accounts
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.I18n
  alias KilnCMS.Seo
  alias KilnCMS.Seo.Bulk
  alias KilnCMS.Seo.Document
  alias KilnCMS.Seo.Draft
  alias KilnCMSWeb.ContentEditor.Shared
  alias KilnCMSWeb.EditorLive.ListScope
  alias KilnCMSWeb.Presence
  alias KilnCMSWeb.SeoComponents

  # AI drafts in flight on one page at a time, counted in `@suggesting` (ids
  # of running tasks), which a row rebuilt by a save or a page change does not
  # reset. The per-user budget would stop a run of fifty eventually; this
  # stops it from starting.
  @max_suggesting 3

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user
    org = socket.assigns.current_org

    {:ok,
     socket
     |> assign(:page_title, gettext("SEO bulk editor"))
     |> assign(:actor, actor)
     |> assign(:types, ListScope.types(actor, org.id))
     |> assign(:locales, I18n.locales())
     |> assign(:ai?, Seo.summary(Accounts.org_id(org)).enabled?)
     |> assign(:descriptor, nil)
     |> assign(:filters, %{})
     |> assign(:writable_fields, [])
     |> assign(:row_ids, [])
     |> assign(:rows, %{})
     |> assign(:page, nil)
     |> assign(:more_after?, false)
     |> assign(:suggesting, MapSet.new())
     |> assign(:offset, 0)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    descriptor = pick_type(socket.assigns.types, params["type"])

    filters = %{
      type: descriptor && ListScope.type_value(descriptor),
      locale: pick(params["locale"], socket.assigns.locales),
      state: pick(params["state"], Bulk.states()),
      issue: pick(params["issue"], Bulk.issues())
    }

    {:noreply,
     socket
     |> assign(:descriptor, descriptor)
     |> assign(:filters, filters)
     |> assign(
       :writable_fields,
       if(descriptor,
         do: Bulk.writable_fields(socket.assigns.actor, socket.assigns.current_org, descriptor),
         else: []
       )
     )
     |> assign(:offset, 0)
     |> load_page([])}
  end

  # The temporary role this page was opened with has ended, and the one that is
  # left still opens the route (`KilnCMSWeb.RoleExpiry`). A table with nothing
  # typed joins again. One with unsaved rows stays open: the page of the list it
  # is on is held by this process alone, so after a join the client would send
  # its rows back to the first page, which has others. Its rows are read again
  # as the person who is left, and keep what that person may still write.
  @impl KilnCMSWeb.RoleExpiry
  def role_ended(socket) do
    %{current_user: actor, current_org: org, descriptor: descriptor} = socket.assigns
    types = ListScope.types(actor, org.id)

    cond do
      not dirty?(socket) -> :rejoin
      not offered?(types, descriptor) -> {:leave, {:type, ListScope.type_value(descriptor)}}
      true -> socket |> assign(:actor, actor) |> assign(:types, types) |> take_role()
    end
  end

  defp offered?(types, descriptor),
    do: Enum.any?(types, &(ListScope.type_value(&1) == ListScope.type_value(descriptor)))

  defp take_role(socket) do
    %{descriptor: descriptor, actor: actor, current_org: org, row_ids: ids} = socket.assigns
    writable_fields = Bulk.writable_fields(actor, org, descriptor)

    fresh =
      descriptor
      |> ContentTypes.list!([query: [filter: [id: [in: ids]]]] ++ opts(socket))
      |> Map.new(&{&1.id, &1})

    rows =
      for id <- ids, record = fresh[id], into: %{} do
        row = socket.assigns.rows[id]
        {id, retake(row, new_row(record, descriptor, actor, org, row.keyset), writable_fields)}
      end

    socket =
      socket.assigns.suggesting
      |> Enum.reduce(socket, &cancel_async(&2, {:suggest, &1}))
      |> assign(:writable_fields, writable_fields)
      |> assign(:row_ids, Enum.filter(ids, &is_map_key(rows, &1)))
      |> assign(:rows, rows)

    # Every typed row may have been one they can no longer read or write.
    if dirty?(socket), do: {:ok, socket}, else: :rejoin
  end

  # What was typed in `row`, on the row as read now. One saved elsewhere since
  # says so, as its Save would have.
  defp retake(row, %{writable?: true} = fresh, writable_fields) do
    kept = take_edits(fresh, changes(row), writable_fields)

    if changes(kept) != %{} and row.snapshot != fresh.snapshot,
      do: %{kept | status: :stale},
      else: kept
  end

  defp retake(_row, fresh, _writable_fields), do: fresh

  # The type is always one of the actor's authorable types: a `?type=` naming
  # anything else (another site's type, one outside `editable_types`) falls
  # back to the first, so it can't reach a list the scope does not offer.
  defp pick_type([], _requested), do: nil

  defp pick_type([first | _] = types, requested),
    do: Enum.find(types, first, &(ListScope.type_value(&1) == requested))

  defp pick(value, allowed), do: if(value in allowed, do: value, else: nil)

  @impl true
  def handle_event("filter", params, socket) do
    if dirty?(socket) do
      {:noreply, put_flash(socket, :error, unsaved_message())}
    else
      query =
        params
        |> Map.take(~w(type locale state issue))
        |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
        |> Map.new()

      {:noreply, push_patch(socket, to: ~p"/editor/seo?#{query}")}
    end
  end

  def handle_event("page", %{"to" => direction}, socket) when direction in ~w(next prev) do
    page = socket.assigns.page

    cond do
      dirty?(socket) ->
        {:noreply, put_flash(socket, :error, unsaved_message())}

      direction == "next" and page != nil and socket.assigns.more_after? ->
        last = socket.assigns.rows[List.last(socket.assigns.row_ids)]

        {:noreply,
         socket
         |> update(:offset, &(&1 + Bulk.page_size()))
         |> load_page(after: last.keyset)}

      direction == "prev" and socket.assigns.offset > 0 ->
        first = socket.assigns.rows[hd(socket.assigns.row_ids)]

        {:noreply,
         socket
         |> update(:offset, &max(&1 - Bulk.page_size(), 0))
         |> load_page(before: first.keyset)}

      true ->
        {:noreply, socket}
    end
  end

  # The whole page's inputs arrive on every change; only rows on this page and
  # fields this actor may write are taken (a disabled input is not sent, and a
  # forged one is dropped here and again by the write).
  def handle_event("edit", %{"rows" => %{} = posted}, socket) do
    rows =
      Enum.reduce(posted, socket.assigns.rows, fn {id, fields}, rows ->
        case rows do
          %{^id => %{writable?: true} = row} when is_map(fields) ->
            Map.put(rows, id, take_edits(row, fields, socket.assigns.writable_fields))

          _not_here ->
            rows
        end
      end)

    {:noreply, assign(socket, :rows, rows)}
  end

  def handle_event("edit", _params, socket), do: {:noreply, socket}

  def handle_event("save", _params, socket) do
    %{descriptor: descriptor, actor: actor, current_org: org} = socket.assigns

    rows =
      Enum.reduce(dirty_ids(socket), socket.assigns.rows, fn id, rows ->
        row = rows[id]
        result = Bulk.save(descriptor, row.snapshot, changes(row), actor: actor, tenant: org)
        Map.put(rows, id, saved(row, result, descriptor, actor, org))
      end)

    socket = assign(socket, :rows, rows)

    failed = Enum.count(socket.assigns.row_ids, &(rows[&1].status in [:error, :stale]))

    {:noreply,
     if(failed > 0,
       do:
         put_flash(
           socket,
           :error,
           ngettext(
             "One document wasn't saved — see the row marked below.",
             "%{count} documents weren't saved — see the rows marked below.",
             failed
           )
         ),
       else: put_flash(socket, :info, gettext("Changes saved."))
     )}
  end

  def handle_event("discard", _params, socket) do
    rows =
      Map.new(socket.assigns.rows, fn {id, row} ->
        {id, %{put_values(row, row.original) | status: nil, errors: []}}
      end)

    {:noreply, assign(socket, :rows, rows)}
  end

  def handle_event("reload_row", %{"id" => id}, socket) when is_binary(id) do
    case socket.assigns.rows do
      %{^id => _row} -> {:noreply, reload_row(socket, id, :discard)}
      _not_here -> {:noreply, socket}
    end
  end

  # Gated like the editor's `seo_suggest` (#550, #868): drafting configured
  # for this site, a row the actor may write, at least one of the fields a
  # draft proposes (title, description, keywords — not the image) granted and
  # not locked, no run already in flight for the row, and at most
  # `@max_suggesting` in flight on the page. The record is re-read as the actor
  # and its write permission asked again, so a document they lost access to
  # since the page loaded is refused before anything is billed.
  def handle_event("suggest", %{"id" => id}, socket) when is_binary(id) do
    %{descriptor: descriptor, actor: actor, current_org: org} = socket.assigns

    with %{^id => %{writable?: true, suggesting?: false} = row} <- socket.assigns.rows,
         true <- socket.assigns.ai? and suggestable(row, socket.assigns.writable_fields) != [],
         false <- MapSet.member?(socket.assigns.suggesting, id),
         true <- MapSet.size(socket.assigns.suggesting) < @max_suggesting,
         {:ok, record} <- Bulk.reload(descriptor, id, opts(socket)),
         true <- ContentTypes.can_write?(descriptor, record, actor, tenant: org) do
      document =
        Document.from_record(WorkingCopy.view(record),
          content_type: ListScope.type_value(socket.assigns.descriptor)
        )

      org_id = Accounts.org_id(org)
      user_id = actor.id

      {:noreply,
       socket
       |> update(:suggesting, &MapSet.put(&1, id))
       |> update_row(id, &%{&1 | suggesting?: true, suggestion: nil, suggestion_error: nil})
       |> start_async({:suggest, id}, fn ->
         Seo.draft(document, org_id: org_id, user_id: user_id)
       end)}
    else
      _refused -> {:noreply, socket}
    end
  end

  def handle_event("use_suggestion", %{"id" => id}, socket) when is_binary(id) do
    case socket.assigns.rows do
      %{^id => %{writable?: true, suggestion: %Draft{} = draft} = row} ->
        proposed =
          %{
            "seo_title" => draft.seo_title,
            "seo_description" => draft.seo_description,
            "seo_keywords" => if(draft.seo_keywords != [], do: Draft.keywords_string(draft))
          }
          |> Map.take(suggestable(row, socket.assigns.writable_fields))
          |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

        row = %{put_values(row, Map.merge(row.values, proposed)) | suggestion: nil}
        {:noreply, assign(socket, :rows, Map.put(socket.assigns.rows, id, row))}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss_suggestion", %{"id" => id}, socket) when is_binary(id) do
    case socket.assigns.rows do
      %{^id => _row} ->
        {:noreply, update_row(socket, id, &%{&1 | suggestion: nil, suggestion_error: nil})}

      _other ->
        {:noreply, socket}
    end
  end

  @impl true
  # Stopped because the role that asked for it ended (`take_role/1`).
  def handle_async({:suggest, id}, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, update(socket, :suggesting, &MapSet.delete(&1, id))}

  def handle_async({:suggest, id}, result, socket) do
    socket = update(socket, :suggesting, &MapSet.delete(&1, id))

    case socket.assigns.rows do
      %{^id => _row} ->
        {:noreply, update_row(socket, id, &suggestion_result(&1, result))}

      # The page moved on while the draft was running.
      _gone ->
        {:noreply, socket}
    end
  end

  defp suggestion_result(row, {:ok, {:ok, %Draft{} = draft}}),
    do: %{row | suggesting?: false, suggestion: draft}

  defp suggestion_result(row, {:ok, {:error, reason}}),
    do: %{row | suggesting?: false, suggestion_error: suggestion_error(reason)}

  defp suggestion_result(row, {:exit, _reason}),
    do: %{row | suggesting?: false, suggestion_error: suggestion_error(:crashed)}

  # The editor's own messages (`ContentEditorLive`'s `seo_error_message/1`).
  defp suggestion_error(:too_short),
    do: gettext("There isn't enough content yet to suggest metadata from.")

  defp suggestion_error(:disabled), do: gettext("AI suggestions aren't configured.")

  defp suggestion_error({:rate_limited, retry_after_ms}),
    do:
      gettext("Too many suggestions requested. Try again in %{seconds}s.",
        seconds: max(div(retry_after_ms, 1000), 1)
      )

  defp suggestion_error(_reason), do: gettext("Couldn't generate suggestions. Please try again.")

  # ── Rows ───────────────────────────────────────────────────────────────────

  defp opts(socket), do: [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

  defp load_page(%{assigns: %{descriptor: nil}} = socket, _page_opts),
    do: assign(socket, row_ids: [], rows: %{}, page: nil)

  defp load_page(socket, page_opts) do
    %{descriptor: descriptor, filters: filters} = socket.assigns
    page = Bulk.list_page(descriptor, filters, page_opts, opts(socket))

    rows =
      Map.new(page.results, fn record ->
        {record.id,
         new_row(
           record,
           descriptor,
           socket.assigns.actor,
           socket.assigns.current_org,
           record.__metadata__.keyset
         )}
      end)

    # Whether a later page exists. Ash's `more?` answers in the direction it
    # read: after a `before:` read it means "more before", so going back from a
    # later page always leaves one after it.
    more_after? = if Keyword.has_key?(page_opts, :before), do: true, else: page.more?

    assign(socket,
      row_ids: Enum.map(page.results, & &1.id),
      rows: rows,
      page: page,
      more_after?: more_after?
    )
  end

  # A row keeps its document's `Bulk.snapshot/1`, not the record (which
  # carries both block trees), and the keyset the page was read with, which a
  # record returned by a save does not have: paging continues from it.
  defp new_row(record, descriptor, actor, org, keyset) do
    values = Bulk.values(record)

    %{
      id: record.id,
      snapshot: Bulk.snapshot(record),
      keyset: keyset,
      state: record.state,
      shared: Bulk.shared_fields(record),
      title: Bulk.title(record),
      locale: record.locale,
      pending?: WorkingCopy.pending?(record),
      writable?: ContentTypes.can_write?(descriptor, record, actor, tenant: org),
      original: values,
      values: values,
      findings: Bulk.findings(values, Bulk.title(record), record.locale),
      status: nil,
      errors: [],
      suggesting?: false,
      suggestion: nil,
      suggestion_error: nil
    }
  end

  defp take_edits(row, posted, writable_fields) do
    edits =
      posted
      |> Map.take(editable(row, writable_fields))
      |> Map.filter(fn {_key, value} -> is_binary(value) end)

    put_values(row, Map.merge(row.values, edits))
  end

  defp put_values(row, values) do
    if values == row.values,
      do: row,
      else: %{row | values: values, findings: Bulk.findings(values, row.title, row.locale)}
  end

  defp update_row(socket, id, fun),
    do: assign(socket, :rows, Map.update!(socket.assigns.rows, id, fun))

  defp changes(row), do: Map.filter(row.values, fn {key, value} -> row.original[key] != value end)

  defp dirty?(socket), do: dirty_ids(socket) != []

  defp dirty_ids(socket),
    do: Enum.filter(socket.assigns.row_ids, &(changes(socket.assigns.rows[&1]) != %{}))

  defp saved(row, {:ok, record, how}, descriptor, actor, org) do
    broadcast_saved(descriptor, record)
    %{new_row(record, descriptor, actor, org, row.keyset) | status: how}
  end

  # Someone saved the document since this page read it. The row is rebuilt
  # from the database and the typed values stay on it, unsaved, so the person
  # can see what changed and save again over the newer version, or reload.
  defp saved(row, {:error, :stale}, descriptor, actor, org) do
    typed = changes(row)

    case Bulk.reload(descriptor, row.id, actor: actor, tenant: org) do
      {:ok, fresh} ->
        fresh_row = new_row(fresh, descriptor, actor, org, row.keyset)
        %{put_values(fresh_row, Map.merge(fresh_row.values, typed)) | status: :stale}

      {:error, _gone} ->
        %{row | status: :error, errors: [gettext("This document is no longer available.")]}
    end
  end

  defp saved(row, {:error, :gone}, _descriptor, _actor, _org),
    do: %{row | status: :error, errors: [gettext("This document is no longer available.")]}

  defp saved(row, {:error, :forbidden}, _descriptor, _actor, _org),
    do: %{
      row
      | status: :error,
        errors: [gettext("You don't have permission to change this document.")]
    }

  defp saved(row, {:error, errors}, _descriptor, _actor, _org) when is_list(errors),
    do: %{row | status: :error, errors: Enum.map(errors, &error_text/1)}

  # Worded like the editor's form errors: `AshPhoenix.FormData.Error` gives the
  # field and the message, `translate_error/1` translates it.
  defp error_text(error) do
    {field, message} =
      if AshPhoenix.FormData.Error.impl_for(error) do
        case AshPhoenix.FormData.Error.to_form_error(error) do
          [{field, message, vars} | _more] -> {field, translate_error({message, vars})}
          {field, message, vars} -> {field, translate_error({message, vars})}
          _none -> {nil, Exception.message(error)}
        end
      else
        {nil, Exception.message(error)}
      end

    if field, do: "#{field_label(to_string(field))}: #{message}", else: message
  end

  # Open editors of the document hear about the save the way they hear about
  # each other's (#694, #2775): the PID and nothing else, each re-reads as its
  # own actor. An idle editor refreshes; one with edits raises its conflict
  # banner now rather than at its next Save.
  defp broadcast_saved(descriptor, record) do
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      Presence.topic(descriptor.type, record.id),
      {:record_saved, self()}
    )
  end

  # The fields this row's inputs take: granted to the actor, and not a shared
  # field on a translation.
  defp editable(row, writable_fields), do: Enum.reject(writable_fields, &(&1 in row.shared))

  defp suggestable(row, writable_fields),
    do: Enum.filter(editable(row, writable_fields), &(&1 in Shared.seo_suggestion_fields()))

  defp reload_row(socket, id, :discard) do
    %{descriptor: descriptor, actor: actor, current_org: org} = socket.assigns

    case Bulk.reload(descriptor, id, opts(socket)) do
      {:ok, fresh} ->
        update_row(socket, id, &new_row(fresh, descriptor, actor, org, &1.keyset))

      {:error, _gone} ->
        update_row(
          socket,
          id,
          &%{&1 | status: :error, errors: [gettext("This document is no longer available.")]}
        )
    end
  end

  defp unsaved_message, do: gettext("Save or discard your changes first.")

  # ── Rendering ─────────────────────────────────────────────────────────────

  defp field_label("seo_title"), do: gettext("SEO title")
  defp field_label("seo_description"), do: gettext("Meta description")
  defp field_label("seo_keywords"), do: gettext("Keywords")
  defp field_label("seo_image"), do: gettext("Social image URL")
  defp field_label(other), do: other

  defp issue_label("title_missing"), do: gettext("SEO title missing")
  defp issue_label("title_short"), do: gettext("SEO title too short")
  defp issue_label("title_long"), do: gettext("SEO title too long")
  defp issue_label("description_missing"), do: gettext("Description missing")
  defp issue_label("description_short"), do: gettext("Description too short")
  defp issue_label("description_long"), do: gettext("Description too long")
  defp issue_label("keyphrase_missing"), do: gettext("Focus keyphrase missing")
  defp issue_label("image_missing"), do: gettext("Social image missing")

  defp status_label("draft"), do: gettext("Draft")
  defp status_label("in_review"), do: gettext("In review")
  defp status_label("published"), do: gettext("Published")
  defp status_label("archived"), do: gettext("Archived")
  # A state a newer release wrote (#3508), by its stored text.
  defp status_label(stored), do: stored

  defp type_options(types), do: Enum.map(types, &{&1.label, ListScope.type_value(&1)})

  defp limit_for("seo_title"), do: Seo.title_max()
  defp limit_for("seo_description"), do: Seo.description_max()
  defp limit_for(_field), do: nil

  defp finding_tone(%{severity: :error}), do: "text-error-ink"
  defp finding_tone(%{severity: :warning}), do: "text-warning-ink"
  defp finding_tone(_finding), do: "text-base-content/70"

  defp editor_path(descriptor, row),
    do: ~p"/editor/content/#{ListScope.type_value(descriptor)}/#{row.id}"

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:dirty_count, length(dirty_ids(%{assigns: assigns})))
      |> assign(:fields, Bulk.fields())

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:seo_bulk}
    >
      <.header>
        {gettext("SEO bulk editor")}
        <:subtitle>
          {gettext(
            "Fix titles, descriptions, keyphrases and social images across many documents. Edits to a published document go to its working copy: nothing readers see changes until you publish the changes from the editor."
          )}
        </:subtitle>
      </.header>

      <div :if={@types == []} class="card card-pad mt-6 text-sm text-base-content/70">
        {gettext("You can't edit any content type on this site.")}
      </div>

      <div :if={@descriptor} class="mt-6 space-y-4">
        <.form
          for={%{}}
          as={:filters}
          id="seo-bulk-filters"
          phx-change="filter"
          class="flex flex-wrap items-end gap-3"
        >
          <fieldset disabled={@dirty_count > 0} class="contents">
            <div class="w-48">
              <.input
                type="select"
                name="type"
                id="seo-bulk-type"
                label={gettext("Content type")}
                options={type_options(@types)}
                value={@filters.type}
              />
            </div>
            <div :if={length(@locales) > 1} class="w-36">
              <.input
                type="select"
                name="locale"
                id="seo-bulk-locale"
                label={gettext("Locale")}
                prompt={gettext("Any locale")}
                options={Enum.map(@locales, &{I18n.language_name(&1), &1})}
                value={@filters.locale}
              />
            </div>
            <div class="w-40">
              <.input
                type="select"
                name="state"
                id="seo-bulk-state"
                label={gettext("Status")}
                prompt={gettext("Any status")}
                options={Enum.map(Bulk.states(), &{status_label(&1), &1})}
                value={@filters.state}
              />
            </div>
            <div class="w-56">
              <.input
                type="select"
                name="issue"
                id="seo-bulk-issue"
                label={gettext("Problem")}
                prompt={gettext("Any")}
                options={Enum.map(Bulk.issues(), &{issue_label(&1), &1})}
                value={@filters.issue}
              />
            </div>
          </fieldset>
        </.form>

        <p :if={@row_ids == []} class="card card-pad text-sm text-base-content/70" id="seo-bulk-empty">
          {gettext("No documents match these filters.")}
        </p>

        <.form
          :if={@row_ids != []}
          for={%{}}
          as={:rows}
          id="seo-bulk-form"
          phx-change="edit"
          phx-submit="save"
          data-drafts={to_string(@offset > 0 and @dirty_count > 0)}
        >
          <div class="sticky top-0 z-10 flex flex-wrap items-center justify-between gap-3 bg-base-100/90 py-2 backdrop-blur">
            <p class="text-sm text-base-content/70">
              <%= if @dirty_count > 0 do %>
                {ngettext(
                  "One document has unsaved changes.",
                  "%{count} documents have unsaved changes.",
                  @dirty_count
                )}
              <% else %>
                {gettext("Edit any field, then save. Each document is saved on its own.")}
              <% end %>
            </p>
            <div class="flex gap-2">
              <.button
                :if={@dirty_count > 0}
                type="button"
                size="sm"
                variant="ghost"
                phx-click="discard"
              >
                {gettext("Discard changes")}
              </.button>
              <.button
                type="submit"
                size="sm"
                variant="primary"
                disabled={@dirty_count == 0}
                phx-disable-with={gettext("Saving…")}
              >
                {gettext("Save changes")}
              </.button>
            </div>
          </div>

          <div class="overflow-x-auto">
            <table class="table" id="seo-bulk-table">
              <thead>
                <tr>
                  <th class="min-w-48">{gettext("Document")}</th>
                  <th :for={field <- @fields} class="min-w-56">
                    {field_label(field)}
                    <span
                      :if={field == "seo_keywords"}
                      class="block text-xs font-normal text-base-content/70"
                    >
                      {gettext("The first one is the focus keyphrase.")}
                    </span>
                  </th>
                </tr>
              </thead>
              <tbody>
                <.seo_row
                  :for={id <- @row_ids}
                  row={@rows[id]}
                  fields={@fields}
                  writable_fields={@writable_fields}
                  descriptor={@descriptor}
                  ai?={@ai?}
                />
              </tbody>
            </table>
          </div>
        </.form>

        <nav
          :if={@page && (@offset > 0 or @more_after?)}
          class="flex items-center justify-end gap-2"
          aria-label={gettext("Pages")}
        >
          <.button
            size="sm"
            variant="ghost"
            phx-click="page"
            phx-value-to="prev"
            disabled={@offset == 0}
          >
            {gettext("Previous")}
          </.button>
          <.button
            size="sm"
            variant="ghost"
            phx-click="page"
            phx-value-to="next"
            disabled={not @more_after?}
          >
            {gettext("Next")}
          </.button>
        </nav>
      </div>
    </Layouts.console>
    """
  end

  attr :row, :map, required: true
  attr :fields, :list, required: true
  attr :writable_fields, :list, required: true
  attr :descriptor, :map, required: true
  attr :ai?, :boolean, required: true

  defp seo_row(assigns) do
    ~H"""
    <tr
      id={"seo-row-#{@row.id}"}
      class={[
        "align-top transition-colors",
        @row.status in [:error, :stale] && "bg-error/5",
        @row.status in [:saved, :held] && "bg-success/5"
      ]}
    >
      <td>
        <.link navigate={editor_path(@descriptor, @row)} class="font-medium hover:underline">
          {if @row.title == "", do: gettext("(untitled)"), else: @row.title}
        </.link>
        <div class="mt-1 flex flex-wrap gap-1">
          <.badge>{status_label(to_string(@row.state))}</.badge>
          <.badge variant="outline">{@row.locale}</.badge>
          <.badge :if={@row.pending?} variant="info">{gettext("edited since publishing")}</.badge>
        </div>
        <p :if={@row.status == :saved} class="mt-2 text-xs text-success-ink" role="status">
          {gettext("Saved.")}
        </p>
        <p :if={@row.status == :held} class="mt-2 text-xs text-success-ink" role="status">
          {gettext("Saved to the working copy. Publish the changes from the editor.")}
        </p>
        <div :if={@row.status == :stale} class="mt-2 text-xs text-error-ink" role="alert">
          {gettext(
            "Someone else changed this document since the page loaded. Its latest version is shown, with your edits kept on top: check them and save again."
          )}
          <button type="button" class="btn-link" phx-click="reload_row" phx-value-id={@row.id}>
            {gettext("Drop my edits")}
          </button>
        </div>
        <ul :if={@row.status == :error} class="mt-2 space-y-1 text-xs text-error-ink" role="alert">
          <li :for={error <- @row.errors}>{error}</li>
        </ul>
        <p :if={not @row.writable?} class="mt-2 text-xs text-base-content/70">
          {gettext("Read-only for you.")}
        </p>
        <div :if={@ai? and @row.writable? and suggestable(@row, @writable_fields) != []} class="mt-2">
          <button
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="suggest"
            phx-value-id={@row.id}
            disabled={@row.suggesting?}
          >
            <.icon name="hero-sparkles" class="size-4" />
            {if @row.suggesting?, do: gettext("Suggesting…"), else: gettext("Suggest with AI")}
          </button>
        </div>
      </td>
      <td :for={field <- @fields}>
        <.input
          :if={field == "seo_description"}
          type="textarea"
          id={"seo-#{@row.id}-#{field}"}
          name={"rows[#{@row.id}][#{field}]"}
          value={@row.values[field]}
          rows="3"
          disabled={not @row.writable? or field not in editable(@row, @writable_fields)}
          aria-label={field_label(field)}
          phx-debounce="300"
        />
        <.input
          :if={field != "seo_description"}
          type={if field == "seo_image", do: "url", else: "text"}
          id={"seo-#{@row.id}-#{field}"}
          name={"rows[#{@row.id}][#{field}]"}
          value={@row.values[field]}
          disabled={not @row.writable? or field not in editable(@row, @writable_fields)}
          aria-label={field_label(field)}
          phx-debounce="300"
        />
        <p :if={field in @row.shared} class="mt-1 text-xs text-base-content/70">
          {gettext("Shared with the other languages: edit it on the original.")}
        </p>
        <p
          :if={limit_for(field)}
          class={[
            "mt-1 text-xs tabular-nums",
            String.length(@row.values[field]) > limit_for(field) && "text-warning-ink",
            String.length(@row.values[field]) <= limit_for(field) && "text-base-content/70"
          ]}
        >
          {String.length(@row.values[field])}/{limit_for(field)}
        </p>
        <ul class="mt-1 space-y-0.5">
          <li
            :for={finding <- Enum.filter(@row.findings, &(to_string(&1.field) == field))}
            class={["text-xs", finding_tone(finding)]}
            data-finding={finding.code}
          >
            {SeoComponents.finding_message(finding)}
          </li>
        </ul>
        <div
          :if={@row.suggestion && field in ~w(seo_title seo_description seo_keywords)}
          class="mt-2 rounded-md border border-primary/30 bg-primary/5 p-2 text-xs"
          data-suggestion={field}
        >
          {suggested(@row.suggestion, field) || gettext("No suggestion.")}
        </div>
        <div
          :if={@row.suggestion && field == "seo_image"}
          class="mt-2 flex gap-2"
        >
          <button
            type="button"
            class="btn btn-primary btn-sm"
            phx-click="use_suggestion"
            phx-value-id={@row.id}
          >
            {gettext("Use suggestion")}
          </button>
          <button
            type="button"
            class="btn btn-ghost btn-sm"
            phx-click="dismiss_suggestion"
            phx-value-id={@row.id}
          >
            {gettext("Dismiss")}
          </button>
        </div>
        <p :if={@row.suggestion_error && field == "seo_title"} class="mt-2 text-xs text-error-ink">
          {@row.suggestion_error}
        </p>
      </td>
    </tr>
    """
  end

  defp suggested(%Draft{seo_title: title}, "seo_title"), do: title
  defp suggested(%Draft{seo_description: description}, "seo_description"), do: description

  defp suggested(%Draft{seo_keywords: [_ | _]} = draft, "seo_keywords"),
    do: Draft.keywords_string(draft)

  defp suggested(_draft, _field), do: nil
end
