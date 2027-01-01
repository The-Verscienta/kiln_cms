defmodule KilnCMSWeb.TypeDefinitionLive do
  @moduledoc """
  Content types (`/editor/types`) — admin-defined **dynamic content types**
  (decision D17, `docs/dynamic-content-types-plan.md`). An admin names a type
  ("Recipe"), and its schema is then built from custom fields on
  `/editor/fields`. Admin-only, mirroring the `TypeDefinition` policy.

  Types are archived, never hard-deleted: an archived type stops resolving but
  its entries and field definitions survive, and it can be restored here.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.DefaultPathSegment

  @impl true
  def mount(_params, _session, socket) do
    actor = socket.assigns.current_user
    org = socket.assigns.current_org

    {:ok,
     socket
     |> assign(:actor, actor)
     # The root layout's title tag reads this assign; passing it only to the
     # console layout left the browser tab titled plain "KilnCMS" (#1773,
     # WCAG 2.4.2).
     |> assign(:page_title, gettext("Content types"))
     |> assign(:edit, nil)
     |> assign(:form, create_form(actor, org))
     |> assign(:segment_edited?, false)
     |> load_definitions()}
  end

  # --- create ----------------------------------------------------------------

  # The URL segment follows the machine name as it is typed (#1816) until the
  # admin edits the segment themselves; clearing it hands it back. Without the
  # flag, the first suggestion came back in the next change event as if typed,
  # and froze there — a typo corrected in the machine name stayed in the URL.
  @impl true
  def handle_event("validate", %{"type_definition" => params} = event, socket)
      when is_map(params) do
    edited? = segment_edited?(event["_target"], params, socket.assigns.segment_edited?)
    params = if edited?, do: params, else: suggest_segment(params)

    {:noreply,
     socket
     |> assign(:form, AshPhoenix.Form.validate(socket.assigns.form, params))
     |> assign(:segment_edited?, edited?)}
  end

  def handle_event("create", %{"type_definition" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.form, params: params) do
      {:ok, definition} ->
        # Straight on to its fields, with the new type already ticked (#1817):
        # a type with no fields has nothing for an author to fill in.
        {:noreply,
         socket
         |> put_flash(:info, gettext("Content type created. Now add its fields."))
         |> push_navigate(to: ~p"/editor/fields?#{[type: "def:#{definition.id}"]}")}

      {:error, form} ->
        {:noreply, assign(socket, :form, form)}
    end
  end

  # --- inline edit -------------------------------------------------------------

  # The id comes from a row rendered earlier: another admin may have deleted
  # it since (#2764). Refresh the list rather than crash on the stale row.
  def handle_event("edit", %{"id" => id}, socket) when is_binary(id) do
    %{actor: actor, current_org: org} = socket.assigns

    socket =
      case CMS.get_type_definition(id, actor: actor, tenant: org) do
        {:ok, definition} ->
          assign(socket, :edit, %{id: id, form: edit_form(definition, actor, org)})

        {:error, _error} ->
          socket
          |> assign(:edit, nil)
          |> load_definitions()
          |> put_flash(:error, gettext("That content type no longer exists."))
      end

    {:noreply, socket}
  end

  def handle_event("cancel_edit", _params, socket), do: {:noreply, assign(socket, :edit, nil)}

  # The form is already closed: the second submit of a double click, or a
  # change event that was on its way when the first one saved.
  def handle_event(event, _params, %{assigns: %{edit: nil}} = socket)
      when event in ["validate_edit", "save_edit"],
      do: {:noreply, socket}

  def handle_event("validate_edit", %{"type_definition" => params}, socket) when is_map(params) do
    edit = %{
      socket.assigns.edit
      | form: AshPhoenix.Form.validate(socket.assigns.edit.form, params)
    }

    {:noreply, assign(socket, :edit, edit)}
  end

  def handle_event("save_edit", %{"type_definition" => params}, socket) when is_map(params) do
    case AshPhoenix.Form.submit(socket.assigns.edit.form, params: params) do
      {:ok, _definition} ->
        {:noreply,
         socket |> assign(:edit, nil) |> load_definitions() |> put_flash(:info, gettext("Saved."))}

      {:error, form} ->
        if stale?(form),
          do: {:noreply, close_stale_edit(socket)},
          else: {:noreply, assign(socket, :edit, %{socket.assigns.edit | form: form})}
    end
  end

  # --- archive / restore -------------------------------------------------------

  def handle_event("archive", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket =
      with {:ok, definition} <- CMS.get_type_definition(id, actor: actor, tenant: org),
           :ok <- CMS.destroy_type_definition(definition, actor: actor, tenant: org) do
        socket |> load_definitions() |> put_flash(:info, gettext("Content type archived."))
      else
        _ -> put_flash(socket, :error, gettext("Couldn't archive that content type."))
      end

    {:noreply, assign(socket, :edit, nil)}
  end

  def handle_event("restore", %{"id" => id}, socket) when is_binary(id) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket =
      with {:ok, definition} <- get_archived(id, actor, org),
           {:ok, _} <- CMS.restore_type_definition(definition, actor: actor, tenant: org) do
        socket |> load_definitions() |> put_flash(:info, gettext("Content type restored."))
      else
        # Someone may have restored it meanwhile: show the list as it is now.
        _ ->
          socket
          |> load_definitions()
          |> put_flash(:error, gettext("Couldn't restore that content type."))
      end

    {:noreply, socket}
  end

  # --- data --------------------------------------------------------------------

  defp load_definitions(socket) do
    actor = socket.assigns.actor
    org = socket.assigns.current_org

    socket
    |> assign(
      :definitions,
      CMS.list_type_definitions!(actor: actor, tenant: org, load: [:field_definitions])
    )
    |> assign(:archived, CMS.list_archived_type_definitions!(actor: actor, tenant: org))
  end

  # A pattern the form edits is no longer the one it was opened on (a field
  # rename moved it, or another admin saved:
  # `Changes.AttributesUnchangedSinceRead`), or the row is gone. No save of the
  # form can go through.
  defp stale?(form) do
    form
    |> AshPhoenix.Form.raw_errors(for_path: :all)
    |> Map.values()
    |> List.flatten()
    |> Enum.any?(&match?(%Ash.Error.Changes.StaleRecord{}, &1))
  end

  defp close_stale_edit(socket) do
    socket
    |> assign(:edit, nil)
    |> load_definitions()
    |> put_flash(
      :error,
      gettext(
        "Someone else changed this content type while you were editing it, so nothing was changed. Open it again to see how it is now."
      )
    )
  end

  # The default reads exclude archived rows (AshArchival), so restore has to
  # find its record through the `:archived` read.
  defp get_archived(id, actor, org) do
    case Enum.find(
           CMS.list_archived_type_definitions!(actor: actor, tenant: org),
           &(&1.id == id)
         ) do
      nil -> :error
      definition -> {:ok, definition}
    end
  end

  defp create_form(actor, org),
    do:
      KilnCMS.CMS.TypeDefinition
      |> AshPhoenix.Form.for_create(:create, actor: actor, tenant: org, as: "type_definition")
      |> to_form()

  defp edit_form(definition, actor, org) do
    definition
    # A distinct `id` keeps the inputs' DOM ids (`edit_type_definition_label`)
    # apart from the new-type form's, which is on the page at the same time.
    |> AshPhoenix.Form.for_update(:update,
      actor: actor,
      tenant: org,
      as: "type_definition",
      id: "edit_type_definition"
    )
    |> to_form()
  end

  defp segment_edited?(["type_definition", "path_segment"], params, _edited?),
    do: not blank?(params["path_segment"])

  defp segment_edited?(_target, _params, edited?), do: edited?

  defp suggest_segment(params),
    do: Map.put(params, "path_segment", DefaultPathSegment.for_name(params["name"]))

  defp blank?(value), do: value in [nil, ""]

  defp editing?(nil, _id), do: false
  defp editing?(%{id: id}, id), do: true
  defp editing?(_edit, _id), do: false

  # --- render ------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:types}
    >
      <div class="space-y-8">
        <div>
          <Layouts.console_crumb
            current_user={@current_user}
            current_org={@current_org}
            active={:types}
          />
          <h1 class="mt-1 text-2xl font-semibold">{gettext("Content types")}</h1>
          <p class="text-sm text-base-content/70">
            {gettext(
              "Define a new content type without a code change, then add its fields under Custom fields. Built-in types (pages, posts) are defined in code and don't appear here."
            )}
          </p>
        </div>

        <section class="space-y-4">
          <h2 class="text-lg font-medium">{gettext("New content type")}</h2>
          <.form
            for={@form}
            id="new-type-form"
            phx-change="validate"
            phx-submit="create"
            class="card card-pad grid gap-4 sm:grid-cols-2"
          >
            <.input field={@form[:label]} label={gettext("Name")} placeholder="Recipe" />
            <.input
              field={@form[:plural_label]}
              label={gettext("Plural name")}
              placeholder="Recipes"
            />
            <.input
              field={@form[:name]}
              label={gettext("Machine name")}
              placeholder="recipe"
            />
            <.input
              field={@form[:path_segment]}
              label={gettext("URL segment")}
              hint={gettext("Filled in from the machine name until you change it.")}
              placeholder="recipes"
            />
            <div class="sm:col-span-2">
              <.input field={@form[:description]} label={gettext("Description")} />
            </div>
            <div class="sm:col-span-2">
              <.input
                field={@form[:slug_pattern]}
                label={gettext("Slug pattern (optional)")}
                placeholder="[yyyy]-[mm]-[title]"
              />
              <p class="mt-1 text-xs text-base-content/70">
                {gettext(
                  "Tokens: %{tokens}, [field:<name>]. Composes the last URL segment; blank = derive from the SEO keyphrase or title.",
                  tokens: Enum.map_join(KilnCMS.Slug.Pattern.tokens(), ", ", &"[#{&1}]")
                )}
              </p>
            </div>
            <div class="sm:col-span-2">
              <.input
                field={@form[:title_template]}
                label={gettext("Title template (optional)")}
                placeholder="{{ field.last_name }}, {{ field.first_name }}"
              />
              <p class="mt-1 text-xs text-base-content/70">
                {gettext(
                  "Builds each record's title from its fields when it is saved, so editors don't type one. Use {{ field.<name> }}; the title and slug can't be read. Blank = titles are typed by hand."
                )}
              </p>
            </div>
            <div class="sm:col-span-2">
              <.input
                field={@form[:alias_pattern]}
                label={gettext("Path alias pattern (optional)")}
                placeholder="/products/shoes/size/[field:size]"
              />
              <p class="mt-1 text-xs text-base-content/70">
                {gettext(
                  "Auto-fills each entry's multi-segment canonical URL. Same tokens plus [slug]; segments that expand empty drop out. Blank = flat URLs."
                )}
              </p>
            </div>
            <div class="sm:col-span-2">
              <.input
                field={@form[:seo_title_pattern]}
                label={gettext("Default SEO title (optional)")}
                placeholder="[category]: [title]"
              />
              <p class="mt-1 text-xs text-base-content/70">
                {gettext(
                  "Tokens: %{tokens}, [field:<name>]. Used only where an entry leaves its own SEO title blank — nothing is written to the entry, so editing this re-titles those entries immediately.",
                  tokens: Enum.map_join(KilnCMS.Seo.Pattern.tokens(), ", ", &"[#{&1}]")
                )}
              </p>
            </div>
            <div class="sm:col-span-2">
              <.input
                field={@form[:seo_description_pattern]}
                label={gettext("Default SEO description (optional)")}
                placeholder="[excerpt]"
              />
              <p class="mt-1 text-xs text-base-content/70">
                {gettext(
                  "Same tokens. Used only where an entry leaves its own meta description blank."
                )}
              </p>
            </div>
            <.input
              field={@form[:schema_org_type]}
              type="select"
              label={gettext("schema.org type (structured data)")}
              options={KilnCMS.Firing.SchemaOrg.types()}
            />
            <label class="flex items-center gap-2 text-sm">
              <input type="hidden" name="type_definition[has_excerpt]" value="false" />
              <input
                type="checkbox"
                name="type_definition[has_excerpt]"
                value="true"
                checked={@form[:has_excerpt].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Has an excerpt (for listings and feeds)")}
            </label>
            <label class="flex items-center gap-2 text-sm">
              <input type="hidden" name="type_definition[has_published_feed]" value="false" />
              <input
                type="checkbox"
                name="type_definition[has_published_feed]"
                value="true"
                checked={@form[:has_published_feed].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("Has a public index of published entries")}
            </label>
            <label class="flex items-center gap-2 text-sm">
              <input type="hidden" name="type_definition[noindex_default]" value="false" />
              <input
                type="checkbox"
                name="type_definition[noindex_default]"
                value="true"
                checked={@form[:noindex_default].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("New entries are hidden from search engines (noindex)")}
            </label>
            <label class="flex items-center gap-2 text-sm">
              <input type="hidden" name="type_definition[nofollow_default]" value="false" />
              <input
                type="checkbox"
                name="type_definition[nofollow_default]"
                value="true"
                checked={@form[:nofollow_default].value in [true, "true"]}
                class="size-4 rounded border border-base-content/30 accent-primary"
              />
              {gettext("New entries tell search engines not to follow links (nofollow)")}
            </label>
            <div class="sm:col-span-2">
              <.button type="submit" variant="primary">{gettext("Create content type")}</.button>
            </div>
          </.form>
        </section>

        <section class="space-y-3">
          <h2 class="text-lg font-medium">{gettext("Defined types")}</h2>

          <.empty_state
            :if={@definitions == []}
            icon="hero-cube"
            title={gettext("No custom content types yet")}
          >
            {gettext("Create a type above to extend what authors can publish.")}
          </.empty_state>

          <ul
            :if={@definitions != []}
            class="card divide-y divide-base-content/10 overflow-hidden"
          >
            <li :for={definition <- @definitions} id={"type-#{definition.id}"} class="p-4">
              <div
                :if={!editing?(@edit, definition.id)}
                class="flex items-start justify-between gap-4"
              >
                <div class="min-w-0 space-y-1">
                  <div class="flex items-center gap-2">
                    <span class="font-medium">{definition.label}</span>
                    <code class="text-xs text-base-content/70">{definition.name}</code>
                    <span class="rounded bg-base-200 px-1.5 py-0.5 text-xs text-base-content/70">
                      /{definition.path_segment}
                    </span>
                  </div>
                  <p :if={definition.description} class="text-xs text-base-content/70">
                    {definition.description}
                  </p>
                  <p class="text-xs text-base-content/70">
                    {ngettext(
                      "%{count} field",
                      "%{count} fields",
                      length(definition.field_definitions)
                    )} &middot;
                    <.link
                      navigate={~p"/editor/fields?#{[type: "def:#{definition.id}"]}"}
                      class="hover:underline"
                    >
                      {gettext("Manage fields")}
                    </.link>
                  </p>
                </div>
                <div class="flex shrink-0 items-center gap-1">
                  <button
                    type="button"
                    phx-click="edit"
                    phx-value-id={definition.id}
                    class="btn btn-sm btn-default"
                  >
                    {gettext("Edit")}
                  </button>
                  <button
                    type="button"
                    phx-click="archive"
                    phx-value-id={definition.id}
                    data-confirm={
                      gettext(
                        "Archive this content type? Its entries stop being served but are kept, and you can restore it later."
                      )
                    }
                    data-confirm-action={gettext("Archive")}
                    data-confirm-danger
                    aria-label={gettext("Archive content type")}
                    class="btn btn-sm btn-ghost hover:text-error"
                  >
                    <.icon name="hero-archive-box" class="size-4" />
                  </button>
                </div>
              </div>

              <.form
                :if={editing?(@edit, definition.id)}
                for={@edit.form}
                id={"edit-type-#{definition.id}"}
                phx-change="validate_edit"
                phx-submit="save_edit"
                class="grid gap-4 sm:grid-cols-2"
              >
                <.input field={@edit.form[:label]} label={gettext("Name")} />
                <.input field={@edit.form[:plural_label]} label={gettext("Plural name")} />
                <.input field={@edit.form[:path_segment]} label={gettext("URL segment")} />
                <.input field={@edit.form[:description]} label={gettext("Description")} />
                <.input
                  field={@edit.form[:slug_pattern]}
                  label={gettext("Slug pattern (optional)")}
                  placeholder="[yyyy]-[mm]-[title]"
                />
                <div class="sm:col-span-2">
                  <.input
                    field={@edit.form[:title_template]}
                    label={gettext("Title template (optional)")}
                    placeholder="{{ field.last_name }}, {{ field.first_name }}"
                  />
                  <p class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Builds each record's title from its fields when it is saved, so editors don't type one. Use {{ field.<name> }}; the title and slug can't be read. Blank = titles are typed by hand."
                    )}
                  </p>
                </div>
                <.input
                  field={@edit.form[:alias_pattern]}
                  label={gettext("Path alias pattern (optional)")}
                  placeholder="/products/shoes/size/[field:size]"
                />
                <div class="sm:col-span-2">
                  <.input
                    field={@edit.form[:seo_title_pattern]}
                    label={gettext("Default SEO title (optional)")}
                    placeholder="[category]: [title]"
                  />
                  <p class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Tokens: %{tokens}, [field:<name>]. Used only where an entry leaves its own SEO title blank — nothing is written to the entry, so editing this re-titles those entries immediately.",
                      tokens: Enum.map_join(KilnCMS.Seo.Pattern.tokens(), ", ", &"[#{&1}]")
                    )}
                  </p>
                </div>
                <div class="sm:col-span-2">
                  <.input
                    field={@edit.form[:seo_description_pattern]}
                    label={gettext("Default SEO description (optional)")}
                    placeholder="[excerpt]"
                  />
                  <p class="mt-1 text-xs text-base-content/70">
                    {gettext(
                      "Same tokens. Used only where an entry leaves its own meta description blank."
                    )}
                  </p>
                </div>
                <.input
                  field={@edit.form[:schema_org_type]}
                  type="select"
                  label={gettext("schema.org type")}
                  options={KilnCMS.Firing.SchemaOrg.types()}
                />
                <label class="flex items-center gap-2 text-sm">
                  <input type="hidden" name="type_definition[has_excerpt]" value="false" />
                  <input
                    type="checkbox"
                    name="type_definition[has_excerpt]"
                    value="true"
                    checked={@edit.form[:has_excerpt].value in [true, "true"]}
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("Has an excerpt")}
                </label>
                <label class="flex items-center gap-2 text-sm">
                  <input type="hidden" name="type_definition[has_published_feed]" value="false" />
                  <input
                    type="checkbox"
                    name="type_definition[has_published_feed]"
                    value="true"
                    checked={@edit.form[:has_published_feed].value in [true, "true"]}
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("Has a public index")}
                </label>
                <label class="flex items-center gap-2 text-sm">
                  <input type="hidden" name="type_definition[noindex_default]" value="false" />
                  <input
                    type="checkbox"
                    name="type_definition[noindex_default]"
                    value="true"
                    checked={@edit.form[:noindex_default].value in [true, "true"]}
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("New entries are hidden from search engines (noindex)")}
                </label>
                <label class="flex items-center gap-2 text-sm">
                  <input type="hidden" name="type_definition[nofollow_default]" value="false" />
                  <input
                    type="checkbox"
                    name="type_definition[nofollow_default]"
                    value="true"
                    checked={@edit.form[:nofollow_default].value in [true, "true"]}
                    class="size-4 rounded border border-base-content/30 accent-primary"
                  />
                  {gettext("New entries tell search engines not to follow links (nofollow)")}
                </label>
                <div class="flex gap-2 sm:col-span-2">
                  <.button type="submit" variant="primary">{gettext("Save")}</.button>
                  <button
                    type="button"
                    phx-click="cancel_edit"
                    class="btn btn-default"
                  >
                    {gettext("Cancel")}
                  </button>
                </div>
              </.form>
            </li>
          </ul>
        </section>

        <section :if={@archived != []} class="space-y-3">
          <h2 class="text-lg font-medium">{gettext("Archived types")}</h2>
          <ul class="card divide-y divide-base-content/10 overflow-hidden">
            <li
              :for={definition <- @archived}
              id={"archived-type-#{definition.id}"}
              class="flex items-center justify-between gap-4 p-4"
            >
              <div class="flex items-center gap-2">
                <span class="font-medium text-base-content/70">{definition.label}</span>
                <code class="text-xs text-base-content/70">{definition.name}</code>
              </div>
              <button
                type="button"
                phx-click="restore"
                phx-value-id={definition.id}
                class="btn btn-sm btn-default"
              >
                {gettext("Restore")}
              </button>
            </li>
          </ul>
        </section>
      </div>
    </Layouts.console>
    """
  end
end
