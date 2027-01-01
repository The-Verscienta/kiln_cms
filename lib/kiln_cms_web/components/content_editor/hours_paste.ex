defmodule KilnCMSWeb.ContentEditor.HoursPaste do
  @moduledoc """
  "Paste opening hours" in a `:business_hours` input: a box for text such as
  "Mon-Fri 9-5, Sat 10am-2pm, closed Sunday", a button that fills the week in
  from it, and what came of it.

  The text is read by `KilnCMS.CMS.FieldTypes.BusinessHours.Parser`, which
  guesses nothing. What it could not read is listed with the reason, and so are
  the days that keep the times they had; those are written over only by the
  button under that list, and only while they still are as shown.

  Hours under a heading the parser does not know ("Christmas week") are shown
  with it and asked for only by the button beside them, which then treats them
  as the rest of the text.

  It holds no value. The week lives in the editor's form, so the filling is asked
  of the editor (`{HoursPaste, {target, read, replace}}`), which makes it as any
  other edit of the field. `target` names the field, row or item as the field's
  other buttons do.

  Nothing here is a `<form>` (the editor's own surrounds it): the box carries its
  own `phx-change` and a name outside the document's params, so pasting into it
  changes nothing until the button is pressed.
  """
  use KilnCMSWeb, :live_component

  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.{Parser, Summary}

  @doc "The component's id under the hours input `input_id`."
  @spec id(String.t()) :: String.t()
  def id(input_id), do: input_id <> "-paste"

  @impl true
  def mount(socket), do: {:ok, blank(socket)}

  # Sent when the rows of a group change places: the component is named by its
  # row's position, and what it says was about another location.
  @impl true
  def update(%{reset: true}, socket), do: {:ok, blank(socket)}
  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  defp blank(socket), do: assign(socket, open?: false, text: "", read: nil, kept: %{})

  @impl true
  def handle_event("toggle", _params, socket),
    do: {:noreply, assign(socket, :open?, not socket.assigns.open?)}

  # What was said about the text before is not about this one.
  def handle_event("typed", params, socket) do
    case get_in(params, ["_kiln_hours_paste", socket.assigns.id]) do
      text when is_binary(text) -> {:noreply, assign(socket, text: text, read: nil, kept: %{})}
      _other -> {:noreply, socket}
    end
  end

  def handle_event("fill", _params, socket) do
    read = Parser.parse(socket.assigns.text)
    {_value, kept} = Parser.fill(socket.assigns.value, read)
    ask(socket, read, %{})
    # Numbered, so that a second click on one that is used finds nothing.
    held = Enum.with_index(read.held, fn group, number -> {to_string(number), group} end)
    {:noreply, assign(socket, read: %{read | held: held}, kept: kept)}
  end

  def handle_event("use", %{"held" => number}, %{assigns: %{read: %{held: held}}} = socket) do
    case List.keytake(held, number, 0) do
      {{^number, group}, held} -> {:noreply, use_held(socket, group, held)}
      nil -> {:noreply, socket}
    end
  end

  def handle_event("use", _params, socket), do: {:noreply, socket}

  def handle_event("replace", _params, %{assigns: %{read: %{} = read}} = socket) do
    ask(socket, read, still_kept(socket.assigns))
    {:noreply, focus_text(socket)}
  end

  def handle_event("replace", _params, socket), do: {:noreply, socket}

  # The button pressed is gone in the next render.
  defp focus_text(socket) do
    push_event(socket, "kiln:focus-field", %{
      field: String.replace_prefix(socket.assigns.id, "custom-field-", "") <> "-text"
    })
  end

  # The held hours join what was read. Days that have other times by now, the
  # text's own among them, are kept until they are replaced like any others.
  defp use_held(%{assigns: %{read: read} = assigns} = socket, group, held) do
    {_value, kept} = Parser.fill(assigns.value, group)
    ask(socket, group, %{})

    read = %{
      read
      | held: held,
        days: Map.merge(read.days, group.days),
        by_appointment: read.by_appointment or group.by_appointment
    }

    kept = assigns |> still_kept() |> Map.drop(Map.keys(group.days)) |> Map.merge(kept)
    socket |> assign(read: read, kept: kept) |> focus_text()
  end

  defp ask(socket, read, replace),
    do: send(self(), {__MODULE__, {socket.assigns.target, read, replace}})

  # The days kept when the text was read that are still as they were then. One
  # the editor has changed since is settled.
  defp still_kept(%{value: value, read: read, kept: kept}) do
    {_value, now} = Parser.fill(value, read)
    Map.filter(kept, fn {day, times} -> now[day] == times end)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :report, report(assigns))

    ~H"""
    <div id={@id} class="mb-2">
      <button
        type="button"
        id={"#{@id}-toggle"}
        phx-click="toggle"
        phx-target={@myself}
        aria-expanded={to_string(@open?)}
        aria-controls={"#{@id}-panel"}
        class="btn btn-sm btn-ghost"
      >
        <.icon name="hero-clipboard-document" class="size-4" /> {gettext("Paste opening hours")}
      </button>
      <div
        :if={@open?}
        id={"#{@id}-panel"}
        class="mt-1 space-y-2 rounded-lg border border-base-content/10 p-2.5"
      >
        <label for={"#{@id}-text"} class="block text-xs font-medium">
          {gettext("Opening hours as text")}
        </label>
        <textarea
          id={"#{@id}-text"}
          name={"_kiln_hours_paste[#{@id}]"}
          rows="3"
          autocomplete="off"
          phx-change="typed"
          phx-target={@myself}
          phx-mounted={JS.focus()}
          aria-describedby={"#{@id}-help"}
          class="field-input min-h-16"
        >{@text}</textarea>
        <p id={"#{@id}-help"} class="text-xs text-base-content/70">
          {gettext(
            "For example: Mon-Fri 9-5, Sat 10am-2pm, closed Sunday. Days that already have times keep them."
          )}
        </p>
        <button
          type="button"
          id={"#{@id}-fill"}
          phx-click="fill"
          phx-target={@myself}
          disabled={String.trim(@text) == ""}
          class="btn btn-sm btn-default"
        >
          {gettext("Fill in the week")}
        </button>
        <div id={"#{@id}-report"} role="status" class="space-y-2 text-xs">
          <%= if @report do %>
            <p :if={@report.read != []} id={"#{@id}-read"}>
              {gettext("Read from the text: %{days}. Check the times before you save.",
                days: Enum.join(@report.read, ", ")
              )}
            </p>
            <p
              :if={@report.read == [] and @report.held == []}
              id={"#{@id}-nothing"}
              class="font-medium"
            >
              {gettext("No day's hours could be read from the text.")}
            </p>
            <div :for={held <- @report.held} id={"#{@id}-held-#{held.number}"}>
              <p id={"#{@id}-held-#{held.number}-why"} class="font-medium">
                {gettext("Not filled in, because this may limit when the hours apply:")}
                <q :for={words <- held.headings} class="break-words whitespace-pre-line">{words}</q>
              </p>
              <ul class="mt-1 list-disc space-y-0.5 pl-4">
                <li :for={line <- held.lines}>{line}</li>
              </ul>
              <button
                type="button"
                id={"#{@id}-held-#{held.number}-use"}
                phx-click="use"
                phx-value-held={held.number}
                phx-target={@myself}
                aria-describedby={"#{@id}-held-#{held.number}-why"}
                class="btn btn-sm btn-default mt-1.5"
              >
                {gettext("Use as the regular week")}
              </button>
            </div>
            <div :if={@report.kept != []} id={"#{@id}-kept"}>
              <p class="font-medium">{gettext("These days keep the times they had:")}</p>
              <ul class="mt-1 list-disc space-y-0.5 pl-4">
                <li :for={{now, said} <- @report.kept}>
                  {gettext("%{now}. The text says: %{said}.", now: now, said: said)}
                </li>
              </ul>
              <button
                type="button"
                id={"#{@id}-replace"}
                phx-click="replace"
                phx-target={@myself}
                class="btn btn-sm btn-default mt-1.5"
              >
                {gettext("Replace them with the text's")}
              </button>
            </div>
            <div :if={@report.unread != []} id={"#{@id}-unread"}>
              <p class="font-medium">{gettext("Not read, so not filled in:")}</p>
              <ul class="mt-1 list-disc space-y-0.5 pl-4">
                <li :for={piece <- @report.unread} class="break-words">
                  <q :if={piece.text != ""} class="whitespace-pre-line">{piece.text}</q>
                  {reason(piece.reason)}
                  <span :if={piece.days != []}>
                    {gettext("Left as they are: %{days}.",
                      days: Enum.map_join(piece.days, ", ", &BusinessHours.day_name/1)
                    )}
                  </span>
                </li>
              </ul>
            </div>
            <div :if={@report.other != []} id={"#{@id}-other"}>
              <p class="font-medium">
                {gettext(
                  "Also in the text, and not taken into account. If it changes when the hours apply, correct the days above:"
                )}
              </p>
              <ul class="mt-1 list-disc space-y-0.5 pl-4">
                <li :for={piece <- @report.other} class="break-words">
                  <q class="whitespace-pre-line">{piece.text}</q>
                </li>
              </ul>
            </div>
            <p :if={@report.unmentioned != []} id={"#{@id}-unmentioned"}>
              {gettext("Not in the text, so left as they are: %{days}.",
                days: Enum.join(@report.unmentioned, ", ")
              )}
            </p>
          <% end %>
        </div>
      </div>
    </div>
    """
  end

  defp report(%{read: nil}), do: nil

  defp report(%{read: read} = assigns) do
    held_days = Enum.flat_map(read.held, fn {_number, group} -> Map.keys(group.days) end)
    named = Enum.flat_map(read.unread, & &1.days) ++ held_days
    # Words with no day in them, such as a heading, held no day back.
    {other, unread} =
      read |> unread() |> Enum.split_with(&(&1.reason == :unknown and &1.days == []))

    kept = still_kept(assigns)

    %{
      unread: unread,
      other: other,
      read:
        names(&(is_map_key(read.days, &1) and not is_map_key(assigns.kept, &1))) ++
          appointment(read),
      held:
        for {number, group} <- read.held do
          days =
            for day <- BusinessHours.days(), times = group.days[day], do: day_line(day, times)

          %{number: number, headings: group.headings, lines: days ++ appointment(group)}
        end,
      kept:
        for day <- BusinessHours.days(), is_map_key(kept, day) do
          {day_line(day, kept[day]), day_line(day, read.days[day])}
        end,
      unmentioned:
        if(read.days == %{} and read.held == [],
          do: [],
          else: names(&(not is_map_key(read.days, &1) and &1 not in named))
        )
    }
  end

  # A day may be unread in one place and used from another.
  defp unread(%{unread: unread, days: days}),
    do: Enum.map(unread, &%{&1 | days: Enum.reject(&1.days, fn day -> is_map_key(days, day) end)})

  defp appointment(%{by_appointment: true}), do: [gettext("By appointment only")]
  defp appointment(_read), do: []

  defp names(fun),
    do: BusinessHours.days() |> Enum.filter(fun) |> Enum.map(&BusinessHours.day_name/1)

  defp day_line(day, times),
    do: times |> Map.new(fn {part, time} -> {"#{day}_#{part}", time} end) |> Summary.day_line(day)

  defp reason(:unknown), do: gettext("has something in it that is not a day or a time.")
  defp reason(:no_hours), do: gettext("has no hours with it.")

  defp reason(:unclear),
    do: gettext("could be morning or evening. Add am or pm, or use a 24-hour time such as 13:00.")

  defp reason(:invalid), do: gettext("has times that do not add up.")
  defp reason(:twice), do: gettext("gives a day other hours than the rest of the text does.")

  defp reason(:whose), do: gettext("could be about more than one of the days before it.")

  defp reason(:order),
    do: gettext("has hours before their days. Put the day first: Mon-Fri 9-5.")

  defp reason(:special), do: gettext("has to be added under Special dates.")

  defp reason(:too_long),
    do: gettext("The text is too long (at most %{max} characters).", max: Parser.max_length())
end
