defmodule KilnCMSWeb.InlineResend do
  @moduledoc """
  Takes in the text that the browser of a page edited in place sends again:
  `KilnCMSWeb.InContextEditLive` and `KilnCMSWeb.PresentationLive`.

  Their regions belong to the browser, so text the process never took in stays on
  screen. `assets/js/inline_regions.js` keeps what is not saved and brings it as
  `resend_blocks`:

    * after the page was held (`c:KilnCMSWeb.RoleExpiry.resend_event/1`): what this
      process was not given;
    * after a reconnect, with `rejoined`: everything the process before this one
      had not saved. Each text names the record it was typed over, and is taken in
      only if nobody has saved since. The regions are drawn again to show what is
      held here, also when no text comes.

  The reply lists the ids taken in. The browser forgets the others, so that text
  refused once is not sent again.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  import Phoenix.Component, only: [update: 3]
  import Phoenix.LiveView, only: [put_flash: 3]

  alias Phoenix.LiveView.Socket

  @doc """
  Hands each text in `params` to `take`, which answers `:error` for one that has no
  place on the page. Gives the socket and the ids taken in, in order.

  The socket has `:record` and `:region_version`.
  """
  @spec take(Socket.t(), map(), (Socket.t(), String.t(), String.t() | map() ->
                                   {:ok, Socket.t()} | :error)) :: {Socket.t(), [String.t()]}
  def take(socket, params, take) do
    texts = sent(params)

    if params["rejoined"] == true,
      do: take_over(socket, texts, take),
      else: take_each(socket, texts, take)
  end

  defp take_over(socket, texts, take) do
    version = to_string(socket.assigns.record.lock_version)
    {current, stale} = Enum.split_with(texts, &(&1["version"] == version))
    {socket, taken} = take_each(socket, current, take)

    {socket |> redraw() |> tell_lost(stale, length(current) - length(taken)), taken}
  end

  defp take_each(socket, texts, take) do
    {taken, socket} =
      Enum.flat_map_reduce(texts, socket, fn %{"id" => id, "value" => value}, socket ->
        case take.(socket, id, value) do
          {:ok, socket} -> {[id], socket}
          :error -> {[], socket}
        end
      end)

    {socket, taken}
  end

  defp sent(%{"blocks" => blocks}) when is_list(blocks) do
    Enum.filter(blocks, fn
      %{"id" => id, "value" => value} -> is_binary(id) and (is_binary(value) or is_map(value))
      _malformed -> false
    end)
  end

  defp sent(_params), do: []

  defp redraw(socket), do: update(socket, :region_version, &(&1 + 1))

  defp tell_lost(socket, [], 0), do: socket

  defp tell_lost(socket, [], _lost) do
    put_flash(
      socket,
      :error,
      gettext(
        "The connection dropped before all of your changes were saved, and some could not be restored. Check your text, and any blocks or related items you added, moved or removed."
      )
    )
  end

  defp tell_lost(socket, _stale, _lost) do
    put_flash(
      socket,
      :error,
      gettext(
        "This content was saved elsewhere while you were offline. A text block reloaded the saved version; the edits you made to it since were not applied."
      )
    )
  end
end
