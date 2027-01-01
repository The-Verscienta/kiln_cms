defmodule KilnCMSWeb.WebhookLive.ReadbackTargets do
  @moduledoc """
  The page addresses approved for read-back checks (#3951), under their endpoint
  on `/editor/webhooks`: the list, and the one form that adds or edits one.

  Markup only. `KilnCMSWeb.WebhookLive` handles the events, and every one of
  them acts as the signed-in admin on this site, whatever was drawn here.
  """
  use KilnCMSWeb, :html

  alias KilnCMS.CMS.ReadbackTarget

  # The events a check can follow: without one of them that change reaches the
  # endpoint unannounced, and nobody looks.
  @checked_verbs ~w(published updated unpublished deleted restored)

  attr :endpoint, :map, required: true
  attr :name, :string, required: true, doc: "the endpoint's name in labels: its URL, masked"
  attr :targets, :list, required: true, doc: "this endpoint's `ReadbackTarget`s"
  attr :types, :list, required: true, doc: "`{label, name}` of the site's content types"

  attr :edit, :any,
    required: true,
    doc: "nil, or `%{endpoint_id:, target_id:, opening:, form:}` while a form is open on the page"

  def readback_targets(assigns) do
    assigns =
      assigns
      |> assign(:editing, editing(assigns.edit, assigns.endpoint))
      |> assign(:free_types, free_types(assigns.types, assigns.targets))

    ~H"""
    <section
      id={"readback-#{@endpoint.id}"}
      aria-labelledby={"readback-#{@endpoint.id}-title"}
      class="mt-3 space-y-3 border-t border-base-content/10 pt-3"
    >
      <div class="flex flex-wrap items-center justify-between gap-2">
        <%!-- Where the focus goes when the button that opened a form is gone. --%>
        <h3 id={"readback-#{@endpoint.id}-title"} tabindex="-1" class="text-sm font-medium">
          {gettext("Page checks")}
          <span class="sr-only">{gettext("for %{url}", url: @name)}</span>
        </h3>
        <button
          :if={@free_types != []}
          type="button"
          id={"readback-add-#{@endpoint.id}"}
          phx-click={open_form("add_readback", @endpoint.id, "new-readback-#{@endpoint.id}")}
          aria-label={gettext("Add a page address for %{url}", url: @name)}
          class="btn btn-sm btn-default"
        >
          {gettext("Add a page address")}
        </button>
      </div>
      <p class="text-xs text-base-content/70">
        {gettext(
          "After this endpoint answers a webhook, Kiln can request the page it feeds and check that the change is there. Saving an address allows those requests. Results are on the item's governance page."
        )}
        <a
          href={docs_url("webhooks.md#check-that-the-page-really-changed")}
          target="_blank"
          rel="noopener"
          class="link inline-flex items-center gap-1 font-medium text-primary-ink"
        >
          {gettext("How page checks work")}
          <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
          <span class="sr-only">{gettext("(opens in a new tab)")}</span>
        </a>
      </p>

      <.target_form
        :if={@editing && is_nil(@editing.target_id)}
        id={"new-readback-#{@endpoint.id}"}
        opener={"readback-add-#{@endpoint.id}"}
        opening={@editing.opening}
        form={@editing.form}
        endpoint={@endpoint}
        types={@free_types}
      />

      <ul :if={@targets != []} class="divide-y divide-base-content/10">
        <li :for={target <- @targets} id={"readback-target-#{target.id}"} class="space-y-2 py-2">
          <div class="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
            <div class="min-w-0 space-y-1 text-xs">
              <p class="flex flex-wrap items-center gap-2">
                <span class="font-medium">{type_label(target.document_type, @types)}</span>
                <.badge variant={if target.active, do: "success", else: "neutral"}>
                  {if target.active, do: gettext("On"), else: gettext("Off")}
                </.badge>
              </p>
              <code class="block break-all">{target.url_template}</code>
              <p class="text-base-content/70">
                {gettext("When withdrawn: %{condition}",
                  condition: condition_label(target.withdrawal_condition)
                )}
              </p>
              <.event_warning
                :if={target.active}
                id={"readback-events-#{target.id}"}
                endpoint={@endpoint}
                type={target.document_type}
              />
            </div>
            <div class="flex shrink-0 flex-wrap items-center gap-1">
              <button
                type="button"
                id={"readback-toggle-#{target.id}"}
                phx-click="switch_readback"
                phx-value-id={target.id}
                phx-value-to={if target.active, do: "off", else: "on"}
                aria-label={toggle_label(target, @name, @types)}
                class="btn btn-sm btn-default"
              >
                {if target.active, do: gettext("Switch off"), else: gettext("Switch on")}
              </button>
              <button
                type="button"
                id={"readback-edit-#{target.id}"}
                phx-click={open_form("edit_readback", target.id, "edit-readback-#{target.id}")}
                aria-label={
                  gettext("Edit the page address for %{type} at %{url}",
                    type: type_label(target.document_type, @types),
                    url: @name
                  )
                }
                class="btn btn-sm btn-default"
              >
                {gettext("Edit")}
              </button>
              <button
                type="button"
                id={"readback-remove-#{target.id}"}
                phx-click="remove_readback"
                phx-value-id={target.id}
                data-confirm={
                  gettext(
                    "Remove this page address? Kiln stops requesting it, and checks still running end. Past results are kept."
                  )
                }
                data-confirm-action={gettext("Remove")}
                data-confirm-danger
                aria-label={
                  gettext("Remove the page address for %{type} at %{url}",
                    type: type_label(target.document_type, @types),
                    url: @name
                  )
                }
                class="btn btn-sm btn-danger"
              >
                <.icon name="hero-trash" class="size-4" />
                {gettext("Remove")}
              </button>
            </div>
          </div>
          <.target_form
            :if={@editing && @editing.target_id == target.id}
            id={"edit-readback-#{target.id}"}
            opener={"readback-edit-#{target.id}"}
            opening={@editing.opening}
            form={@editing.form}
            endpoint={@endpoint}
            types={@types}
            target={target}
          />
        </li>
      </ul>
    </section>
    """
  end

  attr :target, :any, required: true, doc: "the `ReadbackTarget` removed last, or nil"

  @doc """
  Moves the focus to the endpoint's Page checks heading once one of its
  addresses is removed (#3980): the button that had it went with the row.

  Drawn only after a removal that went through, and once for the page rather
  than in the endpoint's section, which comes and goes with the endpoint's own
  form and would take the focus again each time.
  """
  def focus_after_removal(assigns) do
    ~H"""
    <span
      :if={@target}
      id={"readback-removed-#{@target.id}"}
      phx-mounted={JS.focus(to: "#readback-#{@target.endpoint_id}-title")}
      hidden
    ></span>
    """
  end

  # The form being left does not take the focus back: it goes to the one that
  # opens. `form_id`'s own is spared, since pressing its button again keeps it.
  defp open_form(event, id, form_id) do
    JS.remove_attribute("phx-remove", to: "[data-readback-form]:not(##{form_id})")
    |> JS.push(event, value: %{id: id})
  end

  attr :id, :string, required: true
  attr :opener, :string, required: true, doc: "id of the button that opens it"
  attr :opening, :integer, required: true, doc: "which opening of a form on the page this is"
  attr :form, :any, required: true
  attr :endpoint, :map, required: true
  attr :types, :list, required: true
  attr :target, :map, default: nil, doc: "the one being edited"

  # Opening it moves the focus in, and closing it gives the focus back to the
  # button that opened it, or to the heading when that is gone: the last free
  # content type takes the Add button with it. Both run after the page changed,
  # the second only if there is such a button.
  #
  # The fields are keyed on the opening, so one that starts again in place
  # (`WebhookLive.readback_refused/2`) has new ones, and the focus in them.
  defp target_form(assigns) do
    assigns = assign(assigns, :type, form_type(assigns))

    ~H"""
    <.form
      for={@form}
      id={@id}
      phx-change="validate_readback"
      phx-submit="save_readback"
      phx-remove={JS.focus(to: "#readback-#{@endpoint.id}-title") |> JS.focus(to: "##{@opener}")}
      data-readback-form
      class="card card-pad"
    >
      <div id={"#{@id}-#{@opening}"} phx-mounted={JS.focus_first()} class="space-y-4">
        <p
          :for={message <- endpoint_errors(@form)}
          role="alert"
          class="flex items-center gap-2 text-sm text-error-ink"
        >
          <.icon name="hero-exclamation-circle" class="size-5" />
          {message}
        </p>
        <%!-- Fixed once saved: another pair is another approval. --%>
        <.input
          :if={is_nil(@target)}
          field={@form[:document_type]}
          type="select"
          label={gettext("Content type")}
          options={@types}
        />
        <p :if={@target} class="text-sm">
          <span class="font-medium">{gettext("Content type")}:</span>
          {type_label(@target.document_type, @types)}
        </p>
        <.input
          field={@form[:url_template]}
          type="text"
          label={gettext("Page address")}
          placeholder="https://www.example.com/blog/{slug}"
          hint={
            gettext(
              "The public address of one item, with {slug}, {locale} or {id} where they go. It must start with https:// and answer without a sign-in or a redirect."
            )
          }
          autocomplete="off"
          spellcheck="false"
        />
        <.input
          field={@form[:withdrawal_condition]}
          type="select"
          label={gettext("When an item is withdrawn")}
          options={condition_options()}
          hint={
            gettext(
              "What your site agreed to do. A page that only drops its marker never counts as withdrawn."
            )
          }
        />
        <.event_warning id={"#{@id}-events"} endpoint={@endpoint} type={@type} />
        <div class="flex flex-wrap items-center gap-2">
          <.button type="submit" variant="primary" phx-disable-with={gettext("Saving…")}>
            {if @target, do: gettext("Save"), else: gettext("Save and allow checks")}
          </.button>
          <button type="button" phx-click="cancel_readback" class="btn btn-sm btn-default">
            {gettext("Cancel")}
          </button>
        </div>
      </div>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :endpoint, :map, required: true
  attr :type, :string, default: nil

  defp event_warning(assigns) do
    assigns = assign(assigns, :missing, missing_events(assigns.endpoint, assigns.type))

    ~H"""
    <p :if={@missing != []} id={@id} class="flex gap-1.5 text-xs text-warning-ink">
      <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
      <span>
        {gettext("This endpoint isn't sent %{events}, so those changes are not checked.",
          events: Enum.join(@missing, ", ")
        )}
      </span>
    </p>
    """
  end

  @doc """
  The events of `type` that a check would follow and `endpoint` is not sent:
  those changes go unchecked, withdrawals and corrections among them.
  """
  @spec missing_events(map(), String.t() | nil) :: [String.t()]
  def missing_events(_endpoint, type) when type in [nil, ""], do: []

  def missing_events(endpoint, type),
    do: Enum.map(@checked_verbs, &"#{type}.#{&1}") -- (endpoint.events || [])

  @doc "The types `targets` leaves to choose from; one address per type."
  @spec free_types([{String.t(), String.t()}], [struct()]) :: [{String.t(), String.t()}]
  def free_types(types, targets) do
    taken = Enum.map(targets, & &1.document_type)
    Enum.reject(types, fn {_label, name} -> name in taken end)
  end

  defp editing(%{endpoint_id: id} = edit, %{id: id}), do: edit
  defp editing(_none_or_another, _endpoint), do: nil

  defp form_type(%{target: %ReadbackTarget{document_type: type}}), do: type
  # The browser shows the first option until one is chosen.
  defp form_type(%{form: form, types: [{_label, first} | _]}) do
    case form[:document_type].value do
      type when is_binary(type) and type != "" -> type
      _unset -> first
    end
  end

  defp form_type(_no_types), do: nil

  # About the endpoint, which has no field: another site's, or a Slack one.
  defp endpoint_errors(form), do: Enum.map(form[:endpoint_id].errors, &translate_error/1)

  # A type deleted since has no label left.
  defp type_label(name, types),
    do: Enum.find_value(types, name, fn {label, type} -> if type == name, do: label end)

  defp condition_options do
    for condition <- [:gone, :marker], do: {condition_label(condition), to_string(condition)}
  end

  defp condition_label(:gone), do: gettext("the page answers 404 or 410")
  defp condition_label(:marker), do: gettext("the page stays and carries the withdrawn marker")
  defp condition_label(other), do: to_string(other)

  defp toggle_label(target, url, types) do
    type = type_label(target.document_type, types)

    if target.active,
      do: gettext("Switch off page checks for %{type} at %{url}", type: type, url: url),
      else: gettext("Switch on page checks for %{type} at %{url}", type: type, url: url)
  end
end
