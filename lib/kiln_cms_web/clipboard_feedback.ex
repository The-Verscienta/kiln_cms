defmodule KilnCMSWeb.ClipboardFeedback do
  @moduledoc """
  The `"copy_failed"` event — what the shared `Clipboard` hook
  (`assets/js/app.js`) pushes when the browser refuses or lacks the clipboard
  write (#2348).

  A write is refused on a page not served over HTTPS (other than `localhost`),
  when clipboard access is blocked, or in a browser without
  `navigator.clipboard`. Before this, the click did nothing and nothing said
  so. The hook now selects the copied text where it is on screen and pushes
  `"copy_failed"` with `%{"selected" => true | false}`; this hook answers with
  a flash telling the user to copy it by hand.

  It is attached by `on_mount` in `KilnCMSWeb.live_view/0`, so every LiveView
  handles the event — the ones that render a Copy button today and any added
  later — without a clause of its own. The success event, `"copied"`, stays
  with each view, since each says what was copied.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  @doc false
  def on_mount(:default, _params, _session, socket),
    do: {:cont, attach_hook(socket, :clipboard_feedback, :handle_event, &handle_event/3)}

  @doc false
  def handle_event("copy_failed", %{"selected" => true}, socket) do
    {:halt,
     put_flash(
       socket,
       :error,
       gettext(
         "Your browser did not allow copying. The text is selected: press Ctrl+C (⌘C on a Mac) to copy it."
       )
     )}
  end

  # Any other payload, a malformed one included, is the case where nothing
  # could be selected: the message still has to say the copy did not happen.
  def handle_event("copy_failed", _params, socket) do
    {:halt,
     put_flash(
       socket,
       :error,
       gettext("Your browser did not allow copying. Select the text and copy it by hand.")
     )}
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}
end
