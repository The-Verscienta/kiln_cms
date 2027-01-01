defmodule KilnCMSWeb.ContentEditor.CardNotice do
  @moduledoc """
  The warning strip over the editor that names record cards
  (`KilnCMSWeb.ContentEditor.ReferenceInline`) whose unsaved edits stand in
  the way, with a button that discards them (#3770, #3771).

  A card hangs on a row of a reference field. When the editor's form is
  replaced, a card whose row is still in the field keeps its edits and a card
  whose row is not goes, edits included. So a reload, a version restore or a
  takeover goes ahead unless it would take a row with unsaved edits away
  (`lost/3`); then the form is held and this strip says which fields.

  The card itself may be out of sight, in a field its condition hides, so the
  strip carries the way out. It discards only the cards it was raised for, by
  the ids the server put in it.
  """
  use KilnCMSWeb, :html

  alias KilnCMSWeb.ContentEditor.ReferenceValues

  @typedoc "Dirty rows of one field: its name, its picker's id, the row keys."
  @type card :: {String.t(), String.t(), [String.t()]}

  @typedoc """
  Why the strip is up: a `:restore` that was refused, newer content (`:reload`)
  the form was kept from, or a Save stopped by a card in a `:hidden` field.
  """
  @type reason :: :restore | :reload | :hidden

  @type t :: %{
          reason: reason(),
          message: String.t(),
          labels: %{String.t() => String.t()},
          cards: [card()]
        }

  @doc """
  The rows of `dirty` (the editor's `inline_dirty`) that `custom_fields` does
  not hold in the same field, in the order of `definitions`.
  """
  @spec lost(%{String.t() => {String.t(), [String.t()]}}, [map()], map() | nil) :: [card()]
  def lost(dirty, definitions, custom_fields) do
    for %{name: name} = definition <- definitions,
        {picker_id, keys} <- List.wrap(Map.get(dirty, name)),
        held =
          ReferenceValues.keys(
            Map.get(custom_fields || %{}, name),
            ReferenceValues.polymorphic?(definition)
          ),
        gone = keys -- held,
        gone != [],
        do: {name, picker_id, gone}
  end

  @doc "The notice for `cards`, or `nil` when there are none."
  @spec build(reason(), [card()], [map()]) :: t() | nil
  def build(reason, cards, definitions),
    do: new(reason, cards, Map.new(definitions, &{&1.name, &1.label}))

  @doc """
  The notice without the rows that are no longer dirty; `nil` once none is.
  """
  @spec prune(t() | nil, %{String.t() => {String.t(), [String.t()]}}) :: t() | nil
  def prune(nil, _dirty), do: nil

  def prune(notice, dirty) do
    cards =
      for {name, picker_id, keys} <- notice.cards,
          {_picker_id, dirty_keys} <- List.wrap(Map.get(dirty, name)),
          still = Enum.filter(keys, &(&1 in dirty_keys)),
          still != [],
          do: {name, picker_id, still}

    new(notice.reason, cards, notice.labels)
  end

  defp new(_reason, [], _labels), do: nil

  defp new(reason, cards, labels) do
    fields = Enum.map_join(cards, ", ", fn {name, _, _} -> "“#{Map.get(labels, name, name)}”" end)
    %{reason: reason, message: message(reason, fields), labels: labels, cards: cards}
  end

  defp message(:restore, fields) do
    gettext(
      "That version wasn't restored. It would remove a related record with unsaved changes from %{fields}. Save or discard those changes, then restore again.",
      fields: fields
    )
  end

  defp message(:reload, fields) do
    gettext(
      "The latest version no longer has a related record with unsaved changes in %{fields}. Save or discard those changes, then reload.",
      fields: fields
    )
  end

  defp message(:hidden, fields) do
    gettext(
      "A related record with unsaved changes couldn't be saved. It is in %{fields}, which is hidden right now. Show that field to fix it, or discard those changes, then try again.",
      fields: fields
    )
  end

  attr :notice, :map, required: true

  def card_notice(assigns) do
    ~H"""
    <div
      id="card-notice"
      role="alert"
      class="mb-4 flex flex-wrap items-center gap-3 rounded border border-warning/40 bg-warning/10 px-4 py-3 text-sm"
    >
      <.icon name="hero-exclamation-triangle" class="size-5 text-warning" />
      <span class="flex-1">{@notice.message}</span>
      <button
        type="button"
        phx-click="discard_notice_cards"
        data-confirm={gettext("Discard the unsaved changes to those related records?")}
        data-confirm-action={gettext("Discard changes")}
        data-confirm-danger
        class="btn btn-sm btn-warning-fill"
      >
        {gettext("Discard those changes")}
      </button>
      <button type="button" phx-click="dismiss_card_notice" class="btn btn-ghost btn-sm">
        {gettext("Dismiss")}
      </button>
    </div>
    """
  end
end
