defmodule KilnCMSWeb.SpecialDateDialog do
  @moduledoc """
  The dialog that adds one special date, such as a public holiday, to many
  business hours: the chosen ones of the record open in the content editor, or
  all of them in the records ticked in the content list.

  It holds what is typed and nothing else. The LiveView makes the change, as its
  actor, one step at a time (`step`):

    * `:form` — a date that passes the field type's own rules
      (`BusinessHours.cast_special/1`) is sent to it as `{KilnCMSWeb.SpecialDateDialog,
      {:preview, entry, keys, replace?}}`.
    * `:preview` — `results` say what each location would get and what would be
      overwritten. `{…, :apply}` does it, `{…, :form}` goes back.
    * `:done` — `results` say what was changed, skipped and refused. `{…, :undo}`
      undoes it, `{…, :form}` starts on another date.
    * `:undone` — `results` are those that were to be undone.

  Close is the LiveView's `special_date_close` event.
  """
  use KilnCMSWeb, :live_component

  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.Summary
  alias KilnCMS.CMS.SpecialDates
  alias KilnCMSWeb.ContentEditor.Shared

  @blank %{"date" => "", "closed" => "true", "note" => "", "replace" => "false"}
  @breaks [
    {1, "break_from", "break_to"},
    {2, "break_2_from", "break_2_to"},
    {3, "break_3_from", "break_3_to"}
  ]
  @times ~w(opens closes) ++ Enum.flat_map(@breaks, fn {_number, from, to} -> [from, to] end)

  @impl true
  def mount(socket) do
    {:ok,
     assign(socket,
       draft: @blank,
       breaks: 1,
       unticked: MapSet.new(),
       error: nil,
       running?: false,
       again?: false,
       places: nil,
       results: nil,
       notice: nil,
       bulk_publish?: false
     )}
  end

  # Anything new from the LiveView ends the run: a step, or a notice.
  @impl true
  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> assign(:running?, false)}

  @impl true
  def handle_event("change", %{"special_date" => %{} = params}, socket) do
    {:noreply, socket |> take(params) |> assign(:error, nil)}
  end

  def handle_event("add_break", _params, socket),
    do: {:noreply, update(socket, :breaks, &min(&1 + 1, length(@breaks)))}

  # A second press while the LiveView works on the first one is none, nor is one
  # that waited until the dialog had moved on: Back, pressed while the dates were
  # being written, would throw the report away.
  def handle_event(event, _params, %{assigns: %{running?: true}} = socket)
      when event in ~w(preview apply undo back again),
      do: {:noreply, socket}

  def handle_event("preview", %{"special_date" => %{} = params}, socket) do
    socket = take(socket, params)
    keys = ticked(socket.assigns.places, socket.assigns.unticked)

    with {:ok, entry} <- entry(socket.assigns),
         :ok <- some(keys) do
      send(
        self(),
        {__MODULE__, {:preview, entry, keys, socket.assigns.draft["replace"] == "true"}}
      )

      {:noreply, assign(socket, error: nil, running?: true)}
    else
      {:error, message} -> {:noreply, assign(socket, :error, message)}
    end
  end

  def handle_event(event, _params, %{assigns: %{step: step}} = socket)
      when (event in ~w(back apply) and step != :preview) or
             (event in ~w(undo again) and step not in [:done, :undone]),
      do: {:noreply, socket}

  def handle_event("apply", _params, socket), do: {:noreply, ask(socket, :apply)}
  def handle_event("undo", _params, socket), do: {:noreply, ask(socket, :undo)}
  def handle_event("back", _params, socket), do: {:noreply, ask(socket, :form)}

  # The next one starts blank, for the same places.
  def handle_event("again", _params, socket),
    do: {:noreply, socket |> assign(draft: @blank, breaks: 1) |> ask(:form)}

  defp ask(socket, what) do
    send(self(), {__MODULE__, what})
    assign(socket, error: nil, running?: true, again?: true)
  end

  # A hidden input posts nothing, so what it held is kept.
  defp take(socket, params) do
    typed =
      for {key, value} <- Map.take(params, Map.keys(@blank) ++ @times),
          is_binary(value),
          into: %{},
          do: {key, value}

    socket
    |> update(:draft, &Map.merge(&1, typed))
    |> update(:unticked, &unticked(&1, params["places"]))
  end

  defp unticked(now, %{} = posted) do
    Enum.reduce(posted, now, fn
      {key, "true"}, unticked -> MapSet.delete(unticked, key)
      {key, _off}, unticked -> MapSet.put(unticked, key)
    end)
  end

  defp unticked(now, _none), do: now

  # nil: every place of each record. Only the record that is open has a list.
  defp ticked(nil, _unticked), do: :all

  defp ticked(places, unticked),
    do: for(%{key: key, hours?: true} <- places, key not in unticked, do: key)

  defp some([]), do: {:error, gettext("Choose at least one location.")}
  defp some(_keys), do: :ok

  defp entry(%{draft: %{"date" => ""}}), do: {:error, gettext("Choose a date.")}

  defp entry(%{draft: %{"closed" => "true"} = draft}),
    do: draft |> Map.take(~w(date closed note)) |> BusinessHours.cast_special()

  defp entry(%{draft: draft}),
    do: draft |> Map.take(["date", "note" | @times]) |> BusinessHours.cast_special()

  attr :id, :string, required: true
  attr :count, :integer, default: nil, doc: "how many records are ticked, in the content list"
  attr :places, :list, default: nil, doc: "`SpecialDates.places/2` of the open record"
  attr :step, :atom, required: true, values: [:form, :preview, :done, :undone]
  attr :results, :list, default: nil, doc: "`SpecialDates.record_result`s, from the preview on"

  attr :bulk_publish?, :boolean,
    default: false,
    doc: "whether this person may publish many items' changes from the content list"

  attr :notice, :string, default: nil, doc: "why the last attempt changed nothing"

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.modal id={@id} on_close="special_date_close" variant={:drawer}>
        <:title>{gettext("Add a special date")}</:title>
        <:subtitle>
          <%= if @count do %>
            {ngettext(
              "To every location in %{count} selected item that has business hours.",
              "To every location in %{count} selected items that has business hours.",
              @count
            )}
          <% else %>
            {gettext("To several locations of this item at once.")}
          <% end %>
        </:subtitle>
        <%!-- There before it has anything to say, so that a screen reader
        announces what comes into it. --%>
        <div id={"#{@id}-summary"} role="status">
          <.summary
            :if={@step != :form}
            step={@step}
            results={@results}
            list?={@count != nil}
            bulk_publish?={@bulk_publish?}
          />
        </div>
        <.report
          :if={@step != :form}
          id={@id}
          step={@step}
          results={@results}
          list?={@count != nil}
          running?={@running?}
          myself={@myself}
        />
        <.date_form :if={@step == :form} {assigns} />
      </.modal>
    </div>
    """
  end

  defp date_form(assigns) do
    assigns = assign(assigns, :shown_breaks, Enum.take(@breaks, assigns.breaks))

    ~H"""
    <form
      id={"#{@id}-form"}
      phx-target={@myself}
      phx-change="change"
      phx-submit="preview"
      class="flex min-h-0 flex-1 flex-col"
    >
      <div class="flex-1 space-y-4 overflow-y-auto p-4">
        <p :if={@notice} role="alert" class="text-sm text-error">{@notice}</p>
        <.input
          id={"#{@id}-date"}
          type="date"
          name="special_date[date]"
          label={gettext("Date")}
          value={@draft["date"]}
          phx-mounted={@again? && JS.focus()}
        />
        <.input
          id={"#{@id}-closed"}
          type="checkbox"
          name="special_date[closed]"
          label={gettext("Closed all day")}
          value={@draft["closed"]}
        />
        <div :if={@draft["closed"] != "true"} id={"#{@id}-times"}>
          <div class="grid grid-cols-2 gap-x-3">
            <.time id={@id} draft={@draft} part="opens" label={gettext("Opens")} />
            <.time id={@id} draft={@draft} part="closes" label={gettext("Closes")} />
            <%= for {number, from, to} <- @shown_breaks do %>
              <.time id={@id} draft={@draft} part={from} label={break_label(number, :starts)} />
              <.time id={@id} draft={@draft} part={to} label={break_label(number, :ends)} />
            <% end %>
          </div>
          <button
            :if={@breaks < 3}
            type="button"
            id={"#{@id}-add-break"}
            phx-click="add_break"
            phx-target={@myself}
            class="btn btn-sm btn-ghost"
          >
            <.icon name="hero-plus" class="size-4" /> {gettext("Add a break")}
          </button>
        </div>
        <.input
          id={"#{@id}-note"}
          type="text"
          name="special_date[note]"
          label={gettext("Note")}
          value={@draft["note"]}
          maxlength={BusinessHours.note_max()}
          placeholder={gettext("For example: Christmas Day")}
        />
        <fieldset :if={@places} id={"#{@id}-places"}>
          <legend class="mb-1 text-sm font-medium">{gettext("Locations")}</legend>
          <.input
            :for={{place, index} <- Enum.with_index(@places)}
            id={"#{@id}-place-#{index}"}
            type="checkbox"
            name={"special_date[places][#{place.key}]"}
            label={place_option(place)}
            value={to_string(place.hours? and place.key not in @unticked)}
            disabled={not place.hours?}
          />
        </fieldset>
        <.input
          id={"#{@id}-replace"}
          type="checkbox"
          name="special_date[replace]"
          label={gettext("Replace existing entries for this date")}
          value={@draft["replace"]}
          hint={gettext("Otherwise a location that already has this date keeps its own hours.")}
        />
        <p :if={@count} class="text-xs text-base-content/70">
          <%= if @bulk_publish? do %>
            {gettext(
              "On a published item the date waits as an unpublished change. To put it on the site, keep the items ticked and choose Publish changes in the list."
            )}
          <% else %>
            {gettext(
              "On a published item the date waits as an unpublished change until you open it and choose Publish changes."
            )}
          <% end %>
        </p>
        <p :if={@error} id={"#{@id}-error"} role="alert" class="text-sm text-error">{@error}</p>
      </div>
      <div class="flex justify-end gap-2 border-t border-base-content/10 p-4">
        <button type="button" phx-click="special_date_close" class="btn btn-sm btn-ghost">
          {gettext("Cancel")}
        </button>
        <button
          type="submit"
          disabled={@running?}
          class="btn btn-sm btn-primary"
        >
          {gettext("Preview")}
        </button>
      </div>
    </form>
    """
  end

  attr :id, :string, required: true
  attr :draft, :map, required: true
  attr :part, :string, required: true
  attr :label, :string, required: true

  defp time(assigns) do
    ~H"""
    <.input
      id={"#{@id}-#{@part}"}
      type="time"
      name={"special_date[#{@part}]"}
      label={@label}
      value={@draft[@part]}
    />
    """
  end

  defp break_label(1, :starts), do: gettext("Break starts")
  defp break_label(1, :ends), do: gettext("Break ends")
  defp break_label(number, :starts), do: gettext("Break %{number} starts", number: number)
  defp break_label(number, :ends), do: gettext("Break %{number} ends", number: number)

  # ── What happened ──────────────────────────────────────────────────────────

  attr :step, :atom, required: true
  attr :results, :list, required: true
  attr :list?, :boolean, required: true
  attr :bulk_publish?, :boolean, required: true

  defp summary(%{step: :preview} = assigns) do
    assigns = assign(assigns, :tally, tally(assigns.results))

    ~H"""
    <div class="space-y-1 p-4 pb-0 text-sm">
      <p class="font-medium">
        {ngettext(
          "%{count} location will change.",
          "%{count} locations will change.",
          @tally.changed
        )}
      </p>
      <p :if={@tally.replaced > 0} class="font-medium">
        {ngettext(
          "%{count} existing entry will be overwritten.",
          "%{count} existing entries will be overwritten.",
          @tally.replaced
        )}
      </p>
      <p :if={@tally.skipped + @tally.refused > 0}>
        {ngettext(
          "%{count} location will stay as it is.",
          "%{count} locations will stay as they are.",
          @tally.skipped + @tally.refused
        )}
      </p>
      <p :if={@tally.failed > 0} class="text-error">
        {ngettext(
          "%{count} item can't be changed.",
          "%{count} items can't be changed.",
          @tally.failed
        )}
      </p>
      <p>{gettext("Nothing has been changed yet.")}</p>
    </div>
    """
  end

  defp summary(%{step: :undone} = assigns) do
    assigns = assign(assigns, :tally, tally(assigns.results))

    ~H"""
    <div class="space-y-1 p-4 pb-0 text-sm">
      <p class="font-medium">
        {ngettext(
          "Undone at %{count} location.",
          "Undone at %{count} locations.",
          @tally.changed
        )}
      </p>
      <p :if={@tally.failed > 0} class="text-error">
        {ngettext(
          "%{count} item could not be undone.",
          "%{count} items could not be undone.",
          @tally.failed
        )}
      </p>
    </div>
    """
  end

  defp summary(assigns) do
    assigns =
      assigns
      |> assign(:tally, tally(assigns.results))
      |> assign(:held, Enum.count(assigns.results, &(&1.status == :held)))

    ~H"""
    <div class="space-y-1 p-4 pb-0 text-sm">
      <p class="font-medium">
        {ngettext("%{count} location changed.", "%{count} locations changed.", @tally.changed)}
      </p>
      <p :if={@tally.skipped > 0}>
        {ngettext("%{count} location skipped.", "%{count} locations skipped.", @tally.skipped)}
      </p>
      <p :if={@tally.refused > 0} class="text-error">
        {ngettext("%{count} location refused.", "%{count} locations refused.", @tally.refused)}
      </p>
      <p :if={@tally.failed > 0} class="text-error">
        {ngettext(
          "%{count} item could not be changed.",
          "%{count} items could not be changed.",
          @tally.failed
        )}
      </p>
      <p :if={@held > 0 and @bulk_publish?}>
        {ngettext(
          "%{count} published item has the date as an unpublished change. It is still ticked: choose Publish changes in the list to put the date on the site.",
          "%{count} published items have the date as an unpublished change. They are still ticked: choose Publish changes in the list to put the date on the site.",
          @held
        )}
      </p>
      <p :if={@held > 0 and not @bulk_publish?}>
        {ngettext(
          "%{count} published item has the date as an unpublished change. Open it and choose Publish changes to put the date on the site.",
          "%{count} published items have the date as an unpublished change. Open each and choose Publish changes to put the date on the site.",
          @held
        )}
      </p>
      <p :if={not @list? and @tally.changed > 0}>
        {gettext("A draft saves this by itself. Otherwise, save the page to keep it.")}
      </p>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :step, :atom, required: true
  attr :results, :list, required: true
  attr :list?, :boolean, required: true
  attr :running?, :boolean, required: true
  attr :myself, :any, required: true

  # The button that had the focus is gone with the step before, so one here takes
  # it: after the form "Back", which a second Enter may press without harm. Each
  # step's has an id of its own: only a new element takes the focus.
  defp report(assigns) do
    ~H"""
    <div class="flex min-h-0 flex-1 flex-col">
      <div id={"#{@id}-report"} class="flex-1 space-y-4 overflow-y-auto p-4 text-sm">
        <section :for={result <- @results} id={"#{@id}-result-#{result.id}"}>
          <h3 :if={@list?} class="font-medium">
            <.link
              :if={result.title}
              href={~p"/editor/content/#{result.kind}/#{result.id}"}
              target="_blank"
              class="underline underline-offset-2"
            >
              {result.title}
            </.link>
            <span :if={is_nil(result.title)}>
              {if result.status == :gone,
                do: gettext("An item that no longer exists"),
                else: gettext("An item that could not be read")}
            </span>
          </h3>
          <p :for={message <- refusal(result, @step)} class="text-error">{message}</p>
          <p
            :if={result.status == :unchanged and result.places == []}
            class="text-base-content/70"
          >
            {gettext("Has no business hours.")}
          </p>
          <ul :if={result.status != :refused} class="space-y-0.5">
            <li
              :for={%{place: place, outcome: outcome, was: was} <- shown(result.places, @step)}
              class="flex flex-wrap justify-between gap-x-3"
            >
              <span class="min-w-0 break-words">{place_label(place)}</span>
              <span class={if kind(outcome) == :changed, do: "", else: "text-base-content/70"}>
                {outcome_text(outcome, @step)}
              </span>
              <span :if={was} class="basis-full break-words text-xs text-base-content/70">
                {was_text(outcome, @step, Summary.special_text(was))}
              </span>
            </li>
          </ul>
        </section>
      </div>
      <div class="flex justify-end gap-2 border-t border-base-content/10 p-4">
        <%= if @step == :preview do %>
          <button
            type="button"
            id={"#{@id}-back"}
            phx-click="back"
            phx-target={@myself}
            phx-mounted={JS.focus()}
            disabled={@running?}
            class="btn btn-sm btn-default"
          >
            {gettext("Back")}
          </button>
          <button
            :if={Enum.any?(@results, &(&1.status == :ready))}
            type="button"
            id={"#{@id}-apply"}
            phx-click="apply"
            phx-target={@myself}
            disabled={@running?}
            class="btn btn-sm btn-primary"
          >
            {if @running?, do: gettext("Adding…"), else: gettext("Add the date")}
          </button>
        <% else %>
          <button
            :if={Enum.any?(@results, &undoable?(&1, @step))}
            type="button"
            id={"#{@id}-undo"}
            phx-click="undo"
            phx-target={@myself}
            disabled={@running?}
            class="btn btn-sm btn-ghost"
          >
            {gettext("Undo")}
          </button>
          <button
            type="button"
            id={"#{@id}-again"}
            phx-click="again"
            phx-target={@myself}
            disabled={@running?}
            class="btn btn-sm btn-default"
          >
            {gettext("Add another date")}
          </button>
          <button
            type="button"
            id={"#{@id}-#{@step}"}
            phx-click="special_date_close"
            phx-mounted={JS.focus()}
            class="btn btn-sm btn-primary"
          >
            {gettext("Done")}
          </button>
        <% end %>
      </div>
    </div>
    """
  end

  # A refused record changed nowhere, whatever its places would have done.
  defp tally(results) do
    outcomes = for %{status: status, places: places} <- results, status != :refused, do: places
    kinds = outcomes |> Enum.concat() |> Enum.frequencies_by(&kind(&1.outcome))

    %{
      changed: Map.get(kinds, :changed, 0),
      replaced: outcomes |> Enum.concat() |> Enum.count(&(&1.outcome == :replaced)),
      skipped: Map.get(kinds, :skipped, 0),
      refused: Map.get(kinds, :refused, 0),
      failed: Enum.count(results, &(&1.status in [:refused, :gone]))
    }
  end

  defp kind(outcome) when outcome in [:added, :replaced], do: :changed
  defp kind(outcome) when outcome in [:present, :full, :no_hours], do: :skipped
  defp kind(outcome) when outcome in [:not_allowed, :shared], do: :refused

  defp undoable?(result, :done), do: result.status in [:saved, :held, :edited]
  defp undoable?(result, :undone), do: Map.has_key?(result, :written)

  # What was never changed has nothing to be undone.
  defp shown(places, :undone), do: Enum.filter(places, &SpecialDates.changed?(&1.outcome))
  defp shown(places, _step), do: places

  defp was_text(:replaced, :preview, was),
    do: gettext("Will be overwritten: %{entry}", entry: was)

  defp was_text(:replaced, :done, was), do: gettext("Before: %{entry}", entry: was)
  defp was_text(:replaced, :undone, was), do: gettext("Back again: %{entry}", entry: was)
  defp was_text(_kept, _step, was), do: gettext("Keeps: %{entry}", entry: was)

  defp outcome_text(:added, :preview), do: gettext("Date will be added")
  defp outcome_text(:replaced, :preview), do: gettext("Entry will be replaced")
  defp outcome_text(:added, :undone), do: gettext("Date removed")
  defp outcome_text(:replaced, :undone), do: gettext("Earlier entry restored")
  defp outcome_text(outcome, _step), do: outcome_text(outcome)

  defp outcome_text(:added), do: gettext("Date added")
  defp outcome_text(:replaced), do: gettext("Entry replaced")
  defp outcome_text(:present), do: gettext("Skipped: already has this date")

  defp outcome_text(:full),
    do: gettext("Skipped: already holds %{max} special dates", max: BusinessHours.special_max())

  defp outcome_text(:no_hours), do: gettext("Skipped: has no business hours")
  defp outcome_text(:not_allowed), do: gettext("Refused: your role may not change this field")
  defp outcome_text(:shared), do: gettext("Refused: change it in the source language")

  defp refusal(%{status: :gone}, :undone),
    do: [gettext("This item no longer exists, so there was nothing to undo.")]

  defp refusal(%{status: :refused, reason: :stale}, :undone),
    do: [
      gettext("This item has changed since, so nothing was undone.")
    ]

  defp refusal(result, _step), do: refusal(result)

  defp refusal(%{status: :refused, reason: :stale}),
    do: [gettext("Someone else just changed this item. Nothing was added; try again.")]

  defp refusal(%{status: :refused, reason: :forbidden}),
    do: [gettext("You don't have permission to change this document.")]

  defp refusal(%{status: :refused, reason: :unreadable}),
    do: [
      gettext("This item could not be checked just now. Try again.")
    ]

  defp refusal(%{status: :refused, reason: errors}) when is_list(errors),
    do: errors |> Enum.map(&elem(Shared.write_error(&1), 1)) |> Enum.uniq()

  defp refusal(_result), do: []

  defp place_option(%{hours?: true} = place), do: place_label(place)

  defp place_option(place),
    do: gettext("%{location} (no business hours)", location: place_label(place))

  # "Locations: Leeds", "Locations: row 2", "Opening hours"; the sub-field too
  # where a row has several hours.
  defp place_label(place) do
    row =
      cond do
        place.name -> place.name
        place.position -> gettext("Row %{position}", position: place.position)
        true -> nil
      end

    label = if row, do: "#{place.label}: #{row}", else: place.label
    if place.part, do: "#{label} (#{place.part})", else: label
  end
end
