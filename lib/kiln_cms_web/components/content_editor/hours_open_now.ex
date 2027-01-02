defmodule KilnCMSWeb.ContentEditor.HoursOpenNow do
  @moduledoc """
  "Open now, until 5 pm" under a `:business_hours` input's summary: what the
  hours in the form, saved or not, say of this minute where the place is.

  It says nothing until the value has a time zone and adds up
  (`BusinessHours.cast/2`). A component of its own, so that it can look again
  each minute without the editor drawing the form again.
  """
  use KilnCMSWeb, :live_component

  alias KilnCMS.CMS.FieldTypes.BusinessHours
  alias KilnCMS.CMS.FieldTypes.BusinessHours.{OpenNow, Summary}

  @doc "The component's id under the hours input `input_id`."
  @spec id(String.t()) :: String.t()
  def id(input_id), do: input_id <> "-open-now"

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.take(assigns, [:id, :value]))
    now = DateTime.utc_now()
    text = text(socket.assigns.value, now)
    {:ok, socket |> assign(:text, text) |> look_again(text && now)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <p id={@id} class="mb-1.5 text-sm text-base-content/70 empty:hidden">{@text}</p>
    """
  end

  defp text(%{"time_zone" => zone} = value, now) when is_binary(zone) do
    case BusinessHours.cast(value, nil) do
      {:ok, %{"time_zone" => _zone} = hours} ->
        answer = OpenNow.at(hours, now)
        answer |> Summary.open_now(now) |> appointment(answer, hours)

      _not_yet ->
        nil
    end
  end

  defp text(_value, _now), do: nil

  # A closed place's line does not say how it opens.
  defp appointment(text, %{status: :closed}, %{"by_appointment" => true}),
    do: "#{text} (#{gettext("by appointment only")})"

  defp appointment(text, _answer, _hours), do: text

  # At the start of the next minute, when hours change. One timer at a time: an
  # edit of the form updates this too.
  defp look_again(socket, now) do
    if timer = socket.assigns[:timer], do: Process.cancel_timer(timer)

    timer =
      if now && connected?(socket) do
        wait = (60 - now.second) * 1000
        send_update_after(__MODULE__, [id: socket.assigns.id], wait)
      end

    assign(socket, :timer, timer)
  end
end
