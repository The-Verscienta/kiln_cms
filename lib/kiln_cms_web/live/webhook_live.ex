defmodule KilnCMSWeb.WebhookLive do
  @moduledoc """
  Webhooks (`/editor/webhooks`) — register outbound endpoints and choose which
  events each one receives. Admin-only, mirroring the `WebhookEndpoint` policy.

  Each endpoint's signing secret is masked in the list (`•••• ` and its last
  four characters, or dots alone for a secret under 16 characters) and is not
  sent to the browser until an admin reveals it (#2140). Reveal re-reads the
  endpoint with the admin as actor and the site as tenant, so a forged id from
  another site reveals nothing. A revealed secret gets a Copy button; Hide
  masks it again. Revealed state lasts for this LiveView session only. A newly
  added endpoint's secret starts revealed, so it can be copied into the
  receiver straight away. Rotate secret (#2347) replaces it and reveals the
  new one the same way, with a hint under it that deliveries already use the
  new secret (#2384). Hiding the secret drops the hint.

  A new endpoint starts with `WebhookEndpoint.default_events/1` ticked, which
  leaves out the events that carry unpublished content; those are marked in
  the list, and an endpoint subscribed to any of them says so on its row
  (#1776).

  ## URLs and formats (#2245)

  A URL is shown masked everywhere on the page
  (`KilnCMS.Webhooks.display_url/1`): an incoming webhook's URL carries its
  own token. Reveal URL re-reads the endpoint as this admin on this site, like
  Reveal for the secret, and shows the full URL for this LiveView session.
  The edit form is not pre-filled with the URL: its input shows only what was
  typed into it, under "Current URL" masked, and a blank field keeps the URL
  as it is.

  The format is chosen when an endpoint is added and shown read-only after.
  Choosing Slack limits the picker to the security events and ticks them all.
  A Slack row wears a badge and shows no signing secret or Rotate secret:
  Slack checks no signature, so the URL is the credential.

  ## Names in button labels (#2331, #3788)

  Every button on a row names its endpoint by the masked URL. Endpoints whose
  URLs mask to the same text also show, and are named with, the start of their
  id. A Redeliver button names the event, the endpoint and the time.

  ## Page checks (#3951)

  Each Kiln-format endpoint lists the page addresses approved for read-back
  checks (`KilnCMSWeb.WebhookLive.ReadbackTargets`), one per content type.
  Saving one is the approval, so each event re-reads its endpoint or target as
  this admin on this site, and the resource's policy has the last word.
  """
  use KilnCMSWeb, :live_view

  import KilnCMSWeb.WebhookLive.ReadbackTargets,
    only: [readback_targets: 1, focus_after_removal: 1]

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Webhooks

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user

    {:ok,
     socket
     |> assign(:actor, actor)
     |> assign(:page_title, gettext("Webhooks"))
     |> assign(:available_events, WebhookEndpoint.events(socket.assigns.current_org.id))
     |> assign(:default_events, WebhookEndpoint.default_events(socket.assigns.current_org))
     |> assign(:edit, nil)
     |> assign(:readback_edit, nil)
     |> assign(:readback_openings, 0)
     |> assign(:readback_removed, nil)
     |> assign(:content_types, CMS.ContentTypes.options(socket.assigns.current_org))
     |> assign(:revealed, MapSet.new())
     |> assign(:rotated, MapSet.new())
     |> assign(:revealed_urls, MapSet.new())
     |> assign(:redeliver_since, %{})
     |> assign(
       :can_redeliver_failed,
       # The policy is a check on the actor alone; the arguments only fill
       # the action's shape.
       CMS.can_redeliver_failed_webhook_deliveries?(
         actor,
         Ecto.UUID.generate(),
         DateTime.utc_now(),
         tenant: socket.assigns.current_org
       )
     )
     |> assign(:form, create_form(socket))
     |> load_endpoints()
     |> mark_health_notices_read()
     |> load_deliveries()}
  end

  # --- create ----------------------------------------------------------------

  @impl true
  def handle_event("validate", %{"webhook" => params}, socket) when is_map(params) do
    form = socket.assigns.form
    params = params |> normalize() |> preset_on_format_change(form, socket.assigns)
    {:noreply, assign(socket, :form, AshPhoenix.Form.validate(form, params))}
  end

  def handle_event("create", %{"webhook" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.form, params: normalize(params)) do
      {:ok, endpoint} ->
        socket =
          socket
          |> assign(:form, create_form(socket))
          |> load_endpoints()

        {:noreply, created(socket, endpoint)}

      {:error, form} ->
        {:noreply, assign(socket, :form, form)}
    end
  end

  # --- bulk event selection (#1776) ----------------------------------------------

  # "Select all", "Clear", "Reset to defaults" and the per-group toggle, for the
  # new-endpoint form (`target=new`) or the one being edited (`target=edit`).
  # Runs through `validate` like a checkbox click, so the URL typed so far is
  # kept.
  def handle_event("select_events", %{"target" => target, "op" => op} = params, socket)
      when target in ["new", "edit"] and is_binary(op) do
    case target_form(socket, target) do
      nil ->
        {:noreply, socket}

      form ->
        events = form_bulk_select(form, op, params["group"], socket.assigns)

        form_params = form.source |> AshPhoenix.Form.params() |> Map.put("events", events)
        {:noreply, put_target_form(socket, target, AshPhoenix.Form.validate(form, form_params))}
    end
  end

  # --- inline edit -----------------------------------------------------------

  # The id comes from a row rendered earlier: another admin may have deleted
  # it since (#2764). Refresh the list rather than crash on the stale row.
  def handle_event("edit", %{"id" => id}, socket) when is_binary(id) do
    %{actor: actor, current_org: org} = socket.assigns

    socket =
      case CMS.get_webhook_endpoint(id, actor: actor, tenant: org) do
        {:ok, endpoint} ->
          assign(socket, :edit, %{id: id, form: edit_form(endpoint, socket)})

        {:error, _error} ->
          socket
          |> assign(:edit, nil)
          |> load_endpoints()
          |> put_flash(:error, gettext("That webhook no longer exists."))
      end

    {:noreply, socket}
  end

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, :edit, nil)}

  def handle_event("validate_edit", %{"webhook" => params}, socket) when is_map(params) do
    edit = %{
      socket.assigns.edit
      | form: AshPhoenix.Form.validate(socket.assigns.edit.form, normalize_edit(params))
    }

    {:noreply, assign(socket, :edit, edit)}
  end

  def handle_event("save_edit", %{"webhook" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.edit.form, params: normalize_edit(params)) do
      {:ok, _endpoint} ->
        {:noreply,
         socket |> assign(:edit, nil) |> load_endpoints() |> put_flash(:info, gettext("Saved."))}

      {:error, form} ->
        {:noreply, assign(socket, :edit, %{socket.assigns.edit | form: form})}
    end
  end

  # --- signing secret (#2140) ----------------------------------------------------

  # The id comes from the client, so re-read the endpoint as this admin on this
  # site before revealing: an id from another site, or one already deleted,
  # reveals nothing.
  def handle_event("reveal_secret", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor

    socket =
      with {:ok, endpoint} <-
             CMS.get_webhook_endpoint(id, actor: actor, tenant: socket.assigns.current_org),
           secret when is_binary(secret) <- WebhookEndpoint.secret(endpoint) do
        update(socket, :revealed, &MapSet.put(&1, endpoint.id))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't reveal that signing secret."))
      end

    {:noreply, socket}
  end

  # Replace the signing secret (#2347). The old one stops working at once. The
  # id comes from the client, so the endpoint is re-read inside this site
  # first: the tenant is what stops another site's id from being rotated.
  def handle_event("rotate_secret", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket =
      with {:ok, endpoint} <- CMS.get_webhook_endpoint(id, actor: actor, tenant: org),
           {:ok, rotated} <-
             CMS.rotate_webhook_secret(endpoint,
               actor: actor,
               tenant: org,
               context: socket.assigns.security_context
             ) do
        socket
        |> load_endpoints()
        |> update(:revealed, &MapSet.put(&1, rotated.id))
        |> update(:rotated, &MapSet.put(&1, rotated.id))
        |> put_flash(
          :info,
          gettext(
            "Signing secret replaced. Copy the new secret into your receiver; the old one no longer works."
          )
        )
      else
        _ -> put_flash(socket, :error, gettext("Couldn't rotate that signing secret."))
      end

    {:noreply, socket}
  end

  # --- URL (#2245) ---------------------------------------------------------------

  # Like `reveal_secret`: the id comes from the client, so the endpoint is
  # re-read as this admin on this site first. A non-admin, an admin demoted
  # since the page mounted, or another site's id reveals nothing.
  def handle_event("reveal_url", %{"id" => id}, socket) when is_binary(id) do
    socket =
      case CMS.get_webhook_endpoint(id,
             actor: socket.assigns.actor,
             tenant: socket.assigns.current_org
           ) do
        {:ok, endpoint} -> update(socket, :revealed_urls, &MapSet.put(&1, endpoint.id))
        _ -> put_flash(socket, :error, gettext("Couldn't reveal that URL."))
      end

    {:noreply, socket}
  end

  def handle_event("hide_url", %{"id" => id}, socket) when is_binary(id),
    do: {:noreply, update(socket, :revealed_urls, &MapSet.delete(&1, id))}

  def handle_event("hide_secret", %{"id" => id}, socket) when is_binary(id) do
    {:noreply,
     socket
     |> update(:revealed, &MapSet.delete(&1, id))
     |> update(:rotated, &MapSet.delete(&1, id))}
  end

  # Pushed by the `Clipboard` hook on a revealed secret's Copy button.
  def handle_event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, gettext("Signing secret copied."))}

  # --- quick actions ---------------------------------------------------------

  def handle_event("toggle_active", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket =
      with {:ok, endpoint} <- CMS.get_webhook_endpoint(id, actor: actor, tenant: org),
           {:ok, _} <-
             CMS.update_webhook_endpoint(endpoint, %{active: !endpoint.active},
               actor: actor,
               tenant: org,
               context: socket.assigns.security_context
             ) do
        load_endpoints(socket)
      else
        _ -> put_flash(socket, :error, gettext("Couldn't update that webhook."))
      end

    {:noreply, socket}
  end

  # Send a test "ping" delivery to one endpoint (works while disabled too, so
  # a receiver can be verified before enabling).
  def handle_event("ping", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor

    socket =
      case CMS.get_webhook_endpoint(id, actor: actor, tenant: socket.assigns.current_org) do
        {:ok, endpoint} ->
          Webhooks.ping(endpoint)

          socket
          |> load_deliveries()
          |> put_flash(:info, gettext("Test ping queued — see deliveries below."))

        _ ->
          put_flash(socket, :error, gettext("Couldn't ping that webhook."))
      end

    {:noreply, socket}
  end

  # Send an endpoint's failed deliveries again, after an auto-disable
  # (#2584). Admin-only; the action decides which rows and how many
  # (`KilnCMS.Webhooks.Redelivery`).
  def handle_event("redeliver_failed", params, socket) when is_map(params) do
    endpoint_id = KilnCMSWeb.Params.string(params, "endpoint_id", "")
    value = KilnCMSWeb.Params.string(params, "since", "")
    endpoint = Enum.find(socket.assigns.endpoints, &(&1.id == endpoint_id))
    since = parse_since(value)
    socket = update(socket, :redeliver_since, &Map.put(&1, endpoint_id, value))

    socket =
      cond do
        is_nil(endpoint) ->
          put_flash(socket, :error, gettext("Couldn't redeliver that webhook."))

        not endpoint.active ->
          put_flash(
            socket,
            :error,
            gettext("Enable this endpoint first: deliveries to a disabled endpoint aren't sent.")
          )

        is_nil(since) ->
          put_flash(socket, :error, gettext("Enter the date and time to redeliver from."))

        true ->
          redeliver_failed(socket, endpoint, since)
      end

    {:noreply, socket}
  end

  # Replay a delivery as a fresh ledger row.
  def handle_event("redeliver", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor

    socket =
      case CMS.get_webhook_delivery(id, actor: actor, tenant: socket.assigns.current_org) do
        {:ok, delivery} ->
          case Webhooks.redeliver(delivery) do
            # The page is stale: the endpoint was deleted after it rendered
            # (#2330). Reload so the row loses its button.
            {:error, :endpoint_deleted} ->
              socket
              |> load_deliveries()
              |> put_flash(
                :error,
                gettext("That delivery's endpoint was deleted, so it can't be redelivered.")
              )

            # Stale the other way: a newer release set a status this one doesn't
            # know (#3508), so the reloaded row has no button either.
            {:error, :unknown_status} ->
              socket
              |> load_deliveries()
              |> put_flash(:error, gettext("Couldn't redeliver that webhook."))

            _queued ->
              # So "Redeliver failed since" does not send it again (#2584).
              CMS.mark_webhook_delivery_redelivered(delivery,
                actor: actor,
                tenant: socket.assigns.current_org
              )

              socket |> load_deliveries() |> put_flash(:info, gettext("Redelivery queued."))
          end

        _ ->
          put_flash(socket, :error, gettext("Couldn't redeliver that webhook."))
      end

    {:noreply, socket}
  end

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor

    org = socket.assigns.current_org

    socket =
      with {:ok, endpoint} <- CMS.get_webhook_endpoint(id, actor: actor, tenant: org),
           :ok <-
             CMS.destroy_webhook_endpoint(endpoint,
               actor: actor,
               tenant: org,
               context: socket.assigns.security_context
             ) do
        # The deliveries too: the endpoint's rows are now a deleted endpoint's.
        socket
        |> load_endpoints()
        |> load_deliveries()
        |> put_flash(:info, gettext("Webhook deleted."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't delete that webhook."))
      end

    {:noreply, assign(socket, :edit, nil)}
  end

  # --- page checks (#3951) -----------------------------------------------------

  # One form at a time, on the endpoint it was opened for.
  def handle_event("add_readback", %{"id" => id}, socket) when is_binary(id) do
    %{actor: actor, current_org: org} = socket.assigns

    socket =
      case CMS.get_webhook_endpoint(id, actor: actor, tenant: org) do
        {:ok, endpoint} ->
          open_readback(socket, endpoint)

        {:error, _error} ->
          socket
          |> assign(:readback_edit, nil)
          |> load_endpoints()
          |> put_flash(:error, gettext("That webhook no longer exists."))
      end

    {:noreply, socket}
  end

  def handle_event("edit_readback", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, with_readback_target(socket, id, &open_readback(socket, &1))}
  end

  def handle_event("cancel_readback", _params, socket),
    do: {:noreply, assign(socket, :readback_edit, nil)}

  def handle_event(
        "validate_readback",
        %{"readback" => params},
        %{assigns: %{readback_edit: %{form: form} = edit}} = socket
      )
      when is_map(params) do
    form = AshPhoenix.Form.validate(form, readback_params(params, edit))
    {:noreply, assign(socket, :readback_edit, %{edit | form: form})}
  end

  def handle_event(
        "save_readback",
        %{"readback" => params},
        %{assigns: %{readback_edit: %{form: form} = edit}} = socket
      )
      when is_map(params) do
    case AshPhoenix.Form.submit(form, params: readback_params(params, edit)) do
      {:ok, _target} ->
        {:noreply,
         socket
         |> assign(:readback_edit, nil)
         |> load_endpoints()
         # The refusal of an earlier try, if it is still showing.
         |> clear_flash(:error)
         |> put_flash(:info, gettext("Page address saved."))}

      {:error, form} ->
        {:noreply, readback_refused(socket, %{edit | form: form})}
    end
  end

  # The form was closed, or its page is older than this one.
  def handle_event(event, _params, socket) when event in ["validate_readback", "save_readback"],
    do: {:noreply, socket}

  # The button says which of the two it does, and that is what happens: on a page
  # older than the target, a flip would do the other.
  def handle_event("switch_readback", %{"id" => id, "to" => to}, socket)
      when is_binary(id) and to in ["on", "off"] do
    {:noreply,
     with_readback_target(socket, id, fn target ->
       # Switching on approves the address, so it has to be the one on the page.
       if to == "off" or shown?(socket, target),
         do: switch_readback(socket, target, to == "on"),
         else: readback_changed(socket)
     end)}
  end

  def handle_event("remove_readback", %{"id" => id}, socket) when is_binary(id) do
    %{actor: actor, current_org: org} = socket.assigns

    {:noreply,
     with_readback_target(socket, id, fn target ->
       case CMS.destroy_readback_target(target, actor: actor, tenant: org) do
         :ok ->
           socket
           |> update(:readback_edit, &unless_editing(&1, target))
           |> assign(:readback_removed, target)
           |> load_endpoints()
           |> put_flash(:info, gettext("Page address removed."))

         {:error, _error} ->
           put_flash(socket, :error, gettext("Couldn't remove that page address."))
       end
     end)}
  end

  # The removed address's form goes with it. Another's stays open, with what was
  # typed in it: closing it would hand the focus to that form's own button.
  defp unless_editing(%{target_id: id}, %{id: id}), do: nil
  defp unless_editing(edit, _target), do: edit

  defp switch_readback(socket, target, active?) do
    %{actor: actor, current_org: org} = socket.assigns

    case CMS.update_readback_target(target, %{active: active?}, actor: actor, tenant: org) do
      {:ok, _target} ->
        socket |> clear_flash(:error) |> load_endpoints()

      {:error, error} ->
        if KilnCMS.Readback.stale?(error),
          do: readback_changed(socket),
          else: put_flash(socket, :error, gettext("Couldn't save that page address."))
    end
  end

  defp shown?(socket, target) do
    approval = &Map.take(&1, [:url_template, :withdrawal_condition])

    socket.assigns.readback_targets
    |> Map.get(target.endpoint_id, [])
    |> Enum.any?(&(&1.id == target.id and approval.(&1) == approval.(target)))
  end

  defp readback_changed(socket) do
    socket
    |> load_endpoints()
    |> put_flash(
      :error,
      gettext(
        "That page address changed since this page was loaded, so nothing was switched. Check it, then try again."
      )
    )
  end

  # Somebody else changed the target while the form was open. Saving would
  # approve what this admin never saw, so the form starts again from what is
  # stored, and says so.
  defp readback_refused(socket, %{target_id: id, form: form} = edit) do
    if Enum.any?(AshPhoenix.Form.raw_errors(form), &is_struct(&1, StaleRecord)) do
      with_readback_target(socket, id, fn target ->
        socket
        |> load_endpoints()
        |> open_readback(target)
        |> put_flash(
          :error,
          gettext(
            "That page address changed since you opened it, so nothing was saved. The form now shows the current values: check them, then save again."
          )
        )
      end)
    else
      socket
      |> assign(:readback_edit, edit)
      |> put_flash(:error, gettext("Couldn't save that page address."))
    end
  end

  # Each opening is numbered, for the ids of its fields. A form opened again in
  # place would otherwise keep the browser's value in the focused field, which
  # LiveView does not overwrite.
  defp open_readback(socket, subject) do
    %{actor: actor, current_org: org, readback_openings: n} = socket.assigns
    opening = n + 1

    {endpoint_id, target_id} =
      case subject do
        %WebhookEndpoint{id: id} -> {id, nil}
        %CMS.ReadbackTarget{} = target -> {target.endpoint_id, target.id}
      end

    opts = [actor: actor, tenant: org, as: "readback", id: "readback-#{opening}"]

    socket
    |> assign(:readback_openings, opening)
    |> assign(:readback_edit, %{
      endpoint_id: endpoint_id,
      target_id: target_id,
      opening: opening,
      form: readback_form(subject, opts)
    })
  end

  # The id comes from the client, so the target is re-read as this admin on this
  # site: another site's, or one removed since the page was drawn, is no target.
  defp with_readback_target(socket, id, fun) do
    case CMS.get_readback_target(id,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, target} ->
        fun.(target)

      {:error, _error} ->
        socket
        |> assign(:readback_edit, nil)
        |> load_endpoints()
        |> put_flash(:error, gettext("That page address no longer exists."))
    end
  end

  # The endpoint is the one the form was opened for, never one the browser names.
  defp readback_params(params, %{target_id: nil, endpoint_id: endpoint_id}),
    do: Map.put(params, "endpoint_id", endpoint_id)

  defp readback_params(params, _edit), do: params

  defp readback_form(%WebhookEndpoint{id: id}, opts) do
    CMS.ReadbackTarget
    |> AshPhoenix.Form.for_create(:create, [params: %{"endpoint_id" => id}] ++ opts)
    |> to_form()
  end

  defp readback_form(%CMS.ReadbackTarget{} = target, opts),
    do: target |> AshPhoenix.Form.for_update(:update, opts) |> to_form()

  # --- data ------------------------------------------------------------------

  # A revealed secret stays revealed across a refresh only while its endpoint
  # is still listed.
  defp redeliver_failed(socket, endpoint, since) do
    case CMS.redeliver_failed_webhook_deliveries(endpoint.id, since,
           actor: socket.assigns.actor,
           tenant: socket.assigns.current_org
         ) do
      {:ok, %{queued: 0}} ->
        put_flash(
          socket,
          :info,
          gettext(
            "No failed deliveries to send again since then. Events from while the endpoint was disabled were never recorded: re-announce the site, or have the receiver read /api/sync."
          )
        )

      {:ok, %{queued: count, more: more?}} ->
        queued =
          ngettext(
            "Queued %{count} failed delivery to send again.",
            "Queued %{count} failed deliveries to send again.",
            count
          )

        message =
          if more?,
            do: queued <> " " <> gettext("More remain: redeliver again for the next batch."),
            else: queued

        socket |> load_deliveries() |> put_flash(:info, message)

      {:error, _error} ->
        put_flash(socket, :error, gettext("Couldn't redeliver that webhook."))
    end
  end

  # A `datetime-local` value, read as UTC (`KilnCMSWeb.RoleGrantForm` does
  # the same): minute precision, or with seconds from some browsers.
  defp parse_since(""), do: nil

  defp parse_since(value) do
    with {:error, _} <- NaiveDateTime.from_iso8601(value),
         {:error, _} <- NaiveDateTime.from_iso8601(value <> ":00") do
      nil
    else
      {:ok, naive} -> DateTime.from_naive!(naive, "Etc/UTC")
    end
  end

  defp load_endpoints(socket) do
    endpoints =
      CMS.list_webhook_endpoints!(
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        query: [sort: [inserted_at: :asc]]
      )

    listed = MapSet.new(endpoints, & &1.id)

    readback_targets =
      CMS.list_readback_targets!(
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        query: [sort: [document_type: :asc]]
      )

    short_ids = colliding_short_ids(endpoints)

    socket
    |> assign(:endpoints, endpoints)
    |> assign(:short_ids, short_ids)
    |> assign(:endpoint_names, Map.new(endpoints, &{&1.id, endpoint_name(&1, short_ids)}))
    |> assign(:readback_targets, Enum.group_by(readback_targets, & &1.endpoint_id))
    |> update(:revealed, &MapSet.intersection(&1, listed))
    |> update(:rotated, &MapSet.intersection(&1, listed))
    |> update(:revealed_urls, &MapSet.intersection(&1, listed))
    |> update(:redeliver_since, fn since ->
      # First seen while disabled, an endpoint's default is its disable time,
      # and it is kept: enabling it clears `auto_disabled_at`, and the form is
      # only of use once it is enabled.
      endpoints
      |> Map.new(&{&1.id, default_since(&1)})
      |> Map.merge(Map.take(since, MapSet.to_list(listed)))
    end)
    |> label_deliveries()
  end

  # Two URLs on one host with short paths mask to the same text (#3788), and
  # showing more of either would show the credential (ADR 0028). Those rows,
  # and only those, are told apart by the start of the endpoint's id, the same
  # characters the security log shows for its target.
  defp colliding_short_ids(endpoints) do
    for {_masked, [_, _ | _] = alike} <-
          Enum.group_by(endpoints, &Webhooks.endpoint_label(&1, nil)),
        endpoint <- alike,
        into: %{},
        do: {endpoint.id, short_id(endpoint)}
  end

  defp short_id(%{id: id}), do: String.slice(id, 0, 8)

  defp short_id_label(short_id), do: gettext("ID %{id}", id: short_id)

  # What a button's label calls the endpoint: its masked URL, and its short id
  # when that is not enough.
  defp endpoint_name(endpoint, short_ids) do
    masked = Webhooks.endpoint_label(endpoint, nil)

    case short_ids[endpoint.id] do
      nil -> masked
      short_id -> "#{masked} (#{short_id_label(short_id)})"
    end
  end

  # An endpoint added since the list was read has no name in it yet.
  defp delivery_endpoint_name(delivery, names),
    do:
      names[delivery.endpoint_id] ||
        Webhooks.endpoint_label(delivery.endpoint, delivery.endpoint_url)

  # Each Redeliver button names its delivery (#3788): the event, the endpoint
  # and the time to the second. A bulk publish queues several in one second;
  # those also carry the start of the delivery's id.
  defp redeliver_labels(deliveries, names) do
    deliveries
    |> Enum.filter(& &1.endpoint)
    |> Enum.group_by(&redeliver_label(&1, names))
    |> Enum.flat_map(fn
      {label, [delivery]} ->
        [{delivery.id, label}]

      {label, alike} ->
        Enum.map(alike, &{&1.id, "#{label} (#{short_id_label(short_id(&1))})"})
    end)
    |> Map.new()
  end

  defp redeliver_label(delivery, names) do
    gettext("Redeliver %{event} to %{url}, %{time}",
      event: delivery.event,
      url: delivery_endpoint_name(delivery, names),
      time: Calendar.strftime(delivery.inserted_at, "%Y-%m-%d %H:%M:%S")
    )
  end

  # An hour before the auto-disable, when there was one (the failures that
  # tripped it came before it); otherwise the last day. Minute precision,
  # UTC, as `datetime-local` takes it.
  defp default_since(%{auto_disabled_at: %DateTime{} = at}),
    do: at |> DateTime.add(-3600, :second) |> local_value()

  defp default_since(_endpoint),
    do: DateTime.utc_now() |> DateTime.add(-86_400, :second) |> local_value()

  defp local_value(at),
    do: at |> DateTime.truncate(:second) |> Calendar.strftime("%Y-%m-%dT%H:%M")

  # Opening the page is reading the news: the signed-in admin's own unread
  # webhook health notices for this site's endpoints are marked read
  # (`KilnCMS.Webhooks.HealthNotice`), so the next failure streak is news
  # again. Only once connected, so the dead render does not do it twice. A
  # failure costs an unread badge, so it is not the page's business.
  defp mark_health_notices_read(socket) do
    if connected?(socket) do
      %{actor: user, current_org: org, endpoints: endpoints} = socket.assigns

      for endpoint <- endpoints, event <- KilnCMS.Webhooks.HealthNotice.events() do
        KilnCMS.Notifications.mark_read_about(user, org.id, event, endpoint.id)
      end
    end

    socket
  end

  # A Slack endpoint has no secret to copy (Slack checks none), so nothing is
  # revealed for it.
  defp created(socket, %{format: :slack}),
    do: put_flash(socket, :info, gettext("Slack webhook added."))

  defp created(socket, endpoint) do
    socket
    |> update(:revealed, &MapSet.put(&1, endpoint.id))
    |> put_flash(:info, gettext("Webhook added. Copy its signing secret into your receiver."))
  end

  defp load_deliveries(socket) do
    assign(
      socket,
      :deliveries,
      CMS.recent_webhook_deliveries!(
        actor: socket.assigns.actor,
        tenant: socket.assigns.current_org,
        load: [:endpoint]
      )
    )
    |> label_deliveries()
  end

  # After either list is read: an endpoint added or deleted can change what the
  # others are called. At mount the endpoints are read before the deliveries.
  defp label_deliveries(%{assigns: assigns} = socket) do
    assign(
      socket,
      :redeliver_labels,
      redeliver_labels(assigns[:deliveries] || [], assigns.endpoint_names)
    )
  end

  # Pre-checked with exactly the resource's default subscription for this org —
  # the list an endpoint created without naming events gets. It leaves out the
  # events that carry unpublished content (#1776); ticking every event here
  # used to send drafts to receivers that never asked for them.
  #
  # Both forms carry the request's context, so the audit event of the save
  # (#3800) has the address and browser it came from.
  defp create_form(%{assigns: %{current_user: actor, current_org: org} = assigns}) do
    WebhookEndpoint
    |> AshPhoenix.Form.for_create(:create,
      actor: actor,
      tenant: org,
      context: assigns.security_context,
      as: "webhook",
      params: %{"events" => WebhookEndpoint.default_events(org)}
    )
    |> to_form()
  end

  defp edit_form(endpoint, %{assigns: %{actor: actor, current_org: org} = assigns}) do
    endpoint
    # Its own `id` so its inputs don't share the new form's DOM ids
    # (`webhook_url`); `as` keeps the `webhook[...]` param names.
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: org,
      context: assigns.security_context,
      as: "webhook",
      id: "webhook_edit"
    )
    |> to_form()
  end

  # Checkboxes only submit checked boxes, so a fully-unchecked group sends no
  # `events` key at all. A hidden sentinel input guarantees the key is present;
  # here we drop that "" sentinel so it never reaches the array attribute.
  defp normalize(params) do
    events = params |> Map.get("events", []) |> List.wrap() |> Enum.reject(&(&1 == ""))
    Map.put(params, "events", events)
  end

  # The edit form's URL input starts blank, and blank means "keep the URL"
  # (#2245): the key is dropped, so the update does not touch the URL and a
  # save that changes nothing else raises no `webhook_changed` notice.
  defp normalize_edit(params) do
    params = normalize(params)
    if params["url"] in [nil, ""], do: Map.delete(params, "url"), else: params
  end

  # What the edit form's URL input shows: what was typed into it, never the
  # stored URL (#2245).
  defp typed_url(form), do: form.source |> AshPhoenix.Form.params() |> Map.get("url", "")

  # Switching the new form's format re-ticks the picker: every security event
  # for Slack (the preset), the defaults for Kiln.
  defp preset_on_format_change(%{"format" => format} = params, form, assigns)
       when is_binary(format) do
    cond do
      slack?(form) == (format == "slack") -> params
      format == "slack" -> Map.put(params, "events", security_events(assigns.available_events))
      true -> Map.put(params, "events", assigns.default_events)
    end
  end

  defp preset_on_format_change(params, _form, _assigns), do: params

  defp slack?(form), do: form[:format].value in [:slack, "slack"]

  # A Slack form offers only the security events (#2245).
  defp offered_events(form, available),
    do: if(slack?(form), do: security_events(available), else: available)

  defp security_events(available), do: Enum.filter(available, &security_event?/1)

  defp format_label(:slack), do: gettext("Slack (incoming webhook)")
  defp format_label(:kiln), do: gettext("Kiln (signed JSON)")
  defp format_label(%KilnCMS.Types.UnknownAtom{value: value}), do: value
  defp format_label(other), do: to_string(other)

  defp format_options,
    do: [
      {gettext("Kiln (signed JSON)"), "kiln"},
      {gettext("Slack (incoming webhook)"), "slack"}
    ]

  defp event_errors(form) do
    field = form[:events]
    if used_input?(field), do: Enum.map(field.errors, &translate_error/1), else: []
  end

  # The new form is seeded with the default events (`create_form/2`) and an
  # edit form with the endpoint's own, so a missing value checks nothing.
  defp checked_events(form) do
    case form[:events].value do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _ -> []
    end
  end

  defp target_form(socket, "new"), do: socket.assigns.form
  defp target_form(%{assigns: %{edit: %{form: form}}}, "edit"), do: form
  defp target_form(_socket, _target), do: nil

  defp put_target_form(socket, "new", form), do: assign(socket, :form, form)

  defp put_target_form(socket, "edit", form),
    do: assign(socket, :edit, %{socket.assigns.edit | form: form})

  # A Slack form offers only the security events, and its defaults are all of
  # them (#2642): Select all ticks them all.
  defp form_bulk_select(form, op, group, assigns) do
    available = offered_events(form, assigns.available_events)
    checked = checked_events(form)

    if slack?(form) do
      op = if op == "all", do: "defaults", else: op
      bulk_select(op, group, checked, available, available)
    else
      bulk_select(op, group, checked, available, assigns.default_events)
    end
  end

  # Events the list does not offer (a type deleted since) are kept by every
  # operation except Clear; the offered ones come back in the list's order.
  #
  # Select all leaves the security alert events out (#2642), keeping any
  # already ticked. It exists to mirror content: an endpoint that took every
  # event that way would ship client addresses and actor ids to a receiver
  # nobody chose for them, and every later edit of it would send each admin
  # an un-mutable notice. The security group's own toggle still ticks them.
  defp bulk_select("all", _group, current, available, _defaults) do
    Enum.filter(available, &(&1 in current or not security_event?(&1))) ++
      (current -- available)
  end

  defp bulk_select("none", _group, _current, _available, _defaults), do: []

  defp bulk_select("defaults", _group, _current, _available, defaults), do: defaults

  defp bulk_select("group", group, current, available, _defaults) when is_binary(group) do
    members = Enum.filter(available, &(event_group(&1) == group))

    if members != [] and Enum.all?(members, &(&1 in current)) do
      current -- members
    else
      Enum.filter(available, &(&1 in current or &1 in members)) ++ (current -- available)
    end
  end

  defp bulk_select(_op, _group, current, _available, _defaults), do: current

  # By prefix, like the delivery side: a kind a later release adds is one too.
  defp security_event?(event), do: String.starts_with?(event, "security.")

  # `page.published` → `page`; `form.submitted` → `form`.
  defp event_group(event), do: event |> String.split(".", parts: 2) |> hd()

  # The offered events in their list order, one group per leading segment.
  defp event_groups(available), do: Enum.chunk_by(available, &event_group/1)

  defp draft_events(events), do: Enum.filter(events, &WebhookEndpoint.carries_drafts?/1)

  # --- render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:webhooks}
    >
      <.focus_after_removal target={@readback_removed} />
      <div class="space-y-8">
        <div>
          <Layouts.console_crumb
            current_user={@current_user}
            current_org={@current_org}
            active={:webhooks}
          />
          <h1 class="mt-1 text-2xl font-semibold">{gettext("Webhooks")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext(
              "POST a signed payload to external services when content is published, updated, or unpublished."
            )}
          </p>
        </div>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Add a webhook")}</h2>
          <.form
            for={@form}
            id="new-webhook-form"
            phx-change="validate"
            phx-submit="create"
            class="card card-pad space-y-4"
          >
            <.input
              field={@form[:format]}
              type="select"
              label={gettext("Format")}
              options={format_options()}
              hint={slack?(@form) && gettext("Slack endpoints receive security alerts only.")}
            />
            <.input
              field={@form[:url]}
              type="url"
              label={gettext("Endpoint URL")}
              placeholder="https://example.com/hooks/kiln"
            />
            <p
              :if={slack?(@form)}
              id="slack-url-credential"
              class="flex gap-1.5 text-xs text-warning-ink"
            >
              <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
              {gettext(
                "Slack doesn't check signatures: the URL is the credential. After saving, Kiln shows only its host."
              )}
            </p>
            <fieldset>
              <legend class="text-sm font-medium">{gettext("Events")}</legend>
              <.event_checkboxes
                form={@form}
                available_events={offered_events(@form, @available_events)}
                target="new"
                slack={slack?(@form)}
              />
            </fieldset>
            <.button type="submit" variant="primary">{gettext("Add webhook")}</.button>
          </.form>
        </section>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">
            {gettext("Endpoints")} ({length(@endpoints)})
          </h2>

          <.empty_state
            :if={@endpoints == []}
            icon="hero-bolt"
            title={gettext("No webhooks yet")}
          >
            {gettext("Add an endpoint above to push content events to another system.")}
          </.empty_state>

          <ul
            :if={@endpoints != []}
            class="card divide-y divide-base-content/10 overflow-hidden"
          >
            <li :for={endpoint <- @endpoints} id={"webhook-#{endpoint.id}"} class="p-4">
              <div
                :if={!editing?(@edit, endpoint.id)}
                class="flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between sm:gap-4"
              >
                <div class="min-w-0 space-y-2">
                  <div class="flex items-center gap-2">
                    <span class={[
                      "inline-block size-2 shrink-0 rounded-full",
                      endpoint.active && "bg-success",
                      !endpoint.active && "bg-base-content/30"
                    ]} />
                    <span class="sr-only">
                      {if endpoint.active, do: gettext("Active"), else: gettext("Disabled")}
                    </span>
                    <.endpoint_url
                      endpoint={endpoint}
                      name={@endpoint_names[endpoint.id]}
                      short_id={@short_ids[endpoint.id]}
                      revealed={MapSet.member?(@revealed_urls, endpoint.id)}
                    />
                    <span
                      :if={endpoint.format == :slack}
                      id={"webhook-#{endpoint.id}-slack"}
                      class="rounded bg-base-200 px-1.5 py-0.5 text-xs font-medium text-base-content/80"
                    >
                      {gettext("Slack")}
                    </span>
                    <span
                      :if={endpoint.auto_disabled_at}
                      class="rounded bg-error/15 px-1.5 py-0.5 text-xs font-medium text-error"
                    >
                      {gettext("Auto-disabled after %{count} failed deliveries",
                        count: endpoint.consecutive_failures
                      )}
                    </span>
                    <span
                      :if={is_nil(endpoint.auto_disabled_at) && endpoint.consecutive_failures > 0}
                      class="rounded bg-warning/15 px-1.5 py-0.5 text-xs font-medium text-warning"
                    >
                      {gettext("%{count} failing", count: endpoint.consecutive_failures)}
                    </span>
                    <span
                      :if={draft_events(endpoint.events || []) != []}
                      id={"webhook-#{endpoint.id}-drafts"}
                      title={Enum.join(draft_events(endpoint.events || []), ", ")}
                      class="rounded bg-warning/15 px-1.5 py-0.5 text-xs font-medium text-warning-ink"
                    >
                      {gettext("Receives unpublished content")}
                    </span>
                  </div>
                  <div class="flex flex-wrap gap-1">
                    <span
                      :for={event <- endpoint.events}
                      class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70"
                    >
                      {event}
                    </span>
                  </div>
                  <%!-- Slack checks no signature (#2245): the secret still
                       exists, but there is nothing to copy it into. --%>
                  <.signing_secret
                    :if={endpoint.format != :slack}
                    endpoint={endpoint}
                    name={@endpoint_names[endpoint.id]}
                    revealed={MapSet.member?(@revealed, endpoint.id)}
                    rotated={MapSet.member?(@rotated, endpoint.id)}
                  />
                </div>
                <%!-- Every row's actions name their endpoint (#2331): a
                     screen reader listing buttons otherwise hears the same
                     "Delete" once per row. Each name starts with the visible
                     label (WCAG 2.5.3) and carries the masked URL (#2245), with
                     the endpoint's short id when another row's URL masks to
                     the same text (#3788). --%>
                <div class="flex shrink-0 flex-wrap items-center gap-1">
                  <button
                    type="button"
                    phx-click="ping"
                    phx-value-id={endpoint.id}
                    aria-label={gettext("Ping %{url}", url: @endpoint_names[endpoint.id])}
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Ping")}
                  </button>
                  <button
                    type="button"
                    phx-click="toggle_active"
                    phx-value-id={endpoint.id}
                    aria-label={toggle_label(endpoint, @endpoint_names[endpoint.id])}
                    class="btn btn-sm btn-default"
                  >
                    {if endpoint.active, do: gettext("Disable"), else: gettext("Enable")}
                  </button>
                  <button
                    type="button"
                    phx-click="edit"
                    phx-value-id={endpoint.id}
                    aria-label={gettext("Edit %{url}", url: @endpoint_names[endpoint.id])}
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Edit")}
                  </button>
                  <button
                    :if={
                      endpoint.format != :slack and
                        KilnCMSWeb.AccessHold.allowed?(fn ->
                          CMS.can_rotate_webhook_secret?(@actor, endpoint, tenant: @current_org)
                        end)
                    }
                    type="button"
                    id={"rotate-secret-#{endpoint.id}"}
                    phx-click="rotate_secret"
                    phx-value-id={endpoint.id}
                    phx-disable-with={gettext("Rotating…")}
                    data-confirm={rotate_confirmation()}
                    data-confirm-action={gettext("Rotate secret")}
                    data-confirm-danger
                    aria-label={
                      gettext("Rotate secret for %{url}", url: @endpoint_names[endpoint.id])
                    }
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Rotate secret")}
                  </button>
                  <%!-- Labelled, not icon-only (#2136): beside three text
                       buttons an unlabelled trash icon went unseen. This and
                       the edit form's Delete share a selector; the row and
                       the form are `:if`-exclusive, so only one renders. --%>
                  <button
                    type="button"
                    phx-click="delete"
                    phx-value-id={endpoint.id}
                    data-confirm={delete_confirmation()}
                    data-confirm-action={gettext("Delete")}
                    data-confirm-danger
                    aria-label={gettext("Delete webhook %{url}", url: @endpoint_names[endpoint.id])}
                    class="btn btn-sm btn-danger"
                  >
                    <.icon name="hero-trash" class="size-4" />
                    {gettext("Delete")}
                  </button>
                </div>
              </div>

              <%!-- Recovery after an auto-disable (#2584): the delivery
                   list shows the newest 25 rows, so sending what failed
                   one row at a time was never practical. --%>
              <form
                :if={@can_redeliver_failed && !editing?(@edit, endpoint.id)}
                id={"redeliver-failed-#{endpoint.id}"}
                phx-submit="redeliver_failed"
                class="mt-3 flex flex-col gap-2 border-t border-base-content/10 pt-3 sm:flex-row sm:items-end"
              >
                <input type="hidden" name="endpoint_id" value={endpoint.id} />
                <div class="sm:w-64">
                  <.input
                    id={"redeliver-failed-#{endpoint.id}-since"}
                    type="datetime-local"
                    name="since"
                    value={@redeliver_since[endpoint.id]}
                    label={gettext("Failed since (UTC)")}
                    required
                  />
                </div>
                <div class="space-y-1">
                  <button
                    type="submit"
                    phx-disable-with={gettext("Queuing…")}
                    aria-label={
                      gettext("Redeliver failed deliveries to %{url}",
                        url: @endpoint_names[endpoint.id]
                      )
                    }
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Redeliver failed")}
                  </button>
                  <p class="text-xs text-base-content/70">
                    {gettext(
                      "Sends the newest failed delivery of each document again, up to %{count} at a time. Events from while the endpoint was disabled weren't recorded.",
                      count: KilnCMS.Webhooks.Redelivery.cap()
                    )}
                  </p>
                </div>
              </form>

              <%!-- A Slack endpoint hears about no content, so there is no page
                   to look at. --%>
              <.readback_targets
                :if={endpoint.format == :kiln && !editing?(@edit, endpoint.id)}
                endpoint={endpoint}
                name={@endpoint_names[endpoint.id]}
                targets={Map.get(@readback_targets, endpoint.id, [])}
                types={@content_types}
                edit={@readback_edit}
              />

              <.form
                :if={editing?(@edit, endpoint.id)}
                for={@edit.form}
                id={"edit-webhook-#{endpoint.id}"}
                phx-change="validate_edit"
                phx-submit="save_edit"
                class="space-y-4"
              >
                <p class="text-sm">
                  <span class="font-medium">{gettext("Format")}:</span>
                  <span id={"webhook-#{endpoint.id}-format"}>{format_label(endpoint.format)}</span>
                </p>
                <div class="space-y-1">
                  <%!-- Never pre-filled (#2245): the input shows only what was
                       typed into it, so the stored URL does not go back to the
                       browser. Blank keeps it. --%>
                  <.input
                    field={@edit.form[:url]}
                    type="url"
                    label={gettext("Endpoint URL")}
                    value={typed_url(@edit.form)}
                    hint={gettext("Leave blank to keep the current URL.")}
                  />
                  <p class="flex flex-wrap items-center gap-2 text-xs text-base-content/70">
                    <span>{gettext("Current URL:")}</span>
                    <.endpoint_url
                      endpoint={endpoint}
                      name={@endpoint_names[endpoint.id]}
                      short_id={@short_ids[endpoint.id]}
                      revealed={MapSet.member?(@revealed_urls, endpoint.id)}
                    />
                  </p>
                </div>
                <label class="flex items-center gap-2 text-sm">
                  <input type="hidden" name="webhook[active]" value="false" />
                  <input
                    type="checkbox"
                    name="webhook[active]"
                    value="true"
                    checked={@edit.form[:active].value in [true, "true"]}
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("Active")}
                </label>
                <fieldset>
                  <legend class="text-sm font-medium">{gettext("Events")}</legend>
                  <.event_checkboxes
                    form={@edit.form}
                    available_events={offered_events(@edit.form, @available_events)}
                    target="edit"
                    slack={slack?(@edit.form)}
                  />
                </fieldset>
                <div class="flex flex-wrap items-center gap-2">
                  <.button type="submit" variant="primary">{gettext("Save")}</.button>
                  <button type="button" phx-click="cancel_edit" class="btn btn-sm btn-default">
                    {gettext("Cancel")}
                  </button>
                  <button
                    type="button"
                    phx-click="delete"
                    phx-value-id={endpoint.id}
                    data-confirm={delete_confirmation()}
                    data-confirm-action={gettext("Delete")}
                    data-confirm-danger
                    class="btn btn-sm btn-danger ml-auto"
                  >
                    <.icon name="hero-trash" class="size-4" />
                    {gettext("Delete webhook")}
                  </button>
                </div>
              </.form>
            </li>
          </ul>
        </section>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("Recent deliveries")}</h2>
          <p class="text-xs text-base-content/70">
            {gettext(
              "Every delivery attempt is recorded; failures retry with backoff, and %{count} exhausted deliveries in a row disable an endpoint. History is kept for %{days} days.",
              count: Webhooks.auto_disable_after(),
              days: KilnCMS.CMS.WebhookDelivery.retention_days()
            )}
          </p>

          <.empty_state
            :if={@deliveries == []}
            id="webhook-deliveries-empty"
            icon="hero-arrow-up-tray"
            title={gettext("No deliveries yet.")}
            compact
          >
            {gettext("Each attempt to call an endpoint is listed here.")}
          </.empty_state>

          <div :if={@deliveries != []} class="overflow-x-auto">
            <table class="table">
              <thead>
                <tr>
                  <th>{gettext("When")}</th>
                  <th>{gettext("Event")}</th>
                  <th>{gettext("Endpoint")}</th>
                  <th>{gettext("Status")}</th>
                  <th>{gettext("Attempts")}</th>
                  <th>{gettext("HTTP")}</th>
                  <th>{gettext("Error")}</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                <tr :for={delivery <- @deliveries} id={"delivery-#{delivery.id}"}>
                  <td class="whitespace-nowrap text-base-content/70">
                    {Calendar.strftime(delivery.inserted_at, "%Y-%m-%d %H:%M")}
                  </td>
                  <td><code class="text-xs">{delivery.event}</code></td>
                  <td class="max-w-48 truncate">
                    <code :if={delivery.endpoint_id && delivery.endpoint} class="text-xs">
                      {Webhooks.endpoint_label(delivery.endpoint, delivery.endpoint_url)}
                    </code>
                    <%!-- On its own line: the cell cuts a long URL short. --%>
                    <span
                      :if={@short_ids[delivery.endpoint_id]}
                      data-role="endpoint-short-id"
                      class="block font-mono text-xs text-base-content/70"
                    >
                      {short_id_label(@short_ids[delivery.endpoint_id])}
                    </span>
                    <%!-- The endpoint was deleted; the row keeps its URL copy
                         (#2330), shown masked like every URL (#2245). --%>
                    <code :if={is_nil(delivery.endpoint_id) and delivery.endpoint_url} class="text-xs">
                      {Webhooks.display_url(delivery.endpoint_url)}
                    </code>
                    <span
                      :if={is_nil(delivery.endpoint_id)}
                      data-role="deleted-endpoint"
                      class="text-xs italic text-base-content/70"
                    >
                      ({gettext("deleted endpoint")})
                    </span>
                  </td>
                  <td>
                    <span class={[
                      "rounded px-1.5 py-0.5 text-xs font-medium",
                      delivery.status == :succeeded && "bg-success/15 text-success-ink",
                      delivery.status == :failed && "bg-error/15 text-error-ink",
                      delivery.status == :pending && "bg-warning/15 text-warning-ink",
                      delivery.status not in [:succeeded, :failed, :pending] &&
                        "bg-base-content/10 text-base-content/70"
                    ]}>
                      {delivery_status_label(delivery.status)}
                    </span>
                  </td>
                  <td>{delivery.attempts}</td>
                  <td>{delivery.last_status}</td>
                  <td class="max-w-56 truncate text-xs text-base-content/70">
                    {delivery.last_error}
                  </td>
                  <td class="text-right">
                    <button
                      :if={
                        delivery.status in [:succeeded, :failed] and not is_nil(delivery.endpoint_id)
                      }
                      type="button"
                      phx-click="redeliver"
                      phx-value-id={delivery.id}
                      aria-label={@redeliver_labels[delivery.id]}
                      class="btn btn-sm btn-default"
                    >
                      {gettext("Redeliver")}
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
      </div>
    </Layouts.console>
    """
  end

  attr :endpoint, :map, required: true
  attr :revealed, :boolean, required: true
  attr :rotated, :boolean, default: false
  attr :name, :string, required: true, doc: "the endpoint's name in button labels"

  # The plaintext secret is rendered only while revealed; masked, the page
  # carries at most its last four characters (#2140).
  defp signing_secret(assigns) do
    assigns = assign(assigns, :secret, WebhookEndpoint.secret(assigns.endpoint))

    ~H"""
    <div class="flex flex-wrap items-center gap-x-2 gap-y-1 text-xs text-base-content/70">
      <span>{gettext("Signing secret")}:</span>
      <%= cond do %>
        <% is_nil(@secret) -> %>
          <span class="text-error">
            {gettext(
              "unreadable — it was encrypted under a SECRET_KEY_BASE this server no longer has. Rotate the secret, or delete and re-create the endpoint."
            )}
          </span>
        <% @revealed -> %>
          <code id={"webhook-#{@endpoint.id}-secret"} class="break-all">{@secret}</code>
          <button
            type="button"
            id={"copy-secret-#{@endpoint.id}"}
            phx-hook="Clipboard"
            data-clipboard-text={@secret}
            aria-label={gettext("Copy signing secret for %{url}", url: @name)}
            class="btn btn-sm btn-default px-2 py-0.5 text-xs"
          >
            <.icon name="hero-clipboard-document" class="size-3.5" />
            {gettext("Copy")}
          </button>
          <button
            type="button"
            id={"reveal-secret-#{@endpoint.id}"}
            phx-click="hide_secret"
            phx-value-id={@endpoint.id}
            aria-label={gettext("Hide signing secret for %{url}", url: @name)}
            class="btn btn-sm btn-default px-2 py-0.5 text-xs"
          >
            <.icon name="hero-eye-slash" class="size-3.5" />
            {gettext("Hide")}
          </button>
          <p
            :if={@rotated}
            id={"webhook-#{@endpoint.id}-rotated-hint"}
            class="basis-full text-warning-ink"
          >
            <.icon name="hero-exclamation-triangle" class="size-3.5" />
            {gettext("Update your receiver now: deliveries already use this secret.")}
          </p>
        <% true -> %>
          <span id={"webhook-#{@endpoint.id}-secret-masked"} class="font-mono">
            {mask_secret(@secret)}
          </span>
          <button
            type="button"
            id={"reveal-secret-#{@endpoint.id}"}
            phx-click="reveal_secret"
            phx-value-id={@endpoint.id}
            aria-label={gettext("Reveal signing secret for %{url}", url: @name)}
            class="btn btn-sm btn-default px-2 py-0.5 text-xs"
          >
            <.icon name="hero-eye" class="size-3.5" />
            {gettext("Reveal")}
          </button>
      <% end %>
    </div>
    """
  end

  # A short secret's last four characters would be most of it, so it shows
  # dots alone.
  @mask "••••"
  defp mask_secret(secret) do
    if String.length(secret) >= 16, do: @mask <> " " <> String.slice(secret, -4, 4), else: @mask
  end

  defp toggle_label(%{active: true}, name), do: gettext("Disable %{url}", url: name)
  defp toggle_label(_endpoint, name), do: gettext("Enable %{url}", url: name)

  defp delivery_status_label(:succeeded), do: gettext("Delivered")
  defp delivery_status_label(:failed), do: gettext("Failed")
  defp delivery_status_label(:pending), do: gettext("Retrying")
  # A status a newer release wrote (#3508): its stored text.
  defp delivery_status_label(unknown), do: to_string(unknown)

  attr :endpoint, :map, required: true
  attr :revealed, :boolean, required: true
  attr :name, :string, required: true, doc: "the endpoint's name in button labels"
  attr :short_id, :string, default: nil, doc: "set when another URL masks to the same text"

  # The endpoint's URL, masked unless this admin revealed it (#2245), with the
  # button that reveals or hides it.
  defp endpoint_url(assigns) do
    assigns = assign(assigns, :url, WebhookEndpoint.url(assigns.endpoint))

    ~H"""
    <code :if={@url} id={"webhook-#{@endpoint.id}-url"} class="truncate text-sm">
      {if @revealed, do: @url, else: Webhooks.display_url(@url)}
    </code>
    <span :if={!@url} id={"webhook-#{@endpoint.id}-url-unreadable"} class="text-sm text-error">
      {gettext(
        "URL unreadable — it was encrypted under a SECRET_KEY_BASE this server no longer has. Edit the endpoint and enter the URL again."
      )}
    </span>
    <span
      :if={@short_id}
      id={"webhook-#{@endpoint.id}-short-id"}
      class="shrink-0 font-mono text-xs text-base-content/70"
    >
      {short_id_label(@short_id)}
    </span>
    <button
      :if={@url && !@revealed}
      type="button"
      id={"reveal-url-#{@endpoint.id}"}
      phx-click="reveal_url"
      phx-value-id={@endpoint.id}
      aria-label={gettext("Reveal URL for %{url}", url: @name)}
      class="btn btn-sm btn-default px-2 py-0.5 text-xs"
    >
      <.icon name="hero-eye" class="size-3.5" />
      {gettext("Reveal URL")}
    </button>
    <button
      :if={@url && @revealed}
      type="button"
      id={"reveal-url-#{@endpoint.id}"}
      phx-click="hide_url"
      phx-value-id={@endpoint.id}
      aria-label={gettext("Hide URL for %{url}", url: @name)}
      class="btn btn-sm btn-default px-2 py-0.5 text-xs"
    >
      <.icon name="hero-eye-slash" class="size-3.5" />
      {gettext("Hide URL")}
    </button>
    """
  end

  attr :form, :any, required: true
  attr :available_events, :list, required: true
  attr :target, :string, required: true, doc: ~s("new" or "edit": which form the buttons act on)
  attr :slack, :boolean, default: false, doc: "a Slack-format form: security events only"

  defp event_checkboxes(assigns) do
    assigns =
      assigns
      |> assign(:checked, checked_events(assigns.form))
      |> assign(:errors, event_errors(assigns.form))

    ~H"""
    <p :if={!@slack} class="mt-1 text-xs text-base-content/70">
      {gettext(
        "Events marked “includes unpublished content” send the full body of drafts and embargoed documents. They are off by default: select them only if this receiver should see content before it is published."
      )}
    </p>
    <div :if={@errors != []} id={"#{@target}-events-error"}>
      <p :for={msg <- @errors} class="mt-1.5 flex items-center gap-2 text-sm text-error">
        <.icon name="hero-exclamation-circle" class="size-5" />
        {msg}
      </p>
    </div>
    <div class="mt-2 flex flex-wrap gap-2" role="group" aria-label={gettext("Select events")}>
      <button
        type="button"
        phx-click="select_events"
        phx-value-target={@target}
        phx-value-op="all"
        title={!@slack && gettext("Select all events except security alerts")}
        class="btn btn-sm btn-default"
      >
        {gettext("Select all")}
      </button>
      <button
        type="button"
        phx-click="select_events"
        phx-value-target={@target}
        phx-value-op="none"
        class="btn btn-sm btn-default"
      >
        {gettext("Clear")}
      </button>
      <button
        type="button"
        phx-click="select_events"
        phx-value-target={@target}
        phx-value-op="defaults"
        class="btn btn-sm btn-default"
      >
        {gettext("Reset to defaults")}
      </button>
    </div>
    <%!-- Sentinel so an all-unchecked group still submits an (empty) events key. --%>
    <input type="hidden" name="webhook[events][]" value="" />
    <div class="mt-3 grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
      <div
        :for={events <- event_groups(@available_events)}
        id={"#{@target}-events-#{event_group(hd(events))}"}
        class="rounded-lg border border-base-content/10 p-3"
      >
        <div class="mb-2 flex items-center justify-between gap-2">
          <code class="text-xs font-semibold">{event_group(hd(events))}</code>
          <button
            type="button"
            phx-click="select_events"
            phx-value-target={@target}
            phx-value-op="group"
            phx-value-group={event_group(hd(events))}
            aria-label={
              if Enum.all?(events, &(&1 in @checked)),
                do: gettext("Clear %{group} events", group: event_group(hd(events))),
                else: gettext("Select all %{group} events", group: event_group(hd(events)))
            }
            class="btn btn-sm btn-default px-2 py-0.5 text-xs"
          >
            {if Enum.all?(events, &(&1 in @checked)),
              do: gettext("Clear"),
              else: gettext("Select all")}
          </button>
        </div>
        <div class="space-y-1.5">
          <label :for={event <- events} class="flex flex-wrap items-center gap-x-2 text-sm">
            <input
              type="checkbox"
              name="webhook[events][]"
              value={event}
              checked={event in @checked}
              class="size-4 rounded border border-base-content/30 accent-primary"
            />
            <code class="text-xs">{event}</code>
            <span
              :if={WebhookEndpoint.carries_drafts?(event)}
              class="rounded bg-warning/15 px-1.5 py-0.5 text-xs font-medium text-warning-ink"
            >
              {gettext("includes unpublished content")}
            </span>
          </label>
        </div>
      </div>
    </div>
    """
  end

  defp rotate_confirmation do
    gettext(
      "Rotate this signing secret? Deliveries start using the new secret now, and the old one stops working, so update the receiver with the new secret."
    )
  end

  # Deleting nilifies the deliveries' endpoint (history stays, under the usual
  # retention), and the delivery worker settles a queued row whose endpoint is
  # gone as failed rather than sending it.
  defp delete_confirmation do
    gettext(
      "Delete this webhook? Queued deliveries, including retractions, won't be sent. Delivery history is kept."
    )
  end

  defp editing?(nil, _id), do: false
  defp editing?(%{id: id}, id), do: true
  defp editing?(_edit, _id), do: false
end
