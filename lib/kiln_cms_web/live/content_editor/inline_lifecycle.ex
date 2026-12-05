defmodule KilnCMSWeb.ContentEditor.InlineLifecycle do
  @moduledoc """
  Tells an open record card (`KilnCMSWeb.ContentEditor.ReferenceInline`) that
  its record was trashed, purged or restored somewhere else (#3582), the way
  the editor learns it about its own document (#2529,
  `KilnCMS.CMS.Changes.BroadcastContentLifecycle`).

  A card is a live component, so the editor's process does the listening.
  While a card is open, the editor is subscribed to its record's collab topic
  (`KilnCMS.Collab.topic/2`). The topic is built from the record the card read
  as the actor, with `KilnCMS.Firing.Engine.public_type/1` as the kind, the
  same function the broadcast uses, so a dynamic entry is heard on its type's
  name.

    * The card asks for it once it has read its record:
      `{ReferenceInline, {:watch, picker_id, card_id, kind, record_id}}`.
    * Its picker reports which of its cards are still open whenever that
      changes: `{ReferencePicker, {:inline_open, picker_id, card_ids}}`. A
      closed card, or one whose row left the field, stops being watched.
    * A topic no open card needs is unsubscribed. Two cards open on one
      record share one subscription. The editor's own topic is never added
      here, so it is never taken away either.
    * A newly watched record gets one `:trashed` cue right away: a trash
      that committed between the card's read and the subscription broadcast
      to nobody here. The card re-reads, so a false cue costs one read.

  `{:content_lifecycle, event, id}` for a watched record reaches every card
  open on it as `send_update(ReferenceInline, lifecycle: event)`. The card
  re-reads its record and decides from that, as the editor does.

  Nothing else on a watched record's topic reaches the editor. The
  subscription carries this module as its `Phoenix.PubSub.Sender`, which
  delivers `{:content_lifecycle, _, _}` and drops the rest of the topic's
  traffic (`KilnCMS.Collab` lists it). PubSub messages do not say which topic
  they came on, and the editor's own handlers would take another record's
  traffic for its own: a typing indicator on a translation open in a card
  names the very block ids this document has, and would light them up.

  An unsaved new document watches nothing: it has no record, so the session
  passes collab traffic straight to the LiveView, which only expects its own
  document's. Such a card still learns of a trash on its next save.
  """

  @behaviour Phoenix.PubSub.Sender

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1, send_update: 2]

  alias KilnCMS.Collab
  alias KilnCMSWeb.ContentEditor.ReferenceInline

  # Every watch subscription is made with this sender (`send/4` below).
  @sender {__MODULE__, :inline_watch}

  @doc """
  Starts watching `record_id` for the card `card_id` of picker `picker_id`.
  `kind` is the card's `Engine.public_type/1` of the record it read.
  """
  @spec watch(Phoenix.LiveView.Socket.t(), String.t(), String.t(), String.t(), String.t()) ::
          Phoenix.LiveView.Socket.t()
  def watch(%{assigns: %{record: nil}} = socket, _picker_id, _card_id, _kind, _record_id),
    do: socket

  def watch(socket, picker_id, card_id, kind, record_id) do
    %{kind: own_kind, record: record, inline_watch: watched} = socket.assigns
    topic = Collab.topic(kind, record_id)

    # The picker never offers a card on the document itself; if one got here
    # anyway, the editor's own subscription must not be counted, or closing
    # the card would take it away.
    if not connected?(socket) or record_id == record.id or
         topic == Collab.topic(own_kind, record.id) do
      socket
    else
      entry = %{picker: picker_id, topic: topic, record_id: record_id}
      new? = not MapSet.member?(topics(watched), topic)
      socket = resubscribe(socket, Map.put(watched, card_id, entry))

      # A trash that committed after the card's read and before this
      # subscription broadcast to nobody here, so ask the card to look once.
      if new?, do: send_update(ReferenceInline, id: card_id, lifecycle: :trashed)

      socket
    end
  end

  @doc """
  The cards of `picker_id` that are still open. The others stop being watched.
  """
  @spec open(Phoenix.LiveView.Socket.t(), String.t(), [String.t()]) ::
          Phoenix.LiveView.Socket.t()
  def open(%{assigns: %{record: nil}} = socket, _picker_id, _card_ids), do: socket

  def open(socket, picker_id, card_ids) do
    watched =
      Map.reject(socket.assigns.inline_watch, fn {card_id, entry} ->
        entry.picker == picker_id and card_id not in card_ids
      end)

    resubscribe(socket, watched)
  end

  @doc """
  Hands `{:content_lifecycle, event, id}` to every card open on record `id`.
  """
  @spec route(Phoenix.LiveView.Socket.t(), atom(), term()) :: Phoenix.LiveView.Socket.t()
  def route(%{assigns: %{record: nil}} = socket, _event, _id), do: socket

  def route(socket, event, id) do
    for {card_id, %{record_id: ^id}} <- socket.assigns.inline_watch do
      send_update(ReferenceInline, id: card_id, lifecycle: event)
    end

    socket
  end

  defp resubscribe(socket, watched) do
    before = topics(socket.assigns.inline_watch)
    now = topics(watched)

    Enum.each(
      MapSet.difference(now, before),
      &Phoenix.PubSub.subscribe(KilnCMS.PubSub, &1, sender: @sender)
    )

    Enum.each(
      MapSet.difference(before, now),
      &Phoenix.PubSub.unsubscribe_sender(KilnCMS.PubSub, &1, @sender)
    )

    assign(socket, :inline_watch, watched)
  end

  defp topics(watched), do: MapSet.new(Map.values(watched), & &1.topic)

  # ── the subscription's sender ─────────────────────────────────────────────

  @doc false
  # Delivers a watched record's lifecycle message and nothing else from its
  # topic (see the moduledoc).
  @impl Phoenix.PubSub.Sender
  def send(pid, :inline_watch, {:content_lifecycle, _event, _id} = message, state) do
    Kernel.send(pid, message)
    state
  end

  def send(_pid, :inline_watch, _other, state), do: state
end
