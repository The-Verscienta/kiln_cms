defmodule KilnCMSWeb.RedirectLive do
  @moduledoc """
  Admin management for pathauto redirects (issue #457): list every
  `CMS.Redirect` row with its live-resolved destination, prune stale ones, and
  create manual redirects (e.g. legacy URLs from a previous site) by pointing
  an arbitrary path at a content record — the destination stays current when
  that record's slug changes again.

  Rows whose target is unpublished or gone are badged as prune candidates:
  they no longer resolve in delivery. Admin-only (writes are policy-gated to
  org admins; automatic rows are written system-side on published renames).

  The **404s** tab (#472) is the other half: `CMS.MissedPath` counters for the
  paths delivery couldn't resolve, most-requested first, each with a one-click
  "create redirect" that drops the path into the form above. That pairing is
  what makes the page useful right after a migration — you see what actually
  broke instead of guessing. Creating a redirect for a listed path clears its
  counter, so the list is a work queue rather than an archive.

  **Import and export** (part of #2260): the redirects as CSV
  (`path,locale,target_type,target_slug`, `KilnCMSWeb.RedirectCSV`). Export
  is a download from `KilnCMSWeb.RedirectExportController`. Import reads one
  `.csv` file (at most 1 MB, `RedirectCSV.max_rows/0` rows), shows a dry run
  (each row new, repointed, unchanged or refused, with the reason), and only
  "Import" writes: upsert on `(path, locale)`, through `CMS.create_redirect`,
  never a delete. Every import event re-checks the admin tier; the action's
  own policy checks each write again.
  """
  use KilnCMSWeb, :live_view

  require Ash.Query
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.MissedPath
  alias KilnCMS.CMS.Redirect
  alias KilnCMS.CMS.Slugs
  alias KilnCMS.I18n
  alias KilnCMSWeb.RedirectCSV

  # Bounded list; the search box narrows large tables (count shown when capped).
  @limit 500

  # The 404 table is capped by `MissedPath.max_paths/0`, but a page showing
  # every row of it would still be unreadable — the top slice is the work queue.
  @missed_limit 100

  @tabs ~w(redirects 404s)

  # An import file: one CSV, read on "Preview import". `RedirectCSV.max_rows/0`
  # bounds the rows; this bounds the bytes read before that is checked.
  @max_import_bytes 1_000_000

  # The preview lists the rows that would change or are refused, up to this
  # many; the counts above it cover the rest.
  @preview_rows 200

  @impl true
  def mount(_params, _session, socket) do
    socket = assign(socket, :actor, socket.assigns.current_user)

    {:ok,
     socket
     |> assign(:page_title, gettext("Redirects"))
     |> assign(:search, "")
     |> assign(:tab, "redirects")
     |> assign(:missed_retention_days, MissedPath.retention_days())
     |> assign(:new, new_form(socket))
     |> reset_import()
     |> assign(:import_result, nil)
     |> allow_upload(:redirects_csv,
       accept: ~w(.csv),
       max_entries: 1,
       max_file_size: @max_import_bytes,
       auto_upload: false
     )
     |> load_redirects()
     |> load_missed()}
  end

  # The active tab lives in the URL so a "here's what's 404ing" link is
  # shareable and survives a refresh.
  @impl true
  def handle_params(params, _uri, socket) do
    tab = if params["tab"] in @tabs, do: params["tab"], else: "redirects"
    {:noreply, assign(socket, :tab, tab)}
  end

  @impl true
  def handle_event("search", %{"q" => q}, socket) when is_binary(q) do
    {:noreply, socket |> assign(:search, q) |> load_redirects()}
  end

  # Prefill the form above with a 404'd path and send the admin to it. The
  # target still has to be chosen — Kiln redirects point at a *record*, so
  # there is nothing to guess.
  def handle_event("redirect_missed", %{"id" => id}, socket) when is_binary(id) do
    case Enum.find(socket.assigns.missed, &(&1.id == id)) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("That path is no longer listed."))}

      missed ->
        prefill = %{"path" => missed.path, "locale" => missed.locale, "slug" => ""}

        {:noreply,
         socket
         |> assign(:new, new_form(socket, prefill))
         |> push_patch(to: ~p"/editor/redirects")}
    end
  end

  def handle_event("dismiss_missed", %{"id" => id}, socket) when is_binary(id) do
    {:noreply, delete_missed(socket, id, gettext("Removed from the 404 list."))}
  end

  def handle_event("create", %{"redirect" => params}, socket) when is_map(params) do
    case create_redirect(params, socket) do
      {:ok, redirect} ->
        {:noreply,
         socket
         |> assign(:new, new_form(socket))
         |> load_redirects()
         # The path now resolves, so its 404 counter is answered work — clear
         # it rather than leaving a fixed row in the queue.
         |> clear_missed(redirect.path, redirect.locale)
         |> put_flash(:info, gettext("Redirect from %{path} created.", path: redirect.path))}

      {:error, form} ->
        {:noreply, socket |> assign(:new, form) |> flash_unshown_error(form)}
    end
  end

  def handle_event("validate_import", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket) when is_binary(ref),
    do: {:noreply, cancel_upload(socket, :redirects_csv, ref)}

  def handle_event("preview_import", _params, socket) do
    with :ok <- admin(socket),
         :ok <- upload_ready(socket),
         [result] <- consume_import(socket),
         {:ok, name, parsed} <- result,
         {:ok, rows} <-
           guarded(fn ->
             RedirectCSV.plan(parsed, socket.assigns.actor, socket.assigns.current_org)
           end) do
      {:noreply,
       socket
       |> assign(:import_result, nil)
       |> assign(:import_error, nil)
       |> assign(:import_file, name)
       |> assign(:import_parsed, parsed)
       |> assign(:import_preview, summarize(rows))}
    else
      :forbidden ->
        {:noreply, import_forbidden(socket)}

      [] ->
        {:noreply, assign(socket, :import_error, gettext("Choose a CSV file to preview."))}

      {:error, message} ->
        {:noreply, socket |> reset_import() |> assign(:import_error, message)}
    end
  end

  def handle_event("apply_import", _params, socket) do
    case {admin(socket), socket.assigns.import_parsed} do
      {:forbidden, _parsed} -> {:noreply, import_forbidden(socket)}
      {:ok, nil} -> {:noreply, socket}
      {:ok, parsed} -> {:noreply, apply_import(socket, parsed)}
    end
  end

  def handle_event("cancel_import", _params, socket),
    do: {:noreply, reset_import(socket)}

  def handle_event("delete", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket =
      with {:ok, redirect} <- CMS.get_redirect(id, actor: actor, tenant: org),
           :ok <- CMS.destroy_redirect(redirect, actor: actor, tenant: org) do
        socket |> load_redirects() |> put_flash(:info, gettext("Redirect deleted."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't delete that redirect."))
      end

    {:noreply, socket}
  end

  # --- import ---

  defp reset_import(socket) do
    socket
    |> assign(:import_error, nil)
    |> assign(:import_file, nil)
    |> assign(:import_parsed, nil)
    |> assign(:import_preview, nil)
  end

  # Re-checked on every import event: the socket outlives a role change.
  defp admin(socket) do
    case KilnCMSWeb.LiveUserAuth.effective_tier(socket) do
      :admin -> :ok
      _other -> :forbidden
    end
  end

  defp import_forbidden(socket) do
    socket
    |> reset_import()
    |> put_flash(:error, gettext("Only an admin can import redirects."))
  end

  # Consuming while an entry is still uploading, or was rejected (too large,
  # not a .csv), raises; the disabled button is only the UI's half of that.
  defp upload_ready(socket) do
    {_done, in_progress} = uploaded_entries(socket, :redirects_csv)

    if in_progress == [],
      do: :ok,
      else: {:error, gettext("Wait for the file to finish uploading, or choose another file.")}
  end

  # The plan's reads (and the import's, which plans again before its first
  # write) raise on a database failure; the page says so instead of crashing.
  # Rows are only written after the whole plan has been read.
  defp guarded(fun) do
    {:ok, fun.()}
  rescue
    error in [
      Ash.Error.Invalid,
      Ash.Error.Unknown,
      Ash.Error.Framework,
      DBConnection.ConnectionError
    ] ->
      KilnCMSWeb.AccessHold.raise_unreadable(error)
      Logger.warning("redirect import failed: " <> Exception.message(error))
      {:error, gettext("Couldn't read this site's redirects. Nothing was written; try again.")}
  end

  defp consume_import(socket) do
    consume_uploaded_entries(socket, :redirects_csv, fn %{path: path}, entry ->
      {:ok, read_import(path, entry.client_name)}
    end)
  end

  # Checked by content, not by the file's name. The path is the upload's own
  # temp file.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_import(path, name) do
    with {:ok, text} <- File.read(path),
         {:ok, parsed} <- RedirectCSV.parse(text) do
      {:ok, name, parsed}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _other -> {:error, gettext("That file could not be read.")}
    end
  end

  # What the screen shows: the counts, and the rows that change or are
  # refused (refusals first), capped. Unchanged rows are only counted.
  defp summarize(rows) do
    shown =
      rows
      |> Enum.reject(&(&1.status == :unchanged))
      |> Enum.sort_by(&{&1.status != :error, &1.row})

    %{
      counts: RedirectCSV.counts(rows),
      rows: Enum.take(shown, @preview_rows),
      hidden: max(length(shown) - @preview_rows, 0)
    }
  end

  # Plans the file again against the site as it is now, then writes. The
  # stored file is dropped either way; the result replaces the preview.
  defp apply_import(socket, parsed) do
    case guarded(fn ->
           RedirectCSV.import(parsed, socket.assigns.actor, socket.assigns.current_org)
         end) do
      {:ok, rows} -> applied(socket, rows)
      {:error, message} -> put_flash(socket, :error, message)
    end
  end

  defp applied(socket, rows) do
    result = summarize(rows)
    written = Enum.filter(rows, &(&1.status in [:create, :update]))

    socket
    |> reset_import()
    |> assign(:import_result, result)
    |> load_redirects()
    |> clear_missed_paths(written)
    |> put_flash(
      if(result.counts.error == 0, do: :info, else: :error),
      gettext("Import finished: %{created} added, %{updated} repointed, %{failed} refused.",
        created: result.counts.create,
        updated: result.counts.update,
        failed: result.counts.error
      )
    )
  end

  defp import_changes(%{counts: counts}), do: counts.create + counts.update

  # The imported paths now resolve, so their 404 counters are answered work,
  # as after a single create.
  defp clear_missed_paths(socket, rows) do
    Enum.reduce(rows, socket, &clear_missed(&2, &1.path, &1.locale))
  end

  defp status_label(:create), do: gettext("New")
  defp status_label(:update), do: gettext("Repoint")
  defp status_label(:unchanged), do: gettext("Unchanged")
  defp status_label(:error), do: gettext("Refused")

  defp status_variant(:create), do: "success"
  defp status_variant(:update), do: "info"
  defp status_variant(:unchanged), do: "neutral"
  defp status_variant(:error), do: "error"

  defp upload_error_text(:too_large), do: gettext("That file is larger than 1 MB.")
  defp upload_error_text(:not_accepted), do: gettext("Only a .csv file can be imported.")
  defp upload_error_text(:too_many_files), do: gettext("Choose one file.")
  defp upload_error_text(_other), do: gettext("That file could not be uploaded.")

  # --- data ---

  defp load_redirects(socket) do
    query =
      Redirect
      |> Ash.Query.sort(updated_at: :desc)
      |> Ash.Query.limit(@limit)
      |> filter_search(socket.assigns.search)

    redirects =
      Ash.read!(query, actor: socket.assigns.actor, tenant: socket.assigns.current_org)

    socket
    |> assign(:redirects, redirects)
    |> assign(:capped?, length(redirects) == @limit)
    |> assign(:targets, load_targets(redirects, socket))
  end

  defp filter_search(query, ""), do: query
  defp filter_search(query, q), do: Ash.Query.filter(query, contains(path, ^q))

  # Most-requested misses first (the `:top` read's sort) — the work queue.
  #
  # The total is counted separately rather than taken from `length(missed)`: the
  # list is a capped slice, so using it would report "100" for a table holding
  # 5000 — hiding exactly the backlog the tab exists to surface. One indexed
  # count against a table `MissedPath.max_paths/0` bounds is cheap.
  defp load_missed(socket) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]
    missed = CMS.list_missed_paths!(Keyword.put(opts, :query, limit: @missed_limit))

    socket
    |> assign(:missed, missed)
    |> assign(:missed_total, Ash.count!(MissedPath, opts))
  end

  defp delete_missed(socket, id, flash) do
    case destroy_missed(socket, id) do
      {:ok, socket} -> put_flash(socket, :info, flash)
      :error -> put_flash(socket, :error, gettext("Couldn't update the 404 list."))
    end
  end

  # Clear the counter a freshly-created redirect answers, if one was listed.
  # Best-effort and silent: the redirect is the point, its own flash says so,
  # and a surviving 404 row is harmless (it stops growing the moment the path
  # resolves).
  defp clear_missed(socket, path, locale) do
    case Enum.find(socket.assigns.missed, &(&1.path == path and &1.locale == locale)) do
      nil ->
        socket

      row ->
        case destroy_missed(socket, row.id) do
          {:ok, socket} -> socket
          :error -> socket
        end
    end
  end

  defp destroy_missed(socket, id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    with {:ok, row} <- CMS.get_missed_path(id, actor: actor, tenant: org),
         :ok <- CMS.destroy_missed_path(row, actor: actor, tenant: org) do
      {:ok, load_missed(socket)}
    else
      _ -> :error
    end
  end

  # Resolve every row's target in one read per content type: current path plus
  # whether it still resolves in delivery (published) — dead targets are the
  # prune candidates.
  #
  # Read as the acting user, not `authorize?: false` (#1309): the page is
  # admin-gated at mount, and `Checks.OrgAdmin` is that same tier, so the actor
  # read returns exactly what the bypass did. (`@actor` is the mount-time
  # struct, so this is not a re-check of the role — a platform admin demoted
  # mid-session keeps the tier until the socket ends; see LiveUserAuth.)
  defp load_targets(redirects, socket) do
    opts = [actor: socket.assigns.actor, tenant: socket.assigns.current_org]

    redirects
    |> Enum.group_by(& &1.target_type)
    |> Enum.flat_map(fn {type, rows} -> targets_for_type(type, rows, opts) end)
    |> Map.new()
  end

  defp targets_for_type(type, rows, opts) do
    case ContentTypes.get(type, opts[:tenant]) do
      nil ->
        Enum.map(rows, &{&1.id, nil})

      ct ->
        found = fetch_targets(ct, rows, opts)
        Enum.map(rows, &{&1.id, target_info(found[&1.target_id], ct)})
    end
  end

  defp fetch_targets(ct, rows, opts) do
    ids = rows |> Enum.map(& &1.target_id) |> Enum.uniq()

    Slugs.storage_resource(ct)
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :slug, :state])
    |> Ash.read!(opts)
    |> Map.new(&{&1.id, &1})
  end

  defp target_info(nil, _ct), do: nil

  defp target_info(record, ct),
    do: %{path: Slugs.public_path(ct, record.slug), live?: record.state == :published}

  # --- manual creation ---

  # The form is an AshPhoenix form on `Redirect.create` (#2763), so whatever
  # the resource refuses — an over-long path or locale, a missing value, a
  # refused write — comes back as `{:error, form}` and renders on its field
  # instead of raising out of the handler. The page's own checks (path shape,
  # target lookup, self-redirect) land on their fields the same way.
  #
  # `type` and `slug` are not inputs of the action: they pick the target, which
  # is submitted as `target_type`/`target_id`. AshPhoenix skips the unknown
  # keys and keeps them in the form's params, so the form re-renders with what
  # was typed.
  defp create_redirect(params, socket) do
    form = AshPhoenix.Form.validate(socket.assigns.new, params)
    locale = params["locale"] || I18n.default_locale()

    with {:ok, path} <- on_field(normalize_path(params["path"]), form, :path),
         {:ok, ct, record} <-
           on_field(find_target(params["type"], params["slug"], locale, socket), form, :slug),
         :ok <- on_field(not_self(path, ct, record), form, :path) do
      AshPhoenix.Form.submit(form,
        params:
          Map.merge(params, %{
            "path" => path,
            "locale" => locale,
            "target_type" => to_string(ct.type),
            "target_id" => record.id
          })
      )
    end
  end

  defp on_field({:error, message}, form, field) when is_binary(message) do
    error = Ash.Error.Changes.InvalidAttribute.exception(field: field, message: message)
    {:error, AshPhoenix.Form.add_error(form, error)}
  end

  defp on_field(ok, _form, _field), do: ok

  # Field errors render under their inputs. A refusal that names none of them
  # — a write the policy refused (the tier is re-read on every write, so an
  # admin demoted since mount lands here) or a failure without a field — would
  # otherwise leave the form unchanged and silent, so it gets a flash.
  @form_fields [:path, :locale, :type, :slug]

  defp flash_unshown_error(socket, form) do
    raw = AshPhoenix.Form.raw_errors(form)

    cond do
      Enum.any?(raw, &forbidden?/1) ->
        put_flash(socket, :error, gettext("You don't have permission to add redirects."))

      Enum.any?(AshPhoenix.Form.errors(form), fn {field, _} -> field in @form_fields end) ->
        socket

      true ->
        put_flash(socket, :error, gettext("Couldn't create that redirect."))
    end
  end

  defp forbidden?(error),
    do: match?(%Ash.Error.Forbidden{}, Ash.Error.to_error_class(error))

  defp new_form(socket, params \\ empty_new()) do
    Redirect
    |> AshPhoenix.Form.for_create(:create,
      actor: socket.assigns.actor,
      tenant: socket.assigns.current_org,
      as: "redirect",
      params: params
    )
    |> to_form()
  end

  defp normalize_path(nil), do: {:error, gettext("Enter a path starting with /.")}

  defp normalize_path(path) do
    case String.trim(path) do
      # The root itself: it would trim to "", which the resource refuses as a
      # missing path — say what to enter instead.
      "/" <> rest = trimmed ->
        if String.trim(rest, "/") == "",
          do: {:error, gettext("Enter a path starting with /.")},
          else: {:ok, String.trim_trailing(trimmed, "/")}

      _ ->
        {:error, gettext("The path must start with /.")}
    end
  end

  defp find_target(type, slug, locale, socket) do
    with ct when not is_nil(ct) <- ContentTypes.get(type, socket.assigns.current_org),
         slug when slug not in [nil, ""] <- slug && String.trim(slug),
         {:ok, %{} = record} <- fetch_target(ct, slug, locale, socket) do
      {:ok, ct, record}
    else
      _ ->
        {:error,
         gettext("No %{type} with that slug and locale exists — check the target.", type: type)}
    end
  end

  # Any workflow state: a redirect at a draft target simply starts resolving
  # once the draft publishes.
  #
  # Actor read, not `authorize?: false` — same reasoning as `load_targets/2`
  # (and `MenuLive.fetch_target/3`): the admin bypass reads identically, and
  # nobody below admin reaches this handler.
  defp fetch_target(ct, slug, locale, socket) do
    query =
      Slugs.storage_resource(ct)
      |> Ash.Query.filter(slug == ^slug and locale == ^locale)
      |> Ash.Query.select([:id, :slug, :state])

    query =
      case ct do
        %{source: :dynamic, definition: definition} ->
          Ash.Query.filter(query, type_definition_id == ^definition.id)

        _compiled ->
          query
      end

    # Not the bang read (#2763): an input the lookup refuses is a target that
    # can't be found, not a crash.
    Ash.read_one(query, actor: socket.assigns.actor, tenant: socket.assigns.current_org)
  end

  defp not_self(path, ct, record) do
    if Slugs.public_path(ct, record.slug) == path,
      do: {:error, gettext("That path is already the target's own URL.")},
      else: :ok
  end

  defp empty_new, do: %{"path" => "", "locale" => I18n.default_locale(), "slug" => ""}

  # Module attributes aren't reachable from `~H` (`@limit` there means
  # `assigns.limit`), so the template reads this instead.
  defp limit, do: @limit

  defp tab_path("redirects"), do: ~p"/editor/redirects"
  defp tab_path(tab), do: ~p"/editor/redirects?#{[tab: tab]}"

  defp type_options(org), do: ContentTypes.options(org)

  defp locale_options, do: I18n.locales()

  defp stamp(nil), do: "—"
  defp stamp(datetime), do: Calendar.strftime(datetime, "%Y-%m-%d %H:%M")

  attr :counts, :map, required: true

  defp import_counts(assigns) do
    ~H"""
    <p class="text-sm" aria-live="polite">
      {gettext("%{create} new, %{update} repointed, %{unchanged} unchanged, %{error} refused.",
        create: @counts.create,
        update: @counts.update,
        unchanged: @counts.unchanged,
        error: @counts.error
      )}
    </p>
    """
  end

  attr :preview, :map, required: true

  defp import_rows(assigns) do
    ~H"""
    <div :if={@preview.rows != []} class="overflow-x-auto">
      <table class="table">
        <thead>
          <tr>
            <th>{gettext("Row")}</th>
            <th>{gettext("From")}</th>
            <th>{gettext("Locale")}</th>
            <th>{gettext("Target")}</th>
            <th>{gettext("Result")}</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={row <- @preview.rows} id={"import-row-#{row.row}"}>
            <td class="tabular-nums text-xs text-base-content/70">{row.row}</td>
            <td class="font-mono text-xs">{row.path}</td>
            <td>{row.locale}</td>
            <td class="text-xs">
              <span :if={row.target_type != ""}>{row.target_type}/</span><span class="font-mono">{row.target_slug}</span>
            </td>
            <td class="text-xs">
              <.badge variant={status_variant(row.status)}>{status_label(row.status)}</.badge>
              <span :if={row.error} class="ml-1">{row.error}</span>
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    <p :if={@preview.hidden > 0} class="text-xs text-base-content/70">
      {gettext("…and %{count} more rows not shown.", count: @preview.hidden)}
    </p>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:redirects}
    >
      <.header>
        {gettext("Redirects")}
        <:subtitle>
          {gettext(
            "301s from retired URLs. Rows appear automatically when a published slug is renamed; add manual ones for legacy paths. Destinations follow the target record's current URL."
          )}
        </:subtitle>
      </.header>

      <div class="mt-6 flex gap-2 border-b border-base-content/10" role="tablist">
        <.link
          :for={
            {tab, label} <- [
              {"redirects", gettext("Redirects")},
              {"404s", gettext("404s (%{count})", count: @missed_total)}
            ]
          }
          patch={tab_path(tab)}
          role="tab"
          aria-selected={to_string(@tab == tab)}
          class={[
            "-mb-px border-b-2 px-3 py-2 text-sm font-medium",
            (@tab == tab && "border-primary text-primary-ink") ||
              "border-transparent text-base-content/70 hover:text-base-content"
          ]}
        >
          {label}
        </.link>
      </div>

      <div :if={@tab == "404s"}>
        <p class="mt-4 text-sm text-base-content/70">
          {gettext(
            "Paths visitors asked for that nothing on the site could serve, most-requested first. Counters only — no IPs, no user agents. Rows are dropped %{days} days after they were last hit, and common vulnerability probing — dotfiles, scanner roots, script and asset extensions — is filtered out before it is recorded.",
            days: @missed_retention_days
          )}
        </p>

        <.empty_state
          :if={@missed == []}
          icon="hero-magnifying-glass"
          title={gettext("No 404s recorded")}
        >
          {gettext("Nothing has asked for a URL this site can't serve.")}
        </.empty_state>

        <p :if={@missed_total > length(@missed)} class="mt-2 text-xs text-base-content/70">
          {gettext("Showing the %{count} most-requested of %{total}.",
            count: length(@missed),
            total: @missed_total
          )}
        </p>

        <div :if={@missed != []} class="mt-4 overflow-x-auto">
          <table class="table">
            <thead>
              <tr>
                <th>{gettext("Path")}</th>
                <th>{gettext("Locale")}</th>
                <th>{gettext("Hits")}</th>
                <th>{gettext("First seen")}</th>
                <th>{gettext("Last seen")}</th>
                <th></th>
              </tr>
            </thead>
            <tbody>
              <tr :for={missed <- @missed}>
                <td class="font-mono text-xs">{missed.path}</td>
                <td>{missed.locale}</td>
                <td class="tabular-nums">{missed.count}</td>
                <td class="text-xs text-base-content/70">{stamp(missed.inserted_at)}</td>
                <td class="text-xs text-base-content/70">{stamp(missed.last_seen_at)}</td>
                <td class="text-right whitespace-nowrap">
                  <button
                    type="button"
                    phx-click="redirect_missed"
                    phx-value-id={missed.id}
                    aria-label={gettext("Create redirect for %{path}", path: missed.path)}
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Create redirect")} <span aria-hidden="true">&rarr;</span>
                  </button>
                  <button
                    type="button"
                    phx-click="dismiss_missed"
                    phx-value-id={missed.id}
                    data-confirm={
                      gettext("Remove this path from the list? It returns if it's hit again.")
                    }
                    data-confirm-action={gettext("Remove path")}
                    data-confirm-danger
                    aria-label={gettext("Remove %{path} from the 404 list", path: missed.path)}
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

      <div :if={@tab == "redirects"} class="card card-pad mt-6">
        <h2 class="text-sm font-medium">{gettext("Add a manual redirect")}</h2>
        <.form
          for={@new}
          id="new-redirect-form"
          phx-submit="create"
          class="mt-3 grid gap-3 sm:grid-cols-5"
        >
          <div class="sm:col-span-2">
            <.input
              field={@new[:path]}
              label={gettext("From path")}
              placeholder="/2019/05/old-post"
            />
          </div>
          <.input
            field={@new[:locale]}
            type="select"
            label={gettext("Locale")}
            options={locale_options()}
          />
          <.input
            field={@new[:type]}
            type="select"
            label={gettext("Target type")}
            options={type_options(@current_org)}
          />
          <.input field={@new[:slug]} label={gettext("Target slug")} placeholder="my-page" />
          <div class="sm:col-span-5">
            <.button variant="primary" size="sm">{gettext("Add redirect")}</.button>
            <span class="ml-2 text-xs text-base-content/70">
              {gettext("A draft target starts redirecting once it's published.")}
            </span>
          </div>
        </.form>
      </div>

      <section :if={@tab == "redirects"} id="redirect-import" class="card card-pad mt-6 space-y-4">
        <div class="flex flex-wrap items-start justify-between gap-3">
          <div>
            <h2 class="text-sm font-medium">{gettext("Import and export")}</h2>
            <p class="mt-1 text-xs text-base-content/70">
              {gettext(
                "A CSV with the columns path, locale, target_type and target_slug. Importing adds or repoints redirects and never deletes one; you see what it would do before anything is written."
              )}
            </p>
          </div>
          <a
            id="redirect-export"
            href={~p"/editor/redirects/export.csv"}
            download
            class="btn btn-sm btn-default"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            {gettext("Export CSV")}
          </a>
        </div>

        <form
          id="redirect-import-form"
          phx-change="validate_import"
          phx-submit="preview_import"
          class="space-y-2"
        >
          <label for={@uploads.redirects_csv.ref} class="block text-sm font-medium">
            {gettext("Redirects file (.csv, up to 1 MB and %{max} rows)",
              max: RedirectCSV.max_rows()
            )}
          </label>
          <div class="flex flex-wrap items-center gap-3">
            <.live_file_input upload={@uploads.redirects_csv} class="block text-sm" />
            <button
              type="submit"
              class="btn btn-sm btn-default"
              disabled={
                !Enum.any?(@uploads.redirects_csv.entries) or
                  Enum.any?(@uploads.redirects_csv.entries, &(!&1.valid?))
              }
            >
              {gettext("Preview import")}
            </button>
          </div>
          <ul :if={@uploads.redirects_csv.entries != []} class="space-y-1">
            <li
              :for={entry <- @uploads.redirects_csv.entries}
              class="flex flex-wrap items-center gap-2 text-sm"
            >
              <span class="min-w-0 truncate">{entry.client_name}</span>
              <span :for={err <- upload_errors(@uploads.redirects_csv, entry)} class="text-error">
                {upload_error_text(err)}
              </span>
              <button
                type="button"
                phx-click="cancel_upload"
                phx-value-ref={entry.ref}
                class="underline"
              >
                {gettext("Remove")}
              </button>
            </li>
          </ul>
          <p :for={err <- upload_errors(@uploads.redirects_csv)} class="text-sm text-error">
            {upload_error_text(err)}
          </p>
          <p :if={@import_error} id="redirect-import-error" class="text-sm text-error" role="alert">
            {@import_error}
          </p>
        </form>

        <div :if={@import_preview} id="redirect-import-preview" class="space-y-3">
          <h3 class="text-sm font-medium">
            {gettext("Preview")}
            <span class="font-normal text-base-content/70">— {@import_file}</span>
          </h3>
          <.import_counts counts={@import_preview.counts} />
          <.import_rows preview={@import_preview} />
          <div class="flex flex-wrap items-center gap-3">
            <.button
              :if={import_changes(@import_preview) > 0}
              id="redirect-import-apply"
              type="button"
              variant="primary"
              size="sm"
              phx-click="apply_import"
              phx-disable-with={gettext("Importing…")}
            >
              {ngettext(
                "Import 1 redirect",
                "Import %{count} redirects",
                import_changes(@import_preview)
              )}
            </.button>
            <.button type="button" variant="ghost" size="sm" phx-click="cancel_import">
              {gettext("Cancel")}
            </.button>
            <span
              :if={@import_preview.counts.error > 0 and import_changes(@import_preview) > 0}
              class="text-xs text-base-content/70"
            >
              {gettext("Refused rows are skipped; the others are written.")}
            </span>
          </div>
        </div>

        <div :if={@import_result} id="redirect-import-result" class="space-y-3">
          <h3 class="text-sm font-medium">{gettext("Last import")}</h3>
          <.import_counts counts={@import_result.counts} />
          <.import_rows preview={@import_result} />
        </div>
      </section>

      <div :if={@tab == "redirects"} class="mt-6 flex items-center justify-between gap-4">
        <form id="redirect-search" phx-change="search" class="flex-1" onsubmit="return false;">
          <.input
            type="text"
            name="q"
            value={@search}
            placeholder={gettext("Filter by path…")}
            phx-debounce="300"
          />
        </form>
        <p :if={@capped?} class="text-xs text-base-content/70">
          {gettext("Showing the %{count} most recent — narrow with the filter.", count: limit())}
        </p>
      </div>

      <.empty_state
        :if={@tab == "redirects" and @redirects == []}
        icon="hero-arrow-uturn-right"
        title={gettext("No redirects")}
      >
        {gettext("Renaming a published slug records one automatically.")}
      </.empty_state>

      <div :if={@tab == "redirects" and @redirects != []} class="mt-4 overflow-x-auto">
        <table class="table">
          <thead>
            <tr>
              <th>{gettext("From")}</th>
              <th>{gettext("Locale")}</th>
              <th>{gettext("To (current)")}</th>
              <th>{gettext("Updated")}</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :for={redirect <- @redirects}>
              <td class="font-mono text-xs">{redirect.path}</td>
              <td>{redirect.locale}</td>
              <td>
                <%= case @targets[redirect.id] do %>
                  <% %{path: path, live?: true} -> %>
                    <a href={path} target="_blank" rel="noopener" class="link font-mono text-xs">
                      {path}
                    </a>
                    <span class="ml-1 text-xs text-base-content/70">({redirect.target_type})</span>
                  <% %{path: path, live?: false} -> %>
                    <span class="font-mono text-xs">{path}</span>
                    <.badge variant="warning">{gettext("unpublished")}</.badge>
                  <% _ -> %>
                    <.badge variant="error">{gettext("target missing")}</.badge>
                <% end %>
              </td>
              <td class="text-xs text-base-content/70">{stamp(redirect.updated_at)}</td>
              <td class="text-right">
                <button
                  type="button"
                  phx-click="delete"
                  phx-value-id={redirect.id}
                  data-confirm={gettext("Delete this redirect? The old URL will 404.")}
                  data-confirm-action={gettext("Delete redirect")}
                  data-confirm-danger
                  aria-label={gettext("Delete redirect from %{path}", path: redirect.path)}
                  class="btn btn-sm btn-ghost text-base-content/70 hover:text-error"
                >
                  <.icon name="hero-trash" class="size-4" />
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.console>
    """
  end
end
