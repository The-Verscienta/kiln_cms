defmodule KilnCMSWeb.NewsletterLive do
  @moduledoc """
  Newsletter admin (`/editor/newsletter`) — manage subscriber segments and the
  subscriber list, send a published post to a segment via the built-in MTA, and
  review campaign history. Admin-only (issue #337, Phase 1).
  """
  use KilnCMSWeb, :live_view

  require Ash.Query

  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.Segment
  alias KilnCMS.Newsletter.Subscriber

  # Subscribers shown per page of the list (#3008); "Load more" adds the next.
  @subscriber_page_size 50

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user
    org = socket.assigns.current_org

    {:ok,
     socket
     |> assign(:actor, actor)
     |> assign(:page_title, gettext("Newsletter"))
     |> assign(:segment_form, segment_form(actor, org))
     |> assign(:subscriber_form, subscriber_form(actor, org))
     |> assign(:send_params, %{"post_id" => "", "segment_id" => "", "subject" => ""})
     |> assign(:subscriber_query, "")
     |> load_segments()
     |> load_subscribers()
     |> load_posts()
     |> load_sends()
     |> load_recipients()}
  end

  # --- segments --------------------------------------------------------------

  @impl true
  def handle_event("validate_segment", %{"segment" => params}, socket) when is_map(params) do
    {:noreply,
     assign(socket, :segment_form, AshPhoenix.Form.validate(socket.assigns.segment_form, params))}
  end

  def handle_event("create_segment", %{"segment" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.segment_form, params: params) do
      {:ok, _segment} ->
        {:noreply,
         socket
         |> assign(:segment_form, segment_form(socket.assigns.actor, socket.assigns.current_org))
         |> load_segments()
         |> put_flash(:info, gettext("Segment created."))}

      {:error, form} ->
        {:noreply, assign(socket, :segment_form, form)}
    end
  end

  def handle_event("delete_segment", %{"id" => id}, socket) when is_binary(id) do
    org = socket.assigns.current_org

    socket =
      with {:ok, segment} <- Newsletter.get_segment(id, actor: socket.assigns.actor, tenant: org),
           :ok <- refuse_managed(segment),
           :ok <- Newsletter.destroy_segment(segment, actor: socket.assigns.actor, tenant: org) do
        socket
        |> forget_segment(id)
        |> load_segments()
        |> load_posts()
        |> load_recipients()
        # Its campaigns now read "(deleted segment)" (#3587).
        |> load_sends()
        |> put_flash(:info, gettext("Segment deleted."))
      else
        # The page hides the button for these; a stale page can still send it.
        {:error, :managed} ->
          put_flash(socket, :error, managed_segment_note())

        _ ->
          put_flash(socket, :error, gettext("Couldn't delete that segment."))
      end

    {:noreply, socket}
  end

  # --- subscribers -----------------------------------------------------------

  def handle_event("validate_subscriber", %{"subscriber" => params}, socket)
      when is_map(params) do
    {:noreply,
     assign(
       socket,
       :subscriber_form,
       AshPhoenix.Form.validate(socket.assigns.subscriber_form, params)
     )}
  end

  def handle_event("add_subscriber", %{"subscriber" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.subscriber_form, params: params) do
      {:ok, _subscriber} ->
        {:noreply,
         socket
         |> assign(
           :subscriber_form,
           subscriber_form(socket.assigns.actor, socket.assigns.current_org)
         )
         |> load_subscribers()
         |> load_recipients()
         |> put_flash(:info, gettext("Subscriber added (pending confirmation)."))}

      {:error, form} ->
        {:noreply, assign(socket, :subscriber_form, form)}
    end
  end

  def handle_event("confirm_subscriber", %{"id" => id}, socket) when is_binary(id) do
    org = socket.assigns.current_org

    socket =
      with {:ok, subscriber} <-
             Newsletter.get_subscriber(id, actor: socket.assigns.actor, tenant: org),
           {:ok, _} <-
             Newsletter.confirm_subscriber(subscriber, actor: socket.assigns.actor, tenant: org) do
        socket
        |> load_subscribers()
        |> load_recipients()
        |> put_flash(:info, gettext("Subscriber confirmed."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't confirm that subscriber."))
      end

    {:noreply, socket}
  end

  def handle_event("remove_subscriber", %{"id" => id}, socket) when is_binary(id) do
    org = socket.assigns.current_org

    socket =
      with {:ok, subscriber} <-
             Newsletter.get_subscriber(id, actor: socket.assigns.actor, tenant: org),
           :ok <-
             Newsletter.destroy_subscriber(subscriber, actor: socket.assigns.actor, tenant: org) do
        socket
        |> load_subscribers()
        |> load_recipients()
        |> put_flash(:info, gettext("Subscriber removed."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't remove that subscriber."))
      end

    {:noreply, socket}
  end

  # Search and paging read through `:admin_list` as the signed-in actor, so the
  # policy decides on every event: a refused read shows an empty list.
  def handle_event("search_subscribers", %{"query" => query}, socket) when is_binary(query) do
    {:noreply,
     socket
     |> assign(:subscriber_query, String.trim(query))
     |> load_subscribers()}
  end

  def handle_event("more_subscribers", _params, socket) do
    {:noreply, load_subscriber_page(socket)}
  end

  # --- send ------------------------------------------------------------------

  # Re-checked here, not only in `mount/3` (#1166), and against a **freshly
  # read** actor (#1655).
  #
  # `Newsletter.send_as_newsletter/2` now writes the campaign under the actor's
  # own authorization (`NewsletterSend`'s `OrgAdmin` policy), so the policy is
  # the gate and this check is UX: it keeps a refused click silent instead of
  # flashing a generic failure.
  #
  # The reload is what makes either of them live. Both decide on the struct they
  # are handed, and `current_user` is assigned once at mount, so a **global**
  # admin demoted mid-session would still present `role: :admin` to the tier
  # check *and* to the policy. `SocketReauth.reload_actor/1` re-reads the row
  # (the mechanism the collab and bridge sockets re-authorize with), and a
  # vanished account refuses. The per-org tier was already live on its own
  # (`effective_tier/2` re-reads the `OrgMembership`); the global role was not.
  # An email cannot be unsent, so this is worth one read per click.
  #
  # The tier is the per-org one — the right question, since the post and the
  # segment both resolve off `document.org_id`, and escalating to a platform
  # admin would lock a site's own admin out of their own newsletter.
  # Keeps the chosen segment's recipient check live (#1775): the Send button
  # is disabled while the audience has no confirmed subscriber.
  def handle_event("change_send", %{"send" => params}, socket) when is_map(params) do
    params = Map.take(params, ["post_id", "segment_id", "subject"])

    {:noreply,
     socket
     |> assign(:send_params, Map.merge(socket.assigns.send_params, params))
     |> load_recipients()}
  end

  def handle_event("send", %{"send" => params}, socket) when is_map(params) do
    with {:ok, %{} = actor} <- KilnCMSWeb.SocketReauth.reload_actor(socket.assigns.actor),
         :admin <-
           KilnCMS.Accounts.Scoping.effective_tier(
             actor,
             KilnCMSWeb.Tenant.current_org_id(socket)
           ) do
      do_send(params, assign(socket, :actor, actor))
    else
      _refused -> {:noreply, socket}
    end
  end

  defp do_send(params, socket) do
    post = Enum.find(socket.assigns.posts, &(&1.id == params["post_id"]))
    segment_id = presence(params["segment_id"])
    subject = presence(params["subject"])

    socket =
      if is_nil(post) do
        put_flash(socket, :error, gettext("Choose a published post to send."))
      else
        opts =
          [segment_id: segment_id, actor: socket.assigns.actor]
          |> maybe_put(:subject, subject)

        case Newsletter.send_as_newsletter(post, opts) do
          {:ok, _send} ->
            socket
            |> assign(:send_params, %{"post_id" => "", "segment_id" => "", "subject" => ""})
            |> load_sends()
            |> load_recipients()
            |> put_flash(:info, gettext("Newsletter queued for delivery."))

          {:error, reason} ->
            socket |> load_recipients() |> put_flash(:error, send_error(reason))
        end
      end

    {:noreply, socket}
  end

  defp send_error(:gated),
    do:
      gettext(
        "That post is members-only. It can only be sent to the segment of a membership tier that grants the same audience."
      )

  defp send_error(:no_such_segment), do: gettext("That segment no longer exists.")

  defp send_error(:no_recipients),
    do:
      gettext(
        "Nobody would receive this — the audience has no confirmed subscribers. Add subscribers below and confirm them first."
      )

  defp send_error(:not_published), do: gettext("Only published posts can be sent.")

  defp send_error(:not_fired),
    do: gettext("That post hasn't finished publishing yet — republish it and retry.")

  defp send_error(:already_sent),
    do: gettext("A campaign for this publish revision was already sent.")

  # Ledger/validation failures (e.g. a bad segment) surface as Ash errors —
  # show a generic failure rather than crashing the LiveView.
  defp send_error(_other), do: gettext("The campaign couldn't be recorded — check the details.")

  # --- data ------------------------------------------------------------------

  defp load_segments(socket) do
    assign(
      socket,
      :segments,
      Newsletter.list_segments!(actor: socket.assigns.actor, tenant: socket.assigns.current_org)
    )
  end

  # The list from its first page, for the current search (#3008). Called on
  # mount, on a search, and after every add, confirm or remove.
  defp load_subscribers(socket) do
    socket
    |> assign(:subscribers, [])
    |> assign(:subscribers_more?, false)
    |> load_subscriber_page()
    |> assign(:confirmed_count, confirmed_count(socket))
  end

  # One more page, appended: keyset from the last subscriber shown. A refused
  # or failed read keeps what is shown and offers no more.
  defp load_subscriber_page(socket) do
    %{actor: actor, current_org: org, subscribers: shown, subscriber_query: query} =
      socket.assigns

    page =
      case List.last(shown) do
        nil -> [limit: @subscriber_page_size]
        last -> [limit: @subscriber_page_size, after: last.__metadata__.keyset]
      end

    case Newsletter.search_subscribers(presence(query), actor: actor, tenant: org, page: page) do
      {:ok, %{results: results, more?: more?}} ->
        socket
        |> assign(:subscribers, shown ++ results)
        |> assign(:subscribers_more?, more?)

      {:error, _error} ->
        assign(socket, :subscribers_more?, false)
    end
    |> assign_subscriber_permissions()
  end

  # Which row buttons this actor is offered (#2993). The actions authorize on
  # their own; this only hides a button that would be refused.
  defp assign_subscriber_permissions(%{assigns: %{subscribers: subscribers}} = socket) do
    pending = Enum.find(subscribers, &(&1.status == :pending))

    socket
    |> assign(
      :can_remove_subscribers?,
      allowed?(socket, List.first(subscribers), &Newsletter.can_destroy_subscriber?/3)
    )
    |> assign(
      :can_confirm_subscribers?,
      allowed?(socket, pending, &Newsletter.can_confirm_subscriber?/3)
    )
  end

  # Asked of one row and applied to the whole list: these policies look at the
  # actor and the site, never the row, and each check may re-read the actor's
  # `OrgMembership`. With no row there is no button to show.
  defp allowed?(_socket, nil, _can?), do: false

  defp allowed?(socket, record, can?),
    do: can?.(socket.assigns.actor, record, tenant: socket.assigns.current_org)

  # Counted in the database, not from the list above (#2764): the list is
  # paged, so counting it would show only the confirmed ones among the pages
  # loaded so far. Same actor and site as the list. A failed count shows zero
  # rather than failing the page, as the nav badges do.
  defp confirmed_count(socket) do
    %{actor: actor, current_org: org} = socket.assigns

    Subscriber
    |> Ash.Query.for_read(:confirmed, %{}, actor: actor, tenant: org)
    |> Ash.count(actor: actor, tenant: org)
    |> case do
      {:ok, count} -> count
      {:error, _error} -> 0
    end
  end

  # Whether the audience the send form targets has a confirmed subscriber
  # (#1775). `Newsletter.send_as_newsletter/2` refuses an empty audience on its
  # own; this only disables the button and explains why. A refused or failed
  # read leaves the button enabled, so the server's answer is what the admin
  # sees, not a guess.
  defp load_recipients(socket) do
    segment_id = presence(socket.assigns.send_params["segment_id"])

    recipients? =
      case Newsletter.has_recipients?(
             KilnCMSWeb.Tenant.current_org_id(socket),
             segment_id,
             socket.assigns.actor
           ) do
        {:ok, false} -> false
        _ -> true
      end

    assign(socket, :recipients?, recipients?)
  end

  # Only published, world-readable posts can be newslettered (gated/embargoed
  # content is excluded up front, mirroring the dispatch guard).
  defp load_posts(socket) do
    # Gated posts are listed only when some tier-backed segment could legally
    # receive them (#337 Phase 2) — i.e. a segment whose tier grants exactly that
    # audience. The server-side guard in `Newsletter.ensure_sendable/2` is the
    # real boundary; this only avoids offering a combination that would be
    # refused.
    sendable = sendable_audiences(socket)

    query =
      KilnCMS.CMS.Post
      |> Ash.Query.filter(state == :published and audience in ^sendable)
      |> Ash.Query.sort(published_at: :desc)
      |> Ash.Query.limit(100)

    posts =
      KilnCMS.CMS.list_posts!(
        query: query,
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org
      )

    assign(socket, :posts, posts)
  end

  # `:public` plus every audience a tier-backed segment on this site is entitled
  # to. Configured ones only: a segment may still hold one since removed, which
  # receives nothing gated and is refused as a filter value.
  defp sendable_audiences(socket) do
    tier_audiences =
      socket.assigns.segments
      |> Enum.filter(&(&1.managed_by == :tier))
      |> Enum.map(& &1.audience)
      |> Enum.filter(&KilnCMS.CMS.Audiences.valid?/1)

    Enum.uniq([:public | tier_audiences])
  end

  defp load_sends(socket) do
    assign(
      socket,
      :sends,
      Newsletter.recent_sends!(
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        load: [:segment]
      )
    )
  end

  defp segment_form(actor, org) do
    Segment
    |> AshPhoenix.Form.for_create(:create, actor: actor, tenant: org, as: "segment")
    |> to_form()
  end

  defp subscriber_form(actor, org) do
    Subscriber
    |> AshPhoenix.Form.for_create(:subscribe, actor: actor, tenant: org, as: "subscriber")
    |> to_form()
  end

  # A tier-backed segment is refused by the resource
  # (`Validations.SegmentNotManaged`); naming the reason here only turns that
  # refusal into a message the admin can act on.
  defp refuse_managed(%{managed_by: :tier}), do: {:error, :managed}
  defp refuse_managed(_segment), do: :ok

  defp managed_segment_note,
    do: gettext("This segment follows its membership tier and can't be deleted here.")

  # Removing an opt-out record removes what keeps the address from being
  # mailed again, which is the opposite of what "remove" means for a live
  # subscriber (#3587).
  defp remove_confirm(%{status: :unsubscribed}),
    do:
      gettext(
        "Remove this opt-out record? This address could then be added and mailed again. To keep them from being mailed, leave them unsubscribed."
      )

  defp remove_confirm(_subscriber),
    do:
      gettext(
        "Remove this subscriber? They get no more mail and would have to sign up and confirm again."
      )

  # Who a campaign was for (#3587). The name recorded at send time outlives
  # the segment; a campaign with neither went to every confirmed subscriber.
  defp audience_label(%{segment: %{name: name}}), do: name

  defp audience_label(%{segment_name: name}) when is_binary(name),
    do: gettext("%{name} (deleted segment)", name: name)

  defp audience_label(_send), do: gettext("All")

  # Why a campaign failed, from the stable code the send pipeline stores.
  defp failure_note(%{status: :failed, failure_reason: "segment_deleted"}),
    do: gettext("Not sent: its segment was deleted.")

  defp failure_note(%{status: :failed, failure_reason: "segment_deleted_partway"}),
    do: gettext("Stopped part-way: its segment was deleted.")

  defp failure_note(_send), do: nil

  # The send form must not keep targeting a segment that is gone.
  defp forget_segment(%{assigns: %{send_params: %{"segment_id" => id} = params}} = socket, id),
    do: assign(socket, :send_params, %{params | "segment_id" => ""})

  defp forget_segment(socket, _id), do: socket

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value), do: value

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  # --- render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:newsletter}
    >
      <div class="space-y-10">
        <div>
          <Layouts.console_crumb
            current_user={@current_user}
            current_org={@current_org}
            active={:newsletter}
          />
          <h1 class="mt-1 text-2xl font-semibold">{gettext("Newsletter")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext("Send a published post to your subscribers via the built-in mail server.")}
          </p>
        </div>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Send a newsletter")}</h2>
          <form
            id="newsletter-send-form"
            phx-change="change_send"
            phx-submit="send"
            class="card card-pad space-y-4"
          >
            <label class="block">
              <span class="text-sm font-medium">{gettext("Published post")}</span>
              <select name="send[post_id]" class="field-select mt-1 w-full" required>
                <option value="">{gettext("Choose a post…")}</option>
                <option
                  :for={post <- @posts}
                  value={post.id}
                  selected={@send_params["post_id"] == post.id}
                >
                  {post.title}
                </option>
              </select>
              <span :if={@posts == []} class="mt-1 block text-xs text-base-content/70">
                {gettext("No published, public posts available to send.")}
              </span>
            </label>

            <label class="block">
              <span class="text-sm font-medium">{gettext("Segment")}</span>
              <select name="send[segment_id]" class="field-select mt-1 w-full">
                <option value="">{gettext("All confirmed subscribers")}</option>
                <option
                  :for={segment <- @segments}
                  value={segment.id}
                  selected={@send_params["segment_id"] == segment.id}
                >
                  {segment.name}
                </option>
              </select>
            </label>

            <.input
              type="text"
              name="send[subject]"
              value={@send_params["subject"]}
              label={gettext("Subject (optional — defaults to the post title)")}
            />

            <div class="flex flex-wrap items-center gap-3">
              <.button
                id="newsletter-send-button"
                type="submit"
                variant="primary"
                disabled={!@recipients?}
                aria-describedby={!@recipients? && "newsletter-no-recipients"}
              >
                {gettext("Send newsletter")}
              </.button>
              <p
                :if={!@recipients?}
                id="newsletter-no-recipients"
                class="text-sm text-base-content/70"
              >
                {if @send_params["segment_id"] in [nil, ""],
                  do:
                    gettext(
                      "No confirmed subscribers yet. Add subscribers below and confirm them to send."
                    ),
                  else:
                    gettext(
                      "This segment has no confirmed subscribers. Pick another segment, or add and confirm subscribers first."
                    )}
              </p>
            </div>
          </form>
        </section>

        <section class="grid gap-8 lg:grid-cols-2">
          <div class="space-y-4">
            <h2 class="text-lg font-medium">{gettext("Segments")} ({length(@segments)})</h2>
            <.form
              for={@segment_form}
              id="segment-form"
              phx-change="validate_segment"
              phx-submit="create_segment"
              class="card card-pad space-y-3"
            >
              <.input field={@segment_form[:name]} label={gettext("Name")} />
              <.input field={@segment_form[:slug]} label={gettext("Slug")} />
              <.button type="submit" variant="primary">{gettext("Add segment")}</.button>
            </.form>

            <ul :if={@segments != []} class="card divide-y divide-base-content/10 overflow-hidden">
              <li :for={segment <- @segments} class="flex items-center justify-between p-3">
                <div>
                  <span class="text-sm font-medium">{segment.name}</span>
                  <code class="ml-2 text-xs text-base-content/70">{segment.slug}</code>
                </div>
                <span
                  :if={segment.managed_by == :tier}
                  id={"segment-#{segment.id}-managed"}
                  class="text-xs text-base-content/70"
                  title={managed_segment_note()}
                >
                  <span aria-hidden="true">{gettext("Follows its membership tier")}</span>
                  <span class="sr-only">{managed_segment_note()}</span>
                </span>
                <button
                  :if={segment.managed_by != :tier}
                  type="button"
                  phx-click="delete_segment"
                  phx-value-id={segment.id}
                  data-confirm={
                    gettext(
                      "Delete this segment? Campaigns can no longer target it; its subscribers stay subscribed. A campaign queued to it that hasn't gone out yet won't be sent."
                    )
                  }
                  data-confirm-action={gettext("Delete segment")}
                  data-confirm-danger
                  aria-label={gettext("Delete segment %{name}", name: segment.name)}
                  class="btn btn-sm btn-ghost text-base-content/70 hover:text-error"
                >
                  <.icon name="hero-trash" class="size-4" />
                </button>
              </li>
            </ul>
          </div>

          <div class="space-y-4">
            <h2 class="text-lg font-medium">
              {gettext("Subscribers")} ({@confirmed_count} {gettext("confirmed")})
            </h2>
            <.form
              for={@subscriber_form}
              id="subscriber-form"
              phx-change="validate_subscriber"
              phx-submit="add_subscriber"
              class="card card-pad space-y-3"
            >
              <.input field={@subscriber_form[:email]} type="email" label={gettext("Email")} />
              <.input field={@subscriber_form[:name]} label={gettext("Name (optional)")} />
              <.button type="submit" variant="primary">{gettext("Add subscriber")}</.button>
            </.form>

            <form
              id="subscriber-search"
              phx-change="search_subscribers"
              phx-submit="search_subscribers"
              role="search"
            >
              <.input
                id="subscriber-search-query"
                name="query"
                value={@subscriber_query}
                type="search"
                label={gettext("Search subscribers by email")}
                maxlength={KilnCMS.Limits.identifier()}
                autocomplete="off"
                phx-debounce="300"
              />
            </form>

            <p
              :if={@subscribers == [] and @subscriber_query != ""}
              id="subscribers-no-match"
              class="text-sm text-base-content/70"
            >
              {gettext("No subscribers match “%{query}”.", query: @subscriber_query)}
            </p>

            <ul :if={@subscribers != []} class="card divide-y divide-base-content/10 overflow-hidden">
              <li
                :for={subscriber <- @subscribers}
                class="flex items-center justify-between gap-2 p-3"
              >
                <div class="min-w-0">
                  <code class="truncate text-xs">{subscriber.email}</code>
                  <span class={[
                    "ml-2 rounded px-1.5 py-0.5 text-xs font-medium",
                    subscriber.status == :confirmed && "bg-success/15 text-success",
                    subscriber.status == :pending && "bg-warning/15 text-warning",
                    subscriber.status == :unsubscribed && "bg-base-200 text-base-content/70"
                  ]}>
                    {subscriber.status}
                  </span>
                </div>
                <div class="flex shrink-0 gap-1">
                  <button
                    :if={@can_confirm_subscribers? and subscriber.status == :pending}
                    type="button"
                    phx-click="confirm_subscriber"
                    phx-value-id={subscriber.id}
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Confirm")}
                  </button>
                  <button
                    :if={@can_remove_subscribers?}
                    type="button"
                    phx-click="remove_subscriber"
                    phx-value-id={subscriber.id}
                    data-confirm={remove_confirm(subscriber)}
                    data-confirm-action={gettext("Remove subscriber")}
                    data-confirm-danger
                    aria-label={
                      gettext("Remove subscriber %{email}", email: to_string(subscriber.email))
                    }
                    class="btn btn-sm btn-ghost text-base-content/70 hover:text-error"
                  >
                    <.icon name="hero-trash" class="size-4" />
                  </button>
                </div>
              </li>
            </ul>

            <.button
              :if={@subscribers_more?}
              id="subscribers-more"
              type="button"
              variant="ghost"
              size="sm"
              phx-click="more_subscribers"
            >
              {gettext("Load more")}
            </.button>
          </div>
        </section>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Recent campaigns")}</h2>
          <.empty_state
            :if={@sends == []}
            id="newsletter-sends-empty"
            icon="hero-envelope"
            title={gettext("No campaigns yet.")}
            compact
          >
            {gettext("Sent campaigns and their delivery counts appear here.")}
          </.empty_state>

          <div :if={@sends != []} class="overflow-x-auto">
            <table class="table">
              <thead>
                <tr>
                  <th>{gettext("When")}</th>
                  <th>{gettext("Subject")}</th>
                  <th>{gettext("Segment")}</th>
                  <th>{gettext("Status")}</th>
                  <th>{gettext("Sent")}</th>
                  <th>{gettext("Failed")}</th>
                  <th>{gettext("Skipped")}</th>
                </tr>
              </thead>
              <tbody>
                <tr :for={send <- @sends} id={"newsletter-send-#{send.id}"}>
                  <td class="whitespace-nowrap text-base-content/70">
                    {Calendar.strftime(send.inserted_at, "%Y-%m-%d %H:%M")}
                  </td>
                  <td class="max-w-56 truncate">{send.subject}</td>
                  <td class="text-base-content/70">{audience_label(send)}</td>
                  <td>
                    {send.status}
                    <p
                      :if={failure_note(send)}
                      id={"newsletter-send-#{send.id}-failure"}
                      class="text-xs text-base-content/70"
                    >
                      {failure_note(send)}
                    </p>
                  </td>
                  <td>{send.sent_count}/{send.total_recipients}</td>
                  <td>{send.failed_count}</td>
                  <td id={"newsletter-send-#{send.id}-skipped"}>{send.skipped_count}</td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.console>
    """
  end
end
