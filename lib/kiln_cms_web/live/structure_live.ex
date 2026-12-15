defmodule KilnCMSWeb.StructureLive do
  @moduledoc """
  The content tree for one type (#1597, decision D21) — `/editor/structure/:type`.

  The content list answers "where is that document?"; this answers "what is the
  shape of this section?". Drag to reorder within a level, indent/outdent to
  change depth, and every change writes through `:move`.

  ## One type at a time

  A parent is a record of the **same** type (`KilnCMS.CMS.ContentTree`), so a
  tree spans one type and the type is in the URL rather than a filter. A mixed
  tree would have to draw edges that cannot exist.

  ## Depth is changed with buttons, not by dragging across levels

  The same call `KilnCMSWeb.MenuLive` makes, for the same reasons and with more
  at stake: dropping *into* a sibling is a small target, ambiguous at the
  boundary between "after this" and "inside this", and unreachable from a
  keyboard. This tree decides where documents live and — with an `[ancestors]`
  alias pattern — what their URLs are, so building it without a mouse matters
  more than the gesture does. Indent means "become the child of the sibling
  directly above", which is the only placement predictable from the visual
  order, and what Drupal and WordPress both do.

  ## No filtering, no paging

  Deliberately. A filtered tree is not a tree: hiding a parent would either
  orphan its children on screen or silently promote them, and both lie about
  the structure being edited. The whole type is loaded, which is bounded by
  `KilnCMS.CMS.ContentTree.max_depth/0` in depth but not in breadth — the same
  honest limit `candidate_parents/3` carries, and the same answer if a site
  outgrows it (search-as-you-type, lazily expanded levels), rather than a
  half-measure now.

  ## A parent the page cannot see (#2760)

  Trash is a soft delete that leaves the children's `parent_id` set, and the
  list loads neither trashed rows nor any the actor cannot read. Such a
  *detached* document is drawn at the top level with a marker, rather than
  grouped under an id no level renders. Dragging it within the top level, or
  outdenting it, gives it `parent_id: nil`; a drag of some other row leaves its
  `parent_id` alone, so restoring the parent still brings it back. Outdenting
  one of its children lands at the top level too, never under
  the parent nobody can see (`KilnCMS.CMS.Validations.ContentPlacement` would
  refuse that).

  A detached document can still take children (#3378): indenting under it is a
  move under a live parent, and its trashed ancestors count toward the depth
  cap. The indent button is judged on the real depth of the row above
  (`KilnCMS.CMS.ContentTree.depths/3`), not the level it is drawn at, and is
  off under a row whose parent this actor cannot read.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.CMS.ContentTree
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Menus

  @list_fields [:id, :title, :slug, :state, :parent_id, :position, :path_alias]

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:actor, socket.assigns.current_user)
     |> assign(:max_depth, ContentTree.max_depth())}
  end

  @impl true
  def handle_params(%{"type" => type}, _uri, socket) do
    case ContentTypes.get(type, socket.assigns.current_org) do
      nil ->
        {:noreply,
         socket
         |> put_flash(:error, gettext("No such content type."))
         |> push_navigate(to: ~p"/editor")}

      ct ->
        {:noreply,
         socket
         |> assign(:ct, ct)
         |> assign(:page_title, gettext("Structure: %{type}", type: ct.label))
         |> load_tree()}
    end
  end

  # Drag reorders one level: renumber it from the dropped order.
  #
  # Ids from another level are ignored rather than trusted — the hook reports
  # the list it belongs to, but the payload is client-supplied, and a `position`
  # written against the wrong parent would reorder a level nobody dragged.
  @impl true
  def handle_event("reorder_items", %{"parent_id" => parent_id, "order" => order}, socket)
      when is_binary(parent_id) and is_list(order) do
    parent_id = if parent_id == "", do: nil, else: parent_id
    drawn = socket |> siblings(parent_id) |> Enum.map(& &1.id)
    level_ids = MapSet.new(drawn)
    dragged = dragged_id(drawn, Enum.filter(order, &MapSet.member?(level_ids, &1)))

    failed? =
      order
      |> Enum.with_index()
      |> Enum.any?(fn {id, index} ->
        if MapSet.member?(level_ids, id) do
          record = find(socket, id)
          attrs = reorder_attrs(socket, record, index, id == dragged)
          match?({:error, _}, move(socket, record, attrs))
        else
          # Another level's id.
          false
        end
      end)

    socket = load_tree(socket)

    # A half-renumbered level leaves duplicate positions, which reads as a drop
    # that silently did not stick.
    {:noreply,
     if(failed?,
       do: put_flash(socket, :error, gettext("Couldn't save the new order.")),
       else: socket
     )}
  end

  # Indent: become the child of the sibling directly above.
  def handle_event("indent", %{"id" => id}, socket) when is_binary(id) do
    with %{} = record <- find(socket, id),
         %{} = above <- sibling_above(socket, record) do
      apply_move(socket, record, %{parent_id: above.id, position: next_position(socket, above.id)})
    else
      _ -> {:noreply, socket}
    end
  end

  # Outdent: become the next sibling of the current parent. A detached document
  # is drawn at the top level already, so outdenting it detaches it for real.
  def handle_event("outdent", %{"id" => id}, socket) when is_binary(id) do
    with %{parent_id: parent_id} = record when not is_nil(parent_id) <- find(socket, id),
         {:ok, target} <- outdent_target(socket, record) do
      apply_move(socket, record, %{parent_id: target, position: next_position(socket, target)})
    else
      _ -> {:noreply, socket}
    end
  end

  defp outdent_target(socket, record) do
    if detached?(socket, record) do
      {:ok, nil}
    else
      {:ok, socket |> find(record.parent_id) |> shown_parent_id(socket)}
    end
  end

  # The detached document the user dragged stops pointing at its hidden parent.
  # Every other row only changes position, a detached one included: severing it
  # too would mean restoring its parent from the trash no longer brings it back,
  # because of a drag that never touched it. A position on a row that keeps a
  # hidden `parent_id` is harmless; it only orders siblings under that parent.
  defp reorder_attrs(socket, record, index, dragged?) do
    if dragged? and detached?(socket, record),
      do: %{parent_id: nil, position: index},
      else: %{position: index}
  end

  # Which row a drag moved, worked out from the level as drawn and the dropped
  # order: the hook (`MenuSortable`, shared with the menu builder) reports only
  # the order. One drag moves one row, so the two orders differ in a single
  # window that is the old one rotated by one place. Anything else (a stale
  # page, a hand-sent payload) names no row. Neither does a swap of two
  # neighbors, where either could have been the one dragged; outdent detaches
  # a row explicitly.
  defp dragged_id(drawn, dropped) when length(drawn) == length(dropped) do
    pairs = Enum.zip(drawn, dropped)

    with first when is_integer(first) <- Enum.find_index(pairs, fn {a, b} -> a != b end) do
      last = length(pairs) - 1 - Enum.find_index(Enum.reverse(pairs), fn {a, b} -> a != b end)
      old = Enum.slice(drawn, first..last//1)
      new = Enum.slice(dropped, first..last//1)

      cond do
        last - first < 2 -> nil
        new == tl(old) ++ [hd(old)] -> hd(old)
        new == [List.last(old) | Enum.drop(old, -1)] -> List.last(old)
        true -> nil
      end
    end
  end

  defp dragged_id(_drawn, _dropped), do: nil

  defp detached?(socket, record), do: MapSet.member?(socket.assigns.detached, record.id)

  # The parent the tree draws `record` under: its own, unless that is not loaded.
  defp shown_parent_id(record, socket),
    do: if(detached?(socket, record), do: nil, else: record.parent_id)

  defp apply_move(socket, record, attrs) do
    case move(socket, record, attrs) do
      {:ok, _moved} ->
        {:noreply, load_tree(socket)}

      {:error, error} ->
        # The reason is actionable here — "would nest deeper than N levels" is
        # the whole point of the disabled state this bypassed.
        {:noreply, socket |> load_tree() |> put_flash(:error, move_error(error))}
    end
  end

  # Re-read the full record before writing. The tree is loaded with a narrow
  # `select` (a level of this page must not drag every document's block tree
  # into the socket), and a narrow record handed to a write raises: PaperTrail
  # JSON-encodes the attributes and `Ash.NotLoaded` has no encoder. The content
  # list makes the same re-fetch before its workflow actions, for the same
  # reason.
  defp move(socket, record, attrs) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

    with {:ok, full} <- ContentTypes.get_record(socket.assigns.ct, record.id, opts) do
      ContentTypes.move(socket.assigns.ct, full, attrs, opts)
    end
  end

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

  defp find(socket, id), do: Enum.find(socket.assigns.records, &(&1.id == id))

  defp sibling_above(socket, record) do
    socket
    |> siblings(shown_parent_id(record, socket))
    |> Enum.take_while(&(&1.id != record.id))
    |> List.last()
  end

  # The level as drawn, so the top level includes detached documents.
  defp siblings(socket, parent_id), do: Map.get(socket.assigns.by_parent, parent_id, [])

  # One past the last child, so an indented document lands at the end of its
  # new level rather than colliding with an existing position.
  defp next_position(socket, parent_id) do
    socket
    |> siblings(parent_id)
    |> Enum.map(& &1.position)
    |> Enum.max(fn -> -1 end)
    |> Kernel.+(1)
  end

  defp load_tree(socket) do
    records =
      ContentTypes.list!(socket.assigns.ct,
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        query: [select: @list_fields, sort: [position: :asc, title: :asc]]
      )

    # One read for the whole page, not one per node: which documents the site's
    # menus actually link to (#1597). Refreshed with the tree, so a move does
    # not leave a stale badge behind.
    linked = Menus.linked_content_ids(socket.assigns.current_org)

    orphans =
      records
      |> Enum.filter(&orphan?(&1, linked))
      |> MapSet.new(& &1.id)

    # A parent that is not loaded (trashed, or unreadable to this actor) would
    # otherwise group its children under an id no level renders (#2760).
    ids = MapSet.new(records, & &1.id)

    detached =
      records
      |> Enum.filter(&(&1.parent_id && not MapSet.member?(ids, &1.parent_id)))
      |> MapSet.new(& &1.id)

    by_parent =
      Enum.group_by(records, &if(MapSet.member?(detached, &1.id), do: nil, else: &1.parent_id))

    # The depth each row really sits at, trashed ancestors counted (#3378): a
    # detached row is drawn at the top level, but indenting under it nests as
    # deep as its real place, which is what `ContentPlacement` judges.
    depths =
      ContentTree.depths(socket.assigns.ct, records,
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org
      )

    socket
    |> assign(:records, records)
    |> assign(:by_parent, by_parent)
    |> assign(:detached, detached)
    |> assign(:depths, depths)
    |> assign(:orphans, orphans)
  end

  # Only a PUBLISHED document can be orphaned. A draft nothing links to is the
  # normal state of a draft, and badging it would make the signal worthless by
  # firing on almost everything.
  defp orphan?(%{state: :published, id: id}, linked), do: not MapSet.member?(linked, id)
  defp orphan?(_record, _linked), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:content}
    >
      <div class="space-y-6">
        <header class="flex flex-wrap items-center justify-between gap-3">
          <div>
            <h1 class="text-xl font-semibold">{gettext("Structure")}</h1>
            <p class="text-sm text-base-content/60">
              {gettext("Where each %{type} sits. Drag to reorder; indent to nest.", type: @ct.label)}
            </p>
          </div>
          <.link navigate={~p"/editor?type=#{type_value(@ct)}"} class="btn btn-default">
            {gettext("Back to the list")}
          </.link>
        </header>

        <p :if={MapSet.size(@orphans) > 0} class="text-sm text-base-content/70" role="status">
          <.icon name="hero-exclamation-triangle" class="size-4 text-warning" />
          {ngettext(
            "1 published document is in no menu.",
            "%{count} published documents are in no menu.",
            MapSet.size(@orphans)
          )}
        </p>

        <p :if={@records == []} class="text-sm text-base-content/60" role="status">
          {gettext("Nothing to arrange yet.")}
        </p>

        <.level
          :if={@records != []}
          nodes={Map.get(@by_parent, nil, [])}
          by_parent={@by_parent}
          parent_id={nil}
          depth={1}
          max_depth={@max_depth}
          ct={@ct}
          orphans={@orphans}
          detached={@detached}
          depths={@depths}
        />
      </div>
    </Layouts.console>
    """
  end

  # One level: a sortable list of siblings, each with its own children below.
  # `data-parent-id` is what lets one hook serve every level — the same
  # `MenuSortable` hook the menu builder uses, which reports `{parent_id,
  # order}` rather than a bare order for exactly this reason.
  attr :nodes, :list, required: true
  attr :by_parent, :map, required: true
  attr :parent_id, :any, default: nil
  attr :depth, :integer, required: true
  attr :max_depth, :integer, required: true
  attr :ct, :map, required: true
  attr :orphans, :any, required: true
  attr :detached, :any, required: true
  attr :depths, :map, required: true

  defp level(assigns) do
    ~H"""
    <ul
      id={"structure-level-#{@parent_id || "root"}"}
      phx-hook="MenuSortable"
      data-parent-id={@parent_id}
      class={["space-y-2", @depth > 1 && "ml-6 mt-2 border-l border-base-content/10 pl-4"]}
    >
      <li :for={node <- @nodes} data-sort-id={node.id} class="list-none">
        <div class="card flex flex-wrap items-center gap-3 p-3">
          <span
            data-drag-handle
            class="cursor-grab text-base-content/40 active:cursor-grabbing"
            aria-hidden="true"
          >
            <.icon name="hero-bars-2" class="size-4" />
          </span>

          <div class="min-w-0 flex-1">
            <p class="truncate font-medium">
              {node.title}
              <.badge
                :if={MapSet.member?(@orphans, node.id)}
                variant="warning"
                class="ml-2 align-middle"
              >
                <span title={gettext("Published, but no menu links to it.")}>
                  {gettext("Not in any menu")}
                </span>
              </.badge>
              <.badge
                :if={MapSet.member?(@detached, node.id)}
                variant="neutral"
                class="ml-2 align-middle"
              >
                <span title={
                  gettext(
                    "Its parent is in the trash or not visible to you. Outdent to make it top-level."
                  )
                }>
                  {gettext("Parent unavailable")}
                </span>
              </.badge>
            </p>
            <p class="truncate font-mono text-xs text-base-content/60">
              {node.path_alias || "/#{node.slug}"}
            </p>
          </div>

          <div class="flex items-center gap-1">
            <button
              type="button"
              phx-click="indent"
              phx-value-id={node.id}
              disabled={not indentable?(node, @nodes, @depths, @max_depth)}
              aria-label={gettext("Indent")}
              class="btn btn-sm btn-ghost"
            >
              <.icon name="hero-arrow-right" class="size-4" />
            </button>
            <button
              :if={@parent_id || MapSet.member?(@detached, node.id)}
              type="button"
              phx-click="outdent"
              phx-value-id={node.id}
              aria-label={gettext("Outdent")}
              class="btn btn-sm btn-ghost"
            >
              <.icon name="hero-arrow-left" class="size-4" />
            </button>
            <.link
              navigate={~p"/editor/content/#{type_value(@ct)}/#{node.id}"}
              class="btn btn-sm btn-default"
            >
              {gettext("Edit")}
            </.link>
          </div>
        </div>

        <.level
          :if={Map.get(@by_parent, node.id, []) != []}
          nodes={Map.get(@by_parent, node.id, [])}
          by_parent={@by_parent}
          parent_id={node.id}
          depth={@depth + 1}
          max_depth={@max_depth}
          ct={@ct}
          orphans={@orphans}
          detached={@detached}
          depths={@depths}
        />
      </li>
    </ul>
    """
  end

  # Indent makes `node` the child of the sibling drawn above it, so what counts
  # is that sibling's REAL depth (`ContentTree.depths/3`), not the level it is
  # drawn at: a detached row sits at the top level on screen but as deep as its
  # trashed ancestors put it (#3378). The first sibling has nothing above it; a
  # sibling whose depth is unknown (a parent this actor cannot read) is a place
  # the write refuses. The subtree `node` carries is still the write's to judge.
  defp indentable?(node, nodes, depths, max_depth) do
    case nodes |> Enum.take_while(&(&1.id != node.id)) |> List.last() do
      nil -> false
      above -> is_integer(depths[above.id]) and depths[above.id] < max_depth
    end
  end

  defp type_value(%{source: :dynamic, name: name}), do: name
  defp type_value(%{type: type}), do: to_string(type)
end
