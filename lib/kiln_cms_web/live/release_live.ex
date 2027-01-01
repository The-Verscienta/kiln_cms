defmodule KilnCMSWeb.ReleaseLive do
  @moduledoc """
  Content releases (`/editor/releases`, #500): plan a bundle of publishes and
  unpublishes, see what it would do, ship it in one atomic go-live — and undo it.

  Two surfaces on one LiveView:

    * **index** — the release list by state, plus "new release".
    * **show** — one release: its items with the content resolved, a *readiness*
      panel (`KilnCMS.CMS.Releases.readiness/2` — the same classifier go-live
      itself uses, so the panel can never disagree with what happens), the
      shareable preview link, and the ship/rollback controls.

  Editor-gated by the `:editor_routes` live session, but composing and shipping
  are different privileges: an editor creates releases and fills them, while
  scheduling, publishing and rolling back are admin-only, mirroring "editors
  submit for review, admins publish". The resource policies enforce that; this
  view only decides which buttons to draw.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentRelease
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.ReleasePreview
  alias KilnCMS.CMS.Releases
  alias KilnCMS.Types.UnknownAtom

  # State groups the list offers. "Planned" is where the work happens; the other
  # two are history.
  @views %{
    "planned" => [:open, :scheduled, :publishing, :failed],
    "published" => [:published, :rolling_back],
    "closed" => [:rolled_back, :archived]
  }

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:actor, socket.assigns.current_user)
     |> assign(:tier, KilnCMSWeb.LiveUserAuth.effective_tier(socket))
     |> assign(:page_title, gettext("Releases"))
     |> assign(:new, to_form(%{"name" => "", "description" => ""}, as: :release))
     |> assign(:preview_url, nil)
     |> assign(:subscribed_to, nil)}
  end

  # The go-live / rollback worker finished — re-read so the page shows the
  # outcome rather than the claim state it started in.
  @impl true
  def handle_info({:release_finished, id}, %{assigns: %{release: %{id: id}}} = socket) do
    {:noreply, reload(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, params) do
    view = if params["view"] in Map.keys(@views), do: params["view"], else: "planned"

    socket
    |> assign(:view, view)
    |> assign(:page_title, gettext("Releases"))
    |> load_releases()
  end

  defp apply_action(socket, :show, %{"id" => id}) do
    case CMS.get_release(id, actor: socket.assigns.actor, tenant: socket.assigns.current_org) do
      {:ok, release} ->
        socket
        |> assign(:page_title, release.name)
        |> assign(:preview_url, nil)
        |> load_release(release)

      _ ->
        socket
        |> put_flash(:error, gettext("That release no longer exists."))
        |> push_navigate(to: ~p"/editor/releases")
    end
  end

  # --- data ------------------------------------------------------------------

  defp load_releases(socket) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]
    states = Map.fetch!(@views, socket.assigns.view)

    releases =
      states
      |> Enum.flat_map(&CMS.list_releases_by_state!(&1, opts))
      |> Kernel.++(unknown_state_releases(socket.assigns.view, opts))
      |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})

    socket |> assign(:releases, releases) |> assign(:counts, item_counts(releases, opts))
  end

  # A release a newer version of Kiln left in a state this one doesn't know
  # (#3508) is in none of the groups. It may still hold its records, so it is
  # listed with the work in progress rather than nowhere.
  defp unknown_state_releases("planned", opts), do: CMS.list_releases_in_unknown_state!(opts)
  defp unknown_state_releases(_view, _opts), do: []

  # One read for every release on the page, not one per release.
  defp item_counts([], _opts), do: %{}

  defp item_counts(releases, opts) do
    ids = Enum.map(releases, & &1.id)

    counts =
      ids
      |> CMS.list_release_items_for_releases!(opts)
      |> Enum.frequencies_by(& &1.release_id)

    Map.new(ids, &{&1, Map.get(counts, &1, 0)})
  end

  defp load_release(socket, release) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]
    items = CMS.list_release_items_for!(release.id, opts)

    socket
    |> assign(:release, release)
    |> assign(:items, items)
    |> assign(:titles, resolve_titles(items, opts))
    |> assign(:readiness, readiness(release, opts))
    |> assign(:schedule_form, to_form(schedule_params(release), as: :schedule))
    |> assign(:max_items, Releases.max_items())
    |> assign(:pending_count, Enum.count(items, &(&1.status == :pending)))
    |> assign_readiness_counts()
    |> assign_expiring_count()
    |> subscribe_to(release)
  end

  # The readiness verdicts already exist per item; this is the number an editor
  # actually needs before shipping. A release is all-or-nothing, so ONE blocking
  # item is the whole release failing — and on a two-hundred-item release that
  # fact was a single red badge somewhere in a scroll list. Counted here so the
  # ship controls can refuse rather than merely inform.
  defp assign_readiness_counts(socket) do
    verdicts = Map.values(socket.assigns.readiness)

    socket
    |> assign(:blocked_count, Enum.count(verdicts, &match?({:error, _}, &1)))
    |> assign(:skip_count, Enum.count(verdicts, &match?({:skip, _}, &1)))
  end

  # A go-live runs off-request, so without this the page that started it renders
  # "Publishing" and stays there — the re-read after the claim happens
  # microseconds later, long before the worker has done anything. The worker
  # broadcasts when it finishes and the page reloads itself.
  defp subscribe_to(socket, release) do
    if connected?(socket) and socket.assigns[:subscribed_to] != release.id do
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMS.CMS.Releases.topic(release.id))
      assign(socket, :subscribed_to, release.id)
    else
      socket
    end
  end

  # Only pending items have a readiness verdict — everything else already
  # happened. Skipped for a release that isn't going anywhere, so the show page
  # of an archived release doesn't run N content reads for nothing.
  defp readiness(%{state: state} = release, opts) do
    if state in ContentRelease.editable_states() do
      release
      |> Releases.readiness(opts)
      |> Map.new(fn {item, class} -> {item.id, class} end)
    else
      %{}
    end
  end

  # One read per content type rather than one per item: a release of fifty posts
  # would otherwise be fifty queries to draw a table of titles.
  defp resolve_titles(items, opts) do
    items
    |> Enum.group_by(& &1.content_type)
    |> Enum.flat_map(fn {type, rows} -> titles_for_type(type, rows, opts) end)
    |> Map.new()
  end

  defp titles_for_type(type, rows, opts) do
    ids = rows |> Enum.map(& &1.content_id) |> Enum.uniq()

    found =
      type
      |> ContentTypes.list!(
        Keyword.put(opts, :query,
          filter: [id: [in: ids]],
          select: [:id, :title, :state, :unpublish_at, :expiry_action]
        )
      )
      |> Map.new(&{&1.id, &1})

    Enum.map(rows, &{&1.id, found[&1.content_id]})
  rescue
    # The content type was retired since the item was added.
    error ->
      KilnCMSWeb.AccessHold.raise_unreadable(error)
      Enum.map(rows, &{&1.id, nil})
  end

  # A draft this release puts up that already carries a takedown date (#2892).
  # Whoever ships the release approves that date with the page, and the editor
  # is the only other place that shows it, so each such item says so and the
  # ship controls total them.
  defp expiring?(%{status: :pending, action: :publish}, %{state: state, unpublish_at: %DateTime{}})
       when state in [:draft, :in_review],
       do: true

  defp expiring?(_item, _record), do: false

  defp assign_expiring_count(socket) do
    %{items: items, titles: titles} = socket.assigns
    assign(socket, :expiring_count, Enum.count(items, &expiring?(&1, titles[&1.id])))
  end

  defp schedule_params(%{scheduled_at: nil}), do: %{"scheduled_at" => ""}

  defp schedule_params(%{scheduled_at: at}),
    do: %{"scheduled_at" => DateTime.to_iso8601(at)}

  # --- events ----------------------------------------------------------------

  @impl true
  def handle_event("create", %{"release" => params}, socket) when is_map(params) do
    attrs = %{
      name: String.trim(params["name"] || ""),
      description: blank_to_nil(params["description"])
    }

    case CMS.create_release(attrs,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, release} ->
        {:noreply, push_navigate(socket, to: ~p"/editor/releases/#{release.id}")}

      {:error, _error} ->
        {:noreply,
         socket
         |> assign(:new, to_form(params, as: :release))
         |> put_flash(:error, gettext("A release needs a name."))}
    end
  end

  def handle_event("schedule", %{"schedule" => %{"scheduled_at" => value}}, socket)
      when is_binary(value) do
    case parse_datetime(value) do
      {:ok, at} ->
        socket.assigns.release
        |> CMS.schedule_release(%{scheduled_at: at}, act(socket))
        |> respond(socket, gettext("Release scheduled."))

      :error ->
        {:noreply, put_flash(socket, :error, gettext("Enter a valid go-live date and time."))}
    end
  end

  def handle_event("unschedule", _params, socket) do
    socket.assigns.release
    |> CMS.unschedule_release(%{}, act(socket))
    |> respond(socket, gettext("Go-live date removed; the release is manual again."))
  end

  # The button is hidden when the release can't ship, but the guard lives here
  # too — and it re-reads before deciding rather than trusting the assigns it
  # was rendered with. That is the whole point: the case worth guarding is a tab
  # held open while somebody archives one of the release's records, and those
  # assigns still say the release was fine when the page was drawn. Checking
  # them would pass the click straight through to a go-live that aborts on item
  # N for something this page could have known a moment earlier.
  #
  # The cost is one readiness pass per click, against a go-live that is about to
  # run N publishes in a transaction. Worth it.
  def handle_event("publish_now", _params, socket) do
    socket = reload(socket)

    case ship_blocker(socket.assigns.pending_count, socket.assigns.blocked_count) do
      nil ->
        socket.assigns.release
        |> CMS.start_release(%{}, act(socket))
        |> respond(socket, gettext("Publishing the release…"))

      message ->
        {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("roll_back", _params, socket) do
    socket.assigns.release
    |> CMS.start_release_rollback(%{}, act(socket))
    |> respond(socket, gettext("Rolling the release back…"))
  end

  def handle_event("abandon", _params, socket) do
    socket.assigns.release
    |> CMS.abandon_release(%{}, act(socket))
    |> respond(socket, gettext("Claim released; the release can be retried."))
  end

  def handle_event("reopen", _params, socket) do
    socket.assigns.release
    |> CMS.reopen_release(%{}, act(socket))
    |> respond(socket, gettext("Release reopened."))
  end

  def handle_event("archive", _params, socket) do
    socket.assigns.release
    |> CMS.archive_release(%{}, act(socket))
    |> respond(socket, gettext("Release archived."))
  end

  def handle_event("delete", _params, socket) do
    case CMS.destroy_release(socket.assigns.release, act(socket)) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Release deleted."))
         |> push_navigate(to: ~p"/editor/releases")}

      {:error, error} ->
        if Releases.stale?(error),
          do: {:noreply, changed_since_opened(socket)},
          else: {:noreply, put_flash(socket, :error, gettext("That release can't be deleted."))}
    end
  end

  def handle_event("set_item_action", %{"id" => id, "action" => action}, socket)
      when is_binary(id) and action in ~w(publish unpublish) do
    opts = act(socket)

    with {:ok, item} <- CMS.get_release_item(id, opts),
         {:ok, _} <-
           CMS.set_release_item_action(item, %{action: String.to_existing_atom(action)}, opts) do
      {:noreply,
       socket
       |> reload()
       |> put_flash(:info, gettext("Change updated."))}
    else
      {:error, error} ->
        {:noreply, item_refused(socket, error, gettext("Couldn't change that item."))}

      _other ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't change that item."))}
    end
  end

  def handle_event("set_item_action", _params, socket),
    do: {:noreply, put_flash(socket, :error, gettext("Couldn't change that item."))}

  def handle_event("remove_item", %{"id" => id}, socket) when is_binary(id) do
    opts = act(socket)

    with {:ok, item} <- CMS.get_release_item(id, opts),
         {:ok, _} <- CMS.cancel_release_item(item, %{}, opts) do
      {:noreply,
       socket
       |> reload()
       |> put_flash(:info, gettext("Removed from the release."))}
    else
      {:error, error} ->
        {:noreply, item_refused(socket, error, gettext("Couldn't remove that item."))}

      _other ->
        {:noreply, put_flash(socket, :error, gettext("Couldn't remove that item."))}
    end
  end

  # Minted on demand rather than rendered on every page load: the link grants a
  # read of every unpublished document in the release, so it should exist because
  # somebody asked to share it.
  #
  # Deliberately an EDITOR action, unlike this page's publish/schedule/delete
  # controls (#1166). Previewing a release is what the feature is for, and an
  # editor who can open the release can already read every document in it. What
  # the link changes is distribution, not access — "content I can read" becomes
  # "content anyone holding this URL can read", for an hour.
  #
  # So the tier stays, and the read is re-verified instead. `@release` is a
  # struct fetched at mount and `ReleasePreview.sign/1` takes no actor, so this
  # asks the read policy the same question again, now — which catches a forged
  # event and an org grant revoked since mount (`effective_tier/2` re-reads the
  # membership). It does not catch a demoted global admin, whose role is read
  # off the mount-time `current_user`.
  def handle_event("share_preview", _params, socket) do
    case CMS.get_release(socket.assigns.release.id, act(socket)) do
      {:ok, release} ->
        token = ReleasePreview.sign(release)
        {:noreply, assign(socket, :preview_url, url(~p"/preview/release/#{token}"))}

      # Flashed rather than silent, matching `delete`, `remove_item` and
      # `apply_action` above: a button that visibly does nothing reads as a bug.
      _error ->
        {:noreply, put_flash(socket, :error, gettext("That release no longer exists."))}
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp act(socket), do: [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

  defp respond({:ok, release}, socket, message) do
    {:noreply,
     socket
     |> load_release(reload_release(release, socket))
     |> put_flash(:info, message)}
  end

  defp respond({:error, %Ash.Error.Forbidden{}}, socket, _message) do
    {:noreply, put_flash(socket, :error, gettext("Shipping a release needs admin access."))}
  end

  defp respond({:error, error}, socket, _message) do
    if Releases.stale?(error),
      do: {:noreply, changed_since_opened(socket)},
      else: {:noreply, put_flash(socket, :error, gettext("That didn't work — try again."))}
  end

  # An item write refused because the release moved since this page was drawn
  # (#2740: it is checked under a lock on the release row now, so a go-live
  # claimed meanwhile refuses it) is the same story as a stale transition, and
  # gets the same answer. Only a refusal ABOUT the release's state does: a
  # Forbidden, a missing item or any other validation keeps its own message,
  # even when the release happened to move as well.
  defp item_refused(socket, error, message) do
    if Releases.stale?(error) or (release_refusal?(error) and release_moved?(socket)),
      do: changed_since_opened(socket),
      else: put_flash(socket, :error, message)
  end

  # `ReleaseOpenForEdit`'s refusal, which names the `release_id` field.
  defp release_refusal?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.InvalidChanges{fields: [:release_id]}, &1))

  defp release_refusal?(_error), do: false

  defp release_moved?(socket) do
    case CMS.get_release(socket.assigns.release.id, act(socket)) do
      {:ok, fresh} -> fresh.state != socket.assigns.release.state
      _gone -> true
    end
  end

  # Every transition is a compare-and-swap on the row (#2745), so a page held
  # open while the cron, the worker or another admin moved the release is
  # refused rather than allowed to write over them. "Try again" would be the
  # wrong advice — the same click on the same stale page is refused again — so
  # the page re-reads the release and says why it changed under the editor.
  defp changed_since_opened(socket) do
    case CMS.get_release(socket.assigns.release.id, act(socket)) do
      {:ok, fresh} ->
        socket
        |> load_release(fresh)
        |> put_flash(
          :error,
          gettext("This release changed since you opened it. It's been reloaded.")
        )

      _gone ->
        socket
        |> put_flash(:error, gettext("That release no longer exists."))
        |> push_navigate(to: ~p"/editor/releases")
    end
  end

  # The go-live worker runs off-request, so the record we just claimed is
  # already stale by the time the flash renders. Re-read so the page shows the
  # outcome rather than `:publishing` forever.
  defp reload_release(release, socket) do
    case CMS.get_release(release.id, act(socket)) do
      {:ok, fresh} -> fresh
      _ -> release
    end
  end

  defp reload(socket), do: load_release(socket, reload_release(socket.assigns.release, socket))

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  # Only ever reached with a binary: the `"schedule"` head guards the shape now
  # (#764), so the non-binary clause this used to carry was dead code. The
  # `:error` branch below is still live — it is what an unparseable *string*
  # takes, which is a different thing from an unparseable shape.
  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(String.replace(value, " ", "T")) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> :error
    end
  end

  # Labeled UTC (#2764): the schedule form beside these takes local time, so an
  # unlabeled UTC stamp read as the hour the admin had typed.
  defp stamp(nil), do: "—"
  defp stamp(datetime), do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M UTC")

  # Why this release cannot go live *right now*, or nil. Scheduling deliberately
  # does not consult it — see the schedule form's confirm.
  defp ship_blocker(0, _blocked), do: gettext("This release has nothing to publish.")

  defp ship_blocker(_pending, blocked) when blocked > 0 do
    ngettext(
      "One item can't ship as it stands, so the whole release would fail. Fix or remove it first.",
      "%{count} items can't ship as they stand, so the whole release would fail. Fix or remove them first.",
      blocked,
      count: blocked
    )
  end

  defp ship_blocker(_pending, _blocked), do: nil

  defp admin?(tier), do: tier == :admin

  # Mid-flight is never archivable (a worker owns those rows), and once a
  # release has shipped or been scheduled, closing it out is an admin decision —
  # the resource policy enforces the same split. Mirrored here only so an editor
  # isn't offered a button that always errors.
  #
  # Both name the states they offer the button in, so a release in a state a
  # newer version wrote (#3508) gets neither.
  defp archivable?(%{state: state}, :admin),
    do: state in [:open, :scheduled, :failed, :published, :rolled_back]

  defp archivable?(%{state: state, published_at: published_at}, _tier),
    do: is_nil(published_at) and state in [:open, :failed]

  defp deletable?(%{published_at: published_at}, _tier) when not is_nil(published_at), do: false
  defp deletable?(%{state: state}, :admin), do: state in ContentRelease.deletable_states()
  defp deletable?(%{state: state}, _tier), do: state in [:open, :failed, :archived]

  # Archiving a *published* release is the end of its rollback, because there is
  # no transition out of `:archived`. Say that, rather than the generic prompt.
  defp archive_prompt(%{published_at: nil}),
    do: gettext("Archive this release? Its pending items are freed for other releases.")

  defp archive_prompt(_release),
    do: gettext("Archive this published release? It can no longer be rolled back as a group.")

  defp state_variant(:published), do: "success"
  defp state_variant(:scheduled), do: "info"
  defp state_variant(:publishing), do: "info"
  defp state_variant(:rolling_back), do: "warning"
  defp state_variant(:failed), do: "error"
  defp state_variant(_state), do: "neutral"

  defp release_state_label(:open), do: gettext("Open")
  defp release_state_label(:scheduled), do: gettext("Scheduled")
  defp release_state_label(:publishing), do: gettext("Publishing")
  defp release_state_label(:published), do: gettext("Published")
  defp release_state_label(:failed), do: gettext("Failed")
  defp release_state_label(:rolling_back), do: gettext("Rolling back")
  defp release_state_label(:rolled_back), do: gettext("Rolled back")
  defp release_state_label(:archived), do: gettext("Archived")
  defp release_state_label(%UnknownAtom{value: value}), do: value

  defp item_status_label(:pending), do: gettext("Pending")
  defp item_status_label(:applied), do: gettext("Applied")
  defp item_status_label(:skipped), do: gettext("Skipped")
  defp item_status_label(:cancelled), do: gettext("Removed")
  defp item_status_label(:rolled_back), do: gettext("Rolled back")

  defp action_label(:publish), do: gettext("Publish")
  defp action_label(:unpublish), do: gettext("Unpublish")

  defp opposite_action(:publish), do: :unpublish
  defp opposite_action(:unpublish), do: :publish

  # An item is still a plan — and so still editable — only while it is `:pending`
  # AND its release is composing. Both halves matter: a cancelled item sits in a
  # release that is still open, and a pending item sits in a release that is
  # mid-go-live.
  defp editable_item?(item, release),
    do: item.status == :pending and release.state in ContentRelease.editable_states()

  defp view_label("planned"), do: gettext("Planned")
  defp view_label("published"), do: gettext("Published")
  defp view_label("closed"), do: gettext("Closed")

  # Said per item and per record, because "already in that state" read as a
  # bug on a live page someone had just edited (#1815): a publish of a live
  # record either ships its saved changes or has nothing to ship, and the note
  # says which.
  defp readiness_note(_item, _record, nil), do: nil

  defp readiness_note(%{action: :publish}, %{state: :published}, :apply),
    do: {"info", gettext("Live — publishes the saved changes")}

  defp readiness_note(_item, _record, :apply), do: nil

  defp readiness_note(%{action: :publish}, _record, {:skip, :already_in_state}),
    do: {"outline", gettext("Live, no unpublished changes — nothing to publish")}

  defp readiness_note(_item, _record, {:skip, :already_in_state}),
    do: {"outline", gettext("Already unpublished — will be skipped")}

  defp readiness_note(_item, _record, {:error, reason}) do
    if reason == Releases.live_changed(),
      do: {"error", gettext("Live page changed since the draft — review before releasing")},
      else: {"error", reason}
  end

  # --- render ----------------------------------------------------------------

  @impl true
  def render(%{live_action: :index} = assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:releases}
    >
      <.header>
        {gettext("Releases")}
        <:subtitle>
          {gettext(
            "Bundle a campaign's publishes and unpublishes and ship them as one coordinated change. A release goes live all at once, or not at all."
          )}
        </:subtitle>
      </.header>

      <div class="card card-pad mt-6">
        <h2 class="text-sm font-medium">{gettext("New release")}</h2>
        <.form
          for={@new}
          id="new-release-form"
          phx-submit="create"
          class="mt-3 grid gap-3 sm:grid-cols-3"
        >
          <.input
            field={@new[:name]}
            label={gettext("Name")}
            placeholder={gettext("Spring campaign")}
          />
          <div class="sm:col-span-2">
            <.input field={@new[:description]} label={gettext("Notes (optional)")} />
          </div>
          <div class="sm:col-span-3">
            <.button variant="primary" size="sm">{gettext("Create release")}</.button>
            <span class="ml-2 text-xs text-base-content/70">
              {gettext("Add content to it from the content list.")}
            </span>
          </div>
        </.form>
      </div>

      <div class="mt-6 flex gap-2" role="tablist">
        <.link
          :for={view <- ~w(planned published closed)}
          patch={~p"/editor/releases?view=#{view}"}
          role="tab"
          aria-selected={to_string(view == @view)}
          class={["btn btn-sm", if(view == @view, do: "btn-primary", else: "btn-default")]}
        >
          {view_label(view)}
        </.link>
      </div>

      <.empty_state
        :if={@releases == []}
        icon="hero-rocket-launch"
        title={gettext("No releases here")}
      >
        {gettext("Create one above, then add content to it from the content list.")}
      </.empty_state>

      <div :if={@releases != []} class="mt-4 overflow-x-auto">
        <table class="table">
          <thead>
            <tr>
              <th>{gettext("Release")}</th>
              <th>{gettext("State")}</th>
              <th>{gettext("Items")}</th>
              <th>{gettext("Go-live")}</th>
              <th>{gettext("Published")}</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={release <- @releases}>
              <td>
                <.link navigate={~p"/editor/releases/#{release.id}"} class="link font-medium">
                  {release.name}
                </.link>
                <p :if={release.description} class="text-xs text-base-content/70">
                  {release.description}
                </p>
              </td>
              <td>
                <.badge variant={state_variant(release.state)}>
                  {release_state_label(release.state)}
                </.badge>
              </td>
              <td class="text-sm">{Map.get(@counts, release.id, 0)}</td>
              <td class="text-xs text-base-content/70">{stamp(release.scheduled_at)}</td>
              <td class="text-xs text-base-content/70">{stamp(release.published_at)}</td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.console>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:releases}
    >
      <.link navigate={~p"/editor/releases"} class="link text-sm">
        {gettext("← All releases")}
      </.link>

      <.header>
        <span class="flex items-center gap-3">
          {@release.name}
          <.badge variant={state_variant(@release.state)}>
            {release_state_label(@release.state)}
          </.badge>
        </span>
        <:subtitle>{@release.description}</:subtitle>
      </.header>

      <div
        :if={@release.state == :failed}
        class="mt-4 rounded-lg border border-error/30 bg-error/5 p-4 text-sm"
      >
        <p class="font-medium">{gettext("This release did not ship. Nothing went live.")}</p>
        <.failure_detail release={@release} items={@items} titles={@titles} />
      </div>

      <%!-- A rollback that failed puts the release back to published, so
            without this the page looks as if nobody had pressed the button. --%>
      <div
        :if={@release.state == :published and @release.failure_reason}
        id="release-rollback-failed"
        class="mt-4 rounded-lg border border-error/30 bg-error/5 p-4 text-sm"
      >
        <p class="font-medium">
          {gettext("The last rollback did not go through. It changed nothing.")}
        </p>
        <.failure_detail release={@release} items={@items} titles={@titles} />
      </div>

      <div class="mt-6 grid gap-6 lg:grid-cols-3">
        <div class="lg:col-span-2">
          <div class="flex flex-wrap items-baseline justify-between gap-2">
            <h2 class="text-sm font-medium">{gettext("Contents")}</h2>
            <span :if={@pending_count > 0} class="text-xs text-base-content/70">
              {gettext("%{count} of %{cap} slots used", count: @pending_count, cap: @max_items)}
            </span>
          </div>
          <%!-- Warn before the cap rather than only refusing at it: an editor
                filling a launch by bulk selection should find out with room to
                split the release, not on the add that fails (#837). --%>
          <p
            :if={@pending_count >= @max_items}
            class="mt-2 rounded border border-warning/40 bg-warning/10 p-2 text-xs"
          >
            {gettext(
              "This release is full. Ship it or move some items to another release before adding more."
            )}
          </p>
          <p
            :if={@pending_count < @max_items and @pending_count >= div(@max_items * 4, 5)}
            class="mt-2 rounded border border-warning/30 bg-warning/5 p-2 text-xs"
          >
            {gettext("This release is nearly full (%{count} of %{cap}).",
              count: @pending_count,
              cap: @max_items
            )}
          </p>

          <.empty_state
            :if={@items == []}
            icon="hero-inbox"
            title={gettext("Nothing in this release")}
          >
            {gettext("Select content in the content list and use “Add to release”.")}
          </.empty_state>

          <div :if={@items != []} class="mt-3 overflow-x-auto">
            <table class="table">
              <thead>
                <tr>
                  <th>{gettext("Content")}</th>
                  <th>{gettext("Change")}</th>
                  <th>{gettext("Status")}</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={item <- @items}>
                  <td>
                    <%= if record = @titles[item.id] do %>
                      <.link
                        navigate={~p"/editor/content/#{item.content_type}/#{item.content_id}"}
                        class="link"
                      >
                        {record.title}
                      </.link>
                      <span class="ml-1 text-xs text-base-content/70">{item.content_type}</span>
                    <% else %>
                      <span class="text-base-content/70">{gettext("Content no longer exists")}</span>
                    <% end %>
                    <p
                      :if={note = readiness_note(item, @titles[item.id], @readiness[item.id])}
                      class="mt-1"
                    >
                      <.badge variant={elem(note, 0)}>{elem(note, 1)}</.badge>
                    </p>
                    <p
                      :if={expiring?(item, @titles[item.id])}
                      id={"release-item-expiry-#{item.id}"}
                      class="mt-1 flex items-center gap-1 text-xs text-base-content/70"
                      title={gettext("Scheduled to unpublish once published")}
                    >
                      <.icon name="hero-clock" class="size-3.5" />
                      <span>{expiry_verb(@titles[item.id].expiry_action)}</span>
                      <time
                        id={"release-item-expiry-time-#{item.id}"}
                        phx-hook="LocalTime"
                        datetime={DateTime.to_iso8601(@titles[item.id].unpublish_at)}
                      >{stamp(@titles[item.id].unpublish_at)}</time>
                    </p>
                  </td>
                  <td class="text-sm">
                    <%= if editable_item?(item, @release) do %>
                      <button
                        type="button"
                        phx-click="set_item_action"
                        phx-value-id={item.id}
                        phx-value-action={opposite_action(item.action)}
                        title={
                          gettext("Switch to %{action}",
                            action: action_label(opposite_action(item.action))
                          )
                        }
                        class="btn btn-sm btn-ghost gap-1 font-normal"
                      >
                        {action_label(item.action)}
                        <.icon name="hero-arrows-right-left" class="size-3 opacity-50" />
                      </button>
                    <% else %>
                      {action_label(item.action)}
                    <% end %>
                  </td>
                  <td>
                    <span class="text-xs text-base-content/70">{item_status_label(item.status)}</span>
                  </td>
                  <td class="text-right">
                    <button
                      :if={editable_item?(item, @release)}
                      type="button"
                      phx-click="remove_item"
                      data-confirm={gettext("Remove this item from the release?")}
                      data-confirm-action={gettext("Remove item")}
                      data-confirm-danger
                      phx-value-id={item.id}
                      aria-label={gettext("Remove from release")}
                      class="btn btn-sm btn-ghost text-base-content/70 hover:text-error"
                    >
                      <.icon name="hero-x-mark" class="size-4" />
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>

        <aside class="space-y-4">
          <div class="card card-pad">
            <h2 class="text-sm font-medium">{gettext("Go-live")}</h2>

            <dl class="mt-2 space-y-1 text-xs text-base-content/70">
              <div class="flex justify-between gap-2">
                <dt>{gettext("Scheduled")}</dt>
                <dd>{stamp(@release.scheduled_at)}</dd>
              </div>
              <div class="flex justify-between gap-2">
                <dt>{gettext("Published")}</dt>
                <dd>{stamp(@release.published_at)}</dd>
              </div>
              <div :if={@release.rolled_back_at} class="flex justify-between gap-2">
                <dt>{gettext("Rolled back")}</dt>
                <dd>{stamp(@release.rolled_back_at)}</dd>
              </div>
            </dl>

            <p :if={not admin?(@tier)} class="mt-3 text-xs text-base-content/70">
              {gettext("Scheduling and publishing a release need admin access.")}
            </p>

            <%!-- `:schedule` and `:start` transition from :open/:scheduled ONLY. Drawing
                  them on a :failed release offered two buttons that could only ever
                  produce "that didn't work", instead of pointing at Reopen — which
                  is the actual first step. --%>
            <div
              :if={admin?(@tier) and @release.state in [:open, :scheduled]}
              class="mt-3 space-y-3"
            >
              <%!-- Scheduling deliberately WARNS where Publish now refuses. A
                    readiness verdict is about right now; the whole point of a
                    go-live date is that the blocking record gets fixed before it
                    arrives. Refusing here would forbid the normal way of
                    working — but scheduling over a known blocker silently is how
                    you get a 09:00 launch that was never going to ship. --%>
              <.form
                for={@schedule_form}
                id="schedule-form"
                phx-submit="schedule"
              >
                <div id="release-scheduled-at" phx-hook="UtcDatetimeInput" phx-update="ignore">
                  <label for="release-scheduled-at-local" class="field-label">
                    {gettext("Go live at")}
                  </label>
                  <input
                    type="datetime-local"
                    id="release-scheduled-at-local"
                    data-local-input
                    class="field-input"
                  />
                  <input
                    type="hidden"
                    name="schedule[scheduled_at]"
                    value={@schedule_form[:scheduled_at].value}
                    data-utc-input
                  />
                  <p class="mt-1 text-xs text-base-content/70">
                    {gettext("Shown in your local timezone; stored as UTC.")}
                  </p>
                </div>
                <%!-- The confirm sits on the submit button, not the form:
                      phoenix_html asks on a click anywhere inside an element
                      that carries it, the date input included. --%>
                <.button
                  size="sm"
                  class="mt-2"
                  data-confirm={
                    @blocked_count > 0 &&
                      ngettext(
                        "1 item can't ship as it stands. Schedule anyway? Unless it is fixed first, the release will fail and nothing will go live.",
                        "%{count} items can't ship as they stand. Schedule anyway? Unless they are fixed first, the release will fail and nothing will go live.",
                        @blocked_count,
                        count: @blocked_count
                      )
                  }
                  data-confirm-action={gettext("Schedule anyway")}
                  data-confirm-danger
                >
                  {gettext("Schedule")}
                </.button>
              </.form>

              <button
                :if={@release.scheduled_at}
                type="button"
                phx-click="unschedule"
                class="btn btn-sm btn-default w-full"
              >
                {gettext("Remove schedule")}
              </button>

              <%!-- The readiness verdicts, totalled. One blocked item means the
                    ENTIRE release fails, so this is not a nicety: without it the
                    only warning was a per-item badge somewhere in a scroll list,
                    and the way you found out was a failed go-live. --%>
              <p :if={@expiring_count > 0} id="release-expiring" class="text-xs">
                {ngettext(
                  "1 draft in this release has a scheduled unpublish date, shown in the item list.",
                  "%{count} drafts in this release have a scheduled unpublish date, shown in the item list.",
                  @expiring_count
                )}
              </p>
              <p :if={@blocked_count > 0} class="text-xs text-error">
                {ngettext(
                  "1 item can't ship as it stands. A release is all-or-nothing, so nothing would go live.",
                  "%{count} items can't ship as they stand. A release is all-or-nothing, so nothing would go live.",
                  @blocked_count,
                  count: @blocked_count
                )}
              </p>
              <p :if={@blocked_count == 0 and @skip_count > 0} class="text-xs text-base-content/70">
                {ngettext(
                  "1 item is already in its target state and will be skipped.",
                  "%{count} items are already in their target state and will be skipped.",
                  @skip_count,
                  count: @skip_count
                )}
              </p>

              <button
                :if={is_nil(ship_blocker(@pending_count, @blocked_count))}
                type="button"
                phx-click="publish_now"
                data-confirm={
                  gettext(
                    "Publish this release now? Every item goes live together — or, if any one fails, none of them do."
                  )
                }
                data-confirm-action={gettext("Publish now")}
                class="btn btn-sm btn-primary w-full"
              >
                {gettext("Publish now")}
              </button>
              <p
                :if={blocker = ship_blocker(@pending_count, @blocked_count)}
                class="text-xs text-base-content/70"
              >
                {blocker}
              </p>
            </div>

            <button
              :if={admin?(@tier) and @release.state == :published}
              type="button"
              phx-click="roll_back"
              data-confirm={
                gettext(
                  "Roll this release back? Every item it changed returns to the state it was in before."
                )
              }
              data-confirm-action={gettext("Roll back")}
              data-confirm-danger
              class="btn btn-sm btn-default mt-3 w-full"
            >
              {gettext("Roll back")}
            </button>

            <button
              :if={@release.state == :failed}
              type="button"
              phx-click="reopen"
              class="btn btn-sm btn-primary mt-3 w-full"
            >
              {gettext("Reopen for editing")}
            </button>
            <p :if={@release.state == :failed} class="mt-1 text-xs text-base-content/70">
              {gettext("Fix the item above, then reopen to schedule or publish again.")}
            </p>

            <%!-- The way out of a claim whose worker died. Nothing else can move
                  a release off :publishing / :rolling_back, and while it sits there
                  its items keep reserving their content against every other release. --%>
            <button
              :if={admin?(@tier) and @release.state in [:publishing, :rolling_back]}
              type="button"
              phx-click="abandon"
              data-confirm={
                gettext(
                  "Only do this if the release is stuck — no publish is still running. It releases the claim so the release can be retried."
                )
              }
              data-confirm-action={gettext("Release claim")}
              data-confirm-danger
              class="btn btn-sm btn-default mt-3 w-full"
            >
              {gettext("Release a stuck claim")}
            </button>
          </div>

          <div class="card card-pad">
            <h2 class="text-sm font-medium">{gettext("Preview")}</h2>
            <p class="mt-1 text-xs text-base-content/70">
              {gettext("A shareable link showing the site as this release would leave it.")}
            </p>
            <button type="button" phx-click="share_preview" class="btn btn-sm btn-default mt-2">
              {gettext("Create preview link")}
            </button>
            <p :if={@preview_url} class="mt-2 break-all rounded bg-base-200 p-2 font-mono text-xs">
              {@preview_url}
            </p>
            <p :if={@preview_url} class="mt-1 text-xs text-base-content/70">
              {gettext("Valid for one hour.")}
            </p>
          </div>

          <div class="card card-pad">
            <h2 class="text-sm font-medium">{gettext("Close out")}</h2>
            <%!-- Archiving is one-way — there is no transition out of :archived —
                  so archiving a published release permanently ends its group
                  rollback. That is an admin's call, and the confirm says so. --%>
            <button
              :if={archivable?(@release, @tier)}
              type="button"
              phx-click="archive"
              data-confirm={archive_prompt(@release)}
              data-confirm-action={gettext("Archive")}
              class="btn btn-sm btn-default mt-2 w-full"
            >
              {gettext("Archive")}
            </button>
            <button
              :if={deletable?(@release, @tier)}
              type="button"
              phx-click="delete"
              data-confirm={gettext("Delete this release? Its item list goes with it.")}
              data-confirm-action={gettext("Delete release")}
              data-confirm-danger
              class="btn btn-sm btn-ghost mt-2 w-full text-error"
            >
              {gettext("Delete")}
            </button>
          </div>
        </aside>
      </div>
    </Layouts.console>
    """
  end

  # Why a go-live or a rollback stopped, after the document it stopped at: the
  # reason is written about the item and does not name it.
  defp failure_detail(assigns) do
    ~H"""
    <p class="mt-1 text-base-content/70">
      <span :if={name = failed_item_name(@release, @items, @titles)} class="font-medium">{name}:</span>
      {@release.failure_reason}
    </p>
    """
  end

  # The type and id when the record can't be loaded, or `nil` when the failure
  # was not about one item.
  defp failed_item_name(%{failed_item_id: nil}, _items, _titles), do: nil

  defp failed_item_name(%{failed_item_id: id}, items, titles) do
    case {titles[id], Enum.find(items, &(&1.id == id))} do
      {%{title: title}, _item} -> title
      {_none, %{content_type: type, content_id: content_id}} -> "#{type} #{content_id}"
      _gone -> nil
    end
  end
end
