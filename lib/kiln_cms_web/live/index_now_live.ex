defmodule KilnCMSWeb.IndexNowLive do
  @moduledoc """
  IndexNow for the current site (#2257): turn it on, see the key and the key
  file, rotate the key, and see how the last submission went.

  Scoped to the request's org like `/editor/security-txt`. Writes are
  policy-gated to org admins by `KilnCMS.CMS.SiteIndexNow`, and this LiveView
  sits in the `:admin_routes` live session whose tier gate agrees.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.CMS
  alias KilnCMS.IndexNow

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("IndexNow"))
     |> assign(:base_url, KilnCMSWeb.Tenant.base_url(socket.assigns.current_org))
     |> assign(:submit?, IndexNow.submit?())
     |> load_settings()}
  end

  @impl true
  def handle_event("save", %{"index_now" => params}, socket) when is_map(params) do
    enabled = Map.get(params, "enabled") in ["true", "on"]

    case CMS.save_site_index_now(%{enabled: enabled}, opts(socket)) do
      {:ok, _row} ->
        message =
          if enabled,
            do: gettext("IndexNow is on. Published pages will be submitted to search engines."),
            else: gettext("IndexNow is off.")

        {:noreply, socket |> put_flash(:info, message) |> load_settings()}

      {:error, error} ->
        {:noreply, socket |> put_flash(:error, error_message(error)) |> load_settings()}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  def handle_event("regenerate", _params, socket) do
    case current_row(socket) do
      nil ->
        {:noreply, load_settings(socket)}

      row ->
        case CMS.regenerate_site_index_now_key(row, opts(socket)) do
          {:ok, _row} ->
            {:noreply,
             socket
             |> put_flash(:info, gettext("New key generated. The key file now serves it."))
             |> load_settings()}

          {:error, error} ->
            {:noreply, socket |> put_flash(:error, error_message(error)) |> load_settings()}
        end
    end
  end

  defp opts(socket) do
    [
      actor: socket.assigns.current_user,
      tenant: socket.assigns.current_org,
      context: socket.assigns.security_context
    ]
  end

  defp load_settings(socket) do
    row = current_row(socket)
    enabled = row && row.enabled

    socket
    |> assign(:row, row)
    |> assign(:form, to_form(%{"enabled" => enabled || false}, as: :index_now))
    |> assign(:pending, pending_count(socket))
  end

  defp current_row(socket) do
    case CMS.list_site_index_now(
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org
         ) do
      {:ok, [row | _rest]} -> row
      _other -> nil
    end
  end

  # Capped: the page says "10000+" rather than loading a large queue. A
  # refused read is shown as unknown, never as an empty queue.
  @pending_cap 10_000

  defp pending_count(socket) do
    case CMS.list_index_now_pending(
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org,
           authorize_with: :error,
           query: [select: [:id], limit: @pending_cap + 1]
         ) do
      {:ok, rows} when length(rows) > @pending_cap -> "#{@pending_cap}+"
      {:ok, rows} -> length(rows)
      _error -> "—"
    end
  end

  defp error_message(error) do
    ash_error_message(error,
      forbidden: gettext("You don't have permission to change this site's IndexNow setting."),
      fallback: gettext("The IndexNow setting could not be saved."),
      labels: %{enabled: gettext("Submit this site's changed pages to IndexNow")}
    )
  end

  # The flush worker dropped the batch, by the same rule.
  defp refused_for_good?(row),
    do: row.last_outcome == :failed and not IndexNow.keeps_batch?(row.last_http_status)

  defp format_time(nil), do: "—"
  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:index_now}
    >
      <.header>
        {gettext("IndexNow")}
        <:subtitle>
          {gettext(
            "Tell search engines that take part in IndexNow (Bing, Yandex, Seznam, Naver and others) when a public page is published, changed or taken down, so they recrawl it now."
          )}
        </:subtitle>
      </.header>

      <div
        :if={not @submit?}
        id="index-now-deployment-off"
        role="status"
        class="mt-6 flex gap-3 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0" />
        <div>
          <p class="font-medium">{gettext("This deployment does not submit to IndexNow.")}</p>
          <p class="mt-1 text-base-content/70">
            {gettext(
              "Submissions only go out from a production deployment. The operator can turn them on with KILN_INDEXNOW=true. You can still set this site up here."
            )}
          </p>
        </div>
      </div>

      <.form for={@form} id="index-now-form" phx-submit="save" class="mt-8 max-w-2xl space-y-6">
        <.input
          field={@form[:enabled]}
          type="checkbox"
          label={gettext("Submit this site's changed pages to IndexNow")}
        />
        <p class="-mt-4 text-xs text-base-content/70">
          {gettext(
            "Only published, public pages that are not hidden from search engines (noindex) are submitted. Drafts, members-only and passphrase-locked pages never are."
          )}
        </p>
        <.button phx-disable-with={gettext("Saving…")}>{gettext("Save")}</.button>
      </.form>

      <section :if={@row && @row.key} id="index-now-key" class="mt-10 max-w-2xl">
        <h2 class="text-sm font-medium">{gettext("Key")}</h2>
        <p class="mt-1 text-xs text-base-content/70">
          {gettext("Search engines check submissions against this file on your site:")}
          <a
            href={@base_url <> IndexNow.key_path()}
            target="_blank"
            rel="noopener"
            class="link"
          >
            {@base_url <> IndexNow.key_path()}
          </a>
        </p>
        <p
          id="index-now-key-value"
          class="mt-3 break-all rounded-lg bg-base-200 p-4 font-mono text-xs"
        >
          {@row.key}
        </p>
        <button
          type="button"
          id="index-now-regenerate"
          phx-click="regenerate"
          data-confirm={
            gettext("Generate a new key? Search engines verify it again on the next submission.")
          }
          data-confirm-action={gettext("Generate a new key")}
          class="btn btn-ghost btn-sm mt-3"
        >
          {gettext("Generate a new key")}
        </button>
      </section>

      <section :if={@row} id="index-now-status" class="mt-10 max-w-2xl">
        <h2 class="text-sm font-medium">{gettext("Last submission")}</h2>
        <dl class="mt-3 grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
          <dt class="text-base-content/70">{gettext("When")}</dt>
          <dd>{format_time(@row.last_submitted_at)}</dd>

          <dt class="text-base-content/70">{gettext("Outcome")}</dt>
          <dd>
            <.badge :if={@row.last_outcome == :ok} variant="success">
              {gettext("Accepted")}
            </.badge>
            <.badge :if={@row.last_outcome == :failed} variant="error">
              {gettext("Failed")}
            </.badge>
            <span :if={is_nil(@row.last_outcome)}>{gettext("Nothing submitted yet")}</span>
          </dd>

          <dt :if={@row.last_url_count} class="text-base-content/70">{gettext("URLs")}</dt>
          <dd :if={@row.last_url_count}>{@row.last_url_count}</dd>

          <dt class="text-base-content/70">{gettext("Waiting")}</dt>
          <dd id="index-now-pending">{@pending}</dd>

          <dt :if={@row.last_error} class="text-base-content/70">{gettext("Error")}</dt>
          <dd :if={@row.last_error} id="index-now-error" class="text-error">{@row.last_error}</dd>
          <dd :if={refused_for_good?(@row)} id="index-now-refused" class="col-start-2">
            {ngettext(
              "The search engine refused this batch, so its URL was dropped and won't be sent again. A page is queued again when it next changes.",
              "The search engine refused this batch, so its %{count} URLs were dropped and won't be sent again. A page is queued again when it next changes.",
              @row.last_url_count || 0
            )}
          </dd>

          <dt :if={@row.next_attempt_after} class="text-base-content/70">
            {gettext("Next attempt")}
          </dt>
          <dd :if={@row.next_attempt_after}>
            {gettext("not before %{time} (%{count} failures in a row)",
              time: format_time(@row.next_attempt_after),
              count: @row.consecutive_failures
            )}
          </dd>

          <dt :if={(@row.last_dropped_count || 0) > 0} class="text-base-content/70">
            {gettext("Dropped")}
          </dt>
          <dd :if={(@row.last_dropped_count || 0) > 0} id="index-now-dropped">
            {ngettext(
              "%{count} URL was dropped: it waited more than a week, or its host is no longer this site's.",
              "%{count} URLs were dropped: they waited more than a week, or their host is no longer this site's.",
              @row.last_dropped_count
            )}
          </dd>
        </dl>
      </section>
    </Layouts.console>
    """
  end
end
