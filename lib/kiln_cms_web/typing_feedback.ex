defmodule KilnCMSWeb.TypingFeedback do
  @moduledoc """
  Says so when text typed while a page took nothing in (`KilnCMSWeb.PageHold`)
  found no place on it afterwards.

  `assets/js/held_typing.js` pushes `"typing_lost"` then, on whatever page it
  is. `use KilnCMSWeb, :live_view` attaches this hook to every LiveView, so no
  view needs a clause of its own.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  def on_mount(:default, _params, _session, socket) do
    {:cont, attach_hook(socket, :typing_feedback, :handle_event, &handle_event/3)}
  end

  defp handle_event("typing_lost", _params, socket) do
    {:halt,
     put_flash(
       socket,
       :error,
       gettext(
         "The connection dropped before all of your changes were saved, and some could not be restored. Check your text, and any blocks or related items you added, moved or removed."
       )
     )}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}
end
