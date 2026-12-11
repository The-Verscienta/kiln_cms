defmodule KilnCMS.CMS.Menus do
  @moduledoc """
  Delivery-side resolution of a navigation menu (#466): the flat
  `KilnCMS.CMS.MenuItem` rows of one menu, folded into a tree with every
  destination resolved to a **live URL**.

  Two things happen here that can't happen in the stored rows:

    * a `:content` item's URL is computed from the target's *current* published
      path, so a slug rename moves the nav with it and never leaves a dead link
      — the same live-resolution contract `KilnCMS.CMS.Redirects` has, and the
      reason the item stores a reference rather than a path;
    * an item whose target isn't visible to the caller is **dropped**, with its
      subtree, rather than rendered as a link to a 404. An unpublished, trashed
      or deleted target is invisible to everyone; that is the whole
      "published-content visibility rules apply" requirement, and it has to live
      here because the stored row has no idea who is asking.

  One read per content type plus one for the items, regardless of tree size:
  nav sits on the anonymous delivery path and must not cost a query per link.

  ## What a cycle does here

  Stored data can hold a cycle that the write-time guards didn't catch — two
  editors re-parenting concurrently each validate against pre-commit state. The
  walk is safe regardless: it descends only from `parent_id == nil` and emits
  each node under its single parent, so a cycle's members are simply unreachable
  from any root and vanish from the served tree. That is silent data loss, not a
  hang — the guards exist to keep an editor's menu intact, not to keep delivery
  alive.
  """

  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Menu
  alias KilnCMS.CMS.MenuItem
  alias KilnCMS.CMS.Slugs
  alias KilnCMS.I18n

  @typedoc """
  A resolved menu node: the item's own fields plus `url` (nil for a `:none`
  heading) and its resolved `children`.
  """
  @type node_map :: %{
          id: Ash.UUID.t(),
          label: String.t(),
          url: String.t() | nil,
          link_type: atom(),
          open_in_new_tab: boolean(),
          children: [node_map()]
        }

  # Matches the branding/code-injection TTL; the writing node is invalidated
  # precisely by `Changes.BustPublicMenus`, so the TTL only bounds staleness
  # for writes the change modules cannot see (a restore, direct SQL).
  @public_ttl :timer.minutes(5)

  # `delivered/3`'s cap (#3343): menus resolved per `/mcp` `read_menus` call.
  @max_delivered 50

  @doc """
  The cached anonymous-audience tree for the menu `key` in `locale` (#1318) —
  what the delivery header/footer render. `[]` both when the menu is empty and
  when no such menu exists, and the empty answer is cached too: a branding row
  naming a since-deleted key must not turn every page view into a fresh read.

  Cached because the delivery chrome renders per request while the content
  cache's hit path does zero queries — an uncached tree would put `resolve/4`'s
  reads back on every hit. Anonymous audience only, deliberately: this feeds a
  shared cache, and a tree widened by one signed-in reader's audiences must
  never be served to the next anonymous one.
  """
  @spec public_tree(String.t(), String.t(), Ash.UUID.t()) :: [node_map()]
  def public_tree(key, locale, org_id) do
    KilnCMS.Cache.fetch(
      KilnCMS.Cache.public_menu_key(org_id, key, locale),
      @public_ttl,
      fn ->
        case resolve(key, locale, org_id) do
          {:ok, _menu, tree} -> tree
          :not_found -> not_found_tree(org_id)
        end
      end
    ) || []
  end

  # A miss is cached as `[]` — except while the site's fallback settings cannot
  # be read. The walk then tried the requested locale alone
  # (`KilnCMS.I18n.Fallback.unavailable/0`), so "no menu" may only mean "the
  # chain was not consulted", and caching that would blank a French page's
  # navigation for the whole TTL on a site that chains `fr-CA → fr`. `nil` is
  # never cached, so the next request walks the chain again.
  defp not_found_tree(org_id) do
    if KilnCMS.I18n.Fallback.chains(org_id).degraded?, do: nil, else: []
  end

  @doc """
  The menu `key` in `locale`, resolved for `org_id` — `{:ok, menu, tree}`, or
  `:not_found` when no such menu exists for that locale.

  A missing locale variant falls back only along a chain someone **configured**
  — the site's `SiteLocaleSettings`, the operator's `:i18n` `fallbacks`, or the
  request's own `fallback_locale` (`KilnCMS.I18n.Fallback`). It never takes the
  implicit last hop to the default locale that content takes: serving English
  navigation on a French page is a worse answer than serving none unless the
  site said otherwise. The returned menu's `locale` is the one served.

  ## Options

    * `:audiences` — which audience tiers the reader holds. Because the
      target read runs without a reader's policies, its filter is the sole
      security boundary, so it gates the audience axis too, not just publish state (`Content`'s rule for
      exactly this shape). Defaults to `[:public]`, which is what an anonymous
      caller gets — the same answer the sitemap and the feeds give. A front end
      that has authenticated its reader can widen it.
    * `:include_hidden?` — keep items an editor switched off and items whose
      target isn't published. For the editor's own preview of a menu; never for
      delivery. Defaults to `false`.
    * `:fallback` — the request's fallback mode (`:site`, `:none`,
      `{:only, locale}`). Defaults to `:site`.
    * `:targets?` — add `target_type` and `target_id` to each `:content`
      node, for a caller that goes on to read or edit the linked record (the
      `/mcp` `read_menus` tool). Only kept nodes carry them, so they name
      nothing the URL didn't already. Defaults to `false`, which is the shape
      `GET /api/menus/:key` and the GraphQL `menu` query serve.
  """
  @spec resolve(String.t(), String.t(), Ash.UUID.t(), keyword()) ::
          {:ok, Menu.t(), [node_map()]} | :not_found
  def resolve(key, locale, org_id, opts \\ []) do
    mode = Keyword.get(opts, :fallback, :site)

    org_id
    |> KilnCMS.I18n.Fallback.chain(locale, mode, implicit_default?: false)
    |> Enum.find_value(:not_found, fn step ->
      # Under the policies with no actor: `Menu` is world-readable
      # (`action_type(:read) → always()`). `authorize_with: :error` so a future
      # narrower policy raises rather than reading as "no such menu".
      case CMS.get_menu_by_key!(key, step,
             authorize_with: :error,
             tenant: org_id,
             not_found_error?: false
           ) do
        nil -> nil
        menu -> {:ok, menu, tree(menu, org_id, opts)}
      end
    end)
  end

  @doc """
  Every menu of `org_id` matching `filters` (`:key`, `:locale`), each resolved
  for `actor` as delivery resolves it (#3343): `%{key, name, locale, items}`,
  `items` being `tree/3`'s nodes with `targets?: true`.

  What the `/mcp` `read_menus` tool returns, whoever holds the key. The stored
  rows carry hidden items and links to unpublished content, so no role gets
  them here: the tree is the one a visitor holding `actor`'s audiences on this
  site would be served — `:public` plus `KilnCMS.Accounts.Scoping.audiences/2`,
  the same per-org, fail-closed answer the content read policies use
  (`Checks.InAudience`). A platform admin with no membership on the site, or
  an actor whose membership is pending, gets the public tree.

  No locale fallback: it lists the variants that exist.

  At most `max_delivered/0` menus per call. Each costs a read of its items and
  one per content type it links to, so a call that matches more is refused
  with `{:error, :too_many_menus}` rather than resolving them all; narrowing by
  `:key` or `:locale` is the way through. Refused, not truncated: a cut-off
  list reads as "the site has no such menu".
  """
  @spec delivered(map() | nil, Ash.UUID.t(), keyword()) ::
          {:ok, [map()]} | {:error, :too_many_menus}
  def delivered(actor, org_id, filters \\ []) do
    filter = Keyword.take(filters, [:key, :locale]) |> Enum.reject(&is_nil(elem(&1, 1)))

    # Under the policies with no actor, as `resolve/4` reads: `Menu` is
    # world-readable, and the menu's identity is not what is gated. One row
    # past the cap tells "exactly at the cap" from "over it".
    [
      query: [filter: filter, limit: @max_delivered + 1],
      authorize_with: :error,
      tenant: org_id
    ]
    |> CMS.list_menus!()
    |> case do
      menus when length(menus) > @max_delivered ->
        {:error, :too_many_menus}

      menus ->
        audiences = Enum.uniq([:public | KilnCMS.Accounts.Scoping.audiences(actor, org_id)])
        {:ok, Enum.map(menus, &delivered_menu(&1, org_id, audiences))}
    end
  end

  @doc "The most menus `delivered/3` resolves in one call."
  @spec max_delivered() :: pos_integer()
  def max_delivered, do: @max_delivered

  defp delivered_menu(menu, org_id, audiences) do
    %{
      key: menu.key,
      name: menu.name,
      locale: menu.locale,
      items: tree(menu, org_id, audiences: audiences, targets?: true)
    }
  end

  @doc """
  The menu's items that **no chain of parents reaches a root from** (#900).

  `build/3` descends from `parent_id == nil` and emits each item under its one
  parent, so an item in a parent cycle is not rendered anywhere: it and its
  whole subtree disappear from the served menu *and* from the editor's tree, with
  no error and no row deleted. The editor's only signal is "my navigation section
  vanished", and because the items aren't rendered they cannot be selected,
  edited or outdented back into place.

  A cycle can be committed by two editors re-parenting at the same time —
  `Validations.MenuItemPlacement` walks the ancestor chain with plain reads
  outside any lock, so under READ COMMITTED each validates against pre-commit
  state and neither sees the other's write. This does not close that race; it
  makes the outcome visible and recoverable, which also covers a cycle arriving
  from a restore or direct SQL.

  Purely structural, and deliberately **not** filtered by `keep?/3`: an item
  hidden by an editor, or one whose target is unpublished, is legitimately
  absent from a rendered tree and is not detached. The question here is only
  whether following `parent_id` terminates at a root within this menu.
  """
  @spec detached(Menu.t(), Ash.UUID.t()) :: [MenuItem.t()]
  def detached(menu, org_id) do
    MenuItem
    |> Ash.Query.filter(menu_id == ^menu.id)
    |> Ash.Query.sort(position: :asc, label: :asc)
    |> read_items(org_id)
    |> detached()
  end

  @doc """
  Every document id this site's menus actually link to (#1597, D21).

  The question behind "is this published document reachable?" — a document in
  no menu is one a visitor can only find by knowing its URL, which for a
  section an editor just built is usually a mistake rather than a choice.

  ## What counts as a link

  A menu item makes its target reachable only if it would **render**:

    * `link_type: :content` with a `target_id` — a `:url` item pointing at the
      same page by hand is invisible to this, because nothing records that it
      is the same page;
    * `visible` itself, and `visible` all the way up its chain — an item inside
      a section an editor switched off is not a way in;
    * **rooted** within its menu — an item whose `parent_id` chain does not
      terminate at a root never renders at all (`detached/1`), so it links
      nothing. A cycle is treated the same way, and terminates the walk.

  Across every menu and locale in the org: linked from one is linked.

  ## What it does not know

  Whether the *target* is published. That is the caller's question — this
  answers "do the menus point here", and a draft that nothing points at is not
  yet a problem. Nor does it know about links from content bodies, or a theme
  that renders a section's children on its own; a document can be reachable by
  routes this cannot see, which is why the editor-facing wording is "not in any
  menu" rather than "unreachable".
  """
  @spec linked_content_ids(Ash.UUID.t()) :: MapSet.t(Ash.UUID.t())
  def linked_content_ids(org_id) do
    MenuItem
    |> Ash.Query.sort(position: :asc, label: :asc)
    |> read_items(org_id)
    # Grouped per menu because rootedness is a property within one menu's
    # items, and the whole set is read unfiltered: filtering first would break
    # the chains the walk needs, making a visible child of a visible parent
    # look detached because some unrelated sibling was dropped.
    |> Enum.group_by(& &1.menu_id)
    |> Enum.flat_map(fn {_menu_id, items} -> renderable_targets(items) end)
    |> MapSet.new()
  end

  defp renderable_targets(items) do
    by_id = Map.new(items, &{&1.id, &1})

    for %{link_type: :content, target_id: target_id} = item <- items,
        not is_nil(target_id),
        renderable?(item, by_id, []),
        do: target_id
  end

  # Visible, with a visible chain, terminating at a root. `seen` terminates a
  # cycle, and is a plain list for the reason `rooted?/3` documents below.
  defp renderable?(%{visible: false}, _by_id, _seen), do: false
  defp renderable?(%{parent_id: nil}, _by_id, _seen), do: true

  defp renderable?(%{id: id, parent_id: parent_id}, by_id, seen) do
    if id in seen do
      false
    else
      case Map.get(by_id, parent_id) do
        nil -> false
        parent -> renderable?(parent, by_id, [id | seen])
      end
    end
  end

  @doc """
  `detached/2` over rows the caller already has.

  The builder reads this menu's items to render the tree anyway, and reading
  them a second time to answer a purely in-memory question would be a query per
  reorder, indent, outdent and save.
  """
  @spec detached([MenuItem.t()]) :: [MenuItem.t()]
  def detached(items) when is_list(items) do
    by_id = Map.new(items, &{&1.id, &1})
    Enum.reject(items, &rooted?(&1, by_id, []))
  end

  # Walks up rather than down, so it answers per item without building a tree.
  # `seen` is what makes it terminate: a cycle revisits an id it already passed
  # through, which is exactly the condition being detected.
  #
  # A plain list, not a `MapSet`. Threading one through a recursive call means
  # two construction paths reach the same parameter — `MapSet.new/0` at the top
  # and `MapSet.put/2` below — and OTP 29's dialyzer reads that as an opacity
  # violation, a class OTP 27's weaker opacity checking never flagged (#599).
  # A chain here is `MenuItem.max_depth()` long when the data is sound and
  # terminates on the revisit when it is not, so a linear membership test
  # costs nothing worth a MapSet.
  defp rooted?(%{parent_id: nil}, _by_id, _seen), do: true

  defp rooted?(%{id: id, parent_id: parent_id}, by_id, seen) do
    if id in seen do
      false
    else
      # A parent outside this menu's item set (deleted, or belonging to another
      # menu) is not a root either — nothing renders through it.
      case Map.get(by_id, parent_id) do
        nil -> false
        parent -> rooted?(parent, by_id, [id | seen])
      end
    end
  end

  @doc """
  The resolved tree for an already-loaded `menu`. Takes the same options as
  `resolve/4`.
  """
  @spec tree(Menu.t(), Ash.UUID.t(), keyword()) :: [node_map()]
  def tree(menu, org_id, opts \\ []) do
    include_hidden? = Keyword.get(opts, :include_hidden?, false)

    items =
      MenuItem
      |> Ash.Query.filter(menu_id == ^menu.id)
      |> Ash.Query.sort(position: :asc, label: :asc)
      |> read_items(org_id)

    urls = resolve_urls(items, org_id, opts)

    # Grouped once, not re-filtered per node: `build/3` used to scan the whole
    # item list at every level, which is O(n^2) on a read anonymous traffic can
    # ask for. `group_by` preserves the sorted order within each bucket.
    by_parent =
      items
      |> Enum.filter(&keep?(&1, urls, include_hidden?))
      |> Enum.group_by(& &1.parent_id)

    build(by_parent, nil, urls, Keyword.get(opts, :targets?, false))
  end

  # A menu's items, under the policies with no actor: `MenuItem` is
  # world-readable like the menu. `authorize_with: :error` because both callers
  # decide on the WHOLE set — `detached/2` answers "which items reach no root",
  # and the editor re-parents from it — so a partial read must raise, never
  # quietly drop a subtree.
  defp read_items(query, org_id),
    do: Ash.read!(query, authorize_with: :error, tenant: org_id)

  # An editor-hidden item is out unless the caller asked for hidden ones; a
  # `:content` item with no resolved URL is out because its target isn't
  # published (or is gone). `:url` and `:none` items have nothing to check.
  defp keep?(_item, _urls, true), do: true
  defp keep?(%{visible: false}, _urls, _include), do: false
  defp keep?(%{link_type: :content} = item, urls, _include), do: Map.has_key?(urls, item.id)
  defp keep?(_item, _urls, _include), do: true

  # Fold the surviving flat rows into a tree. An item whose parent was filtered
  # out never appears: `build/3` only descends from parents it kept, so a
  # dropped section takes its links with it rather than promoting them to the
  # top level, which is what an "omit unpublished" rule has to mean visually.
  defp build(by_parent, parent_id, urls, targets?) do
    by_parent
    |> Map.get(parent_id, [])
    |> Enum.map(fn item ->
      %{
        id: item.id,
        label: item.label,
        url: url_for(item, urls),
        link_type: item.link_type,
        open_in_new_tab: item.open_in_new_tab,
        children: build(by_parent, item.id, urls, targets?)
      }
      |> put_target(item, targets?)
    end)
  end

  defp put_target(node, %{link_type: :content} = item, true),
    do: Map.merge(node, %{target_type: item.target_type, target_id: item.target_id})

  defp put_target(node, _item, _targets?), do: node

  defp url_for(%{link_type: :content} = item, urls), do: Map.get(urls, item.id)
  defp url_for(%{link_type: :url, url: url}, _urls), do: url
  defp url_for(_item, _urls), do: nil

  # `%{item_id => path}` for every `:content` item whose target is currently
  # published — one read per distinct content type, not one per item. An
  # unknown type (deleted since the item was authored) simply contributes
  # nothing, so those items drop out with the unpublished ones.
  defp resolve_urls(items, org_id, opts) do
    items
    |> Enum.filter(&(&1.link_type == :content and not is_nil(&1.target_id)))
    |> Enum.group_by(& &1.target_type)
    |> Enum.flat_map(fn {type, group} -> urls_for_type(type, group, org_id, opts) end)
    |> Map.new()
  end

  defp urls_for_type(type, group, org_id, opts) do
    case ContentTypes.get(type, org_id) do
      nil ->
        []

      ct ->
        ids = group |> Enum.map(& &1.target_id) |> Enum.uniq()
        published = published_paths(ct, ids, org_id, opts)

        for item <- group, path = published[item.target_id], do: {item.id, path}
    end
  end

  # The canonical path of each published target: its `path_alias` (#485) when
  # set, else `/<prefix>/<slug>`, with the target's own locale prefixed
  # exactly as `ContentController.moved_permanently/2` and `SitemapController`
  # prefix it (#921) — otherwise a menu resolving a non-default-locale target
  # links to the bare (default-locale-routed) path, which `Plugs.SetLocale`
  # then resolves as the DEFAULT locale rather than the target's own.
  defp published_paths(ct, ids, org_id, opts) do
    audiences = Keyword.get(opts, :audiences, [:public])

    Slugs.storage_resource(ct)
    |> Ash.Query.filter(id in ^ids and state == :published and audience in ^audiences)
    |> Ash.Query.select([:id, :slug, :path_alias, :locale])
    |> scope_dynamic(ct)
    # authorize?: false — a public delivery read of content: the filter above
    # is the boundary (`:published` and the reader's audiences, by id, scoped
    # to the type), and only the columns a link needs are selected. The system
    # actor holds no content read (#1402); anonymous policies would drop the
    # audiences a front end has vouched for.
    |> Ash.read!(authorize?: false, tenant: org_id)
    |> Map.new(&{&1.id, I18n.localized_path(&1.locale, Slugs.public_path_for(ct, &1))})
  end

  # Dynamic types share the `Entry` table, so a bare id read could cross types.
  defp scope_dynamic(query, %{source: :dynamic, definition: definition}),
    do: Ash.Query.filter(query, type_definition_id == ^definition.id)

  defp scope_dynamic(query, _compiled), do: query
end
