defmodule KilnCMSWeb.ContentEditor.ChangesComponents do
  @moduledoc """
  The History panel's read-only Changes list and its preview dialog: a
  document's recent saves from the block event log
  (`KilnCMS.History.changes/3`), and the blocks as one of them left the
  document.

  Presentation only. `KilnCMSWeb.ContentEditorLive` decides who is shown the
  list and checks the save a preview is asked for; nothing here writes.
  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext

  import KilnCMSWeb.CoreComponents, only: [icon: 1, modal: 1]
  import KilnCMSWeb.ContentEditor.InspectorComponents, only: [inspector_section: 1]

  @doc """
  The Changes section. `changes` is `%{saves: [...], older: :none | :more |
  :pruned}`, each save as `KilnCMS.History.Changes` describes it plus `:who`.
  The caller renders no section for a reader it shows no list.
  """
  attr :changes, :map, required: true

  def changes_section(assigns) do
    ~H"""
    <.inspector_section id="history-changes" title={gettext("Changes")}>
      <p
        :if={@changes.saves == []}
        id="history-changes-empty"
        class="text-sm text-base-content/70"
      >
        {gettext("No block changes recorded yet.")}
      </p>
      <div :if={@changes.saves != []}>
        <p class="mb-2 text-xs text-base-content/70">
          {gettext("Each save that changed the blocks. View one to see the blocks as it left them.")}
        </p>
        <ol id="history-changes-list" class="space-y-2">
          <li
            :for={save <- @changes.saves}
            id={"history-change-#{save.seq}"}
            class="flex items-start justify-between gap-3 text-sm"
          >
            <span class="min-w-0">
              <span class="block text-base-content/80">{summary(save)}</span>
              <span class="block text-xs text-base-content/70">
                {timestamp(save.at)} · {save.who}
              </span>
            </span>
            <button
              type="button"
              phx-click="preview_change"
              phx-value-seq={save.seq}
              aria-label={gettext("View the blocks as of %{time}", time: timestamp(save.at))}
              class="btn btn-sm btn-default shrink-0"
            >
              {gettext("View")}
            </button>
          </li>
        </ol>
        <p
          :if={@changes.older != :none}
          id="history-changes-older"
          class="mt-3 text-xs text-base-content/70"
        >
          {older_note(@changes.older)}
        </p>
      </div>
    </.inspector_section>
    """
  end

  @doc """
  The preview dialog: `preview` is `%{at:, who:, html:}`, `html` a
  `{block_id, safe_html}` per block
  (`KilnCMSWeb.ContentEditor.Preview.past_state_html/1`).
  """
  attr :preview, :map, required: true

  def change_preview(assigns) do
    ~H"""
    <%!-- The title ends in the save's time, the part that names it: wrapped,
         not cut, where a phone's width or a longer translation runs out. --%>
    <.modal id="change-preview-dialog" on_close="close_change_preview" wrap_title>
      <:title>{gettext("Blocks as of %{time}", time: timestamp(@preview.at))}</:title>
      <:subtitle>
        <%!-- No wrap, and the sentence in its own box: as a bare text node
             beside a wrapping icon it dropped to the next line whole on a
             narrow screen, leaving the icon alone above it. --%>
        <span class="flex items-start gap-1.5">
          <.icon name="hero-clock" class="mt-0.5 size-4 shrink-0" />
          <span id="change-preview-note" class="min-w-0">
            {gettext("A past state, after the save by %{who}. Read-only: nothing here is restored.",
              who: @preview.who
            )}
          </span>
        </span>
      </:subtitle>

      <div class="flex-1 overflow-y-auto p-4">
        <p :if={@preview.html == []} class="text-sm text-base-content/70">
          {gettext("The document had no blocks after this save.")}
        </p>
        <article
          :if={@preview.html != []}
          id="change-preview-blocks"
          class="prose max-w-none space-y-3 rounded border border-base-content/15 p-5"
        >
          <div :for={{_id, html} <- @preview.html} class="kiln-block">{html}</div>
        </article>
      </div>
    </.modal>
    """
  end

  @doc """
  What a save did, in a line: "2 blocks edited · 1 block added". A save
  recorded as a whole copy of the list has no counts to give.
  """
  @spec summary(KilnCMS.History.Changes.save()) :: String.t()
  def summary(%{replaced?: true}), do: gettext("Content saved")

  def summary(save) do
    [
      save.updated > 0 &&
        ngettext("%{count} block edited", "%{count} blocks edited", save.updated),
      save.added > 0 && ngettext("%{count} block added", "%{count} blocks added", save.added),
      save.removed > 0 &&
        ngettext("%{count} block removed", "%{count} blocks removed", save.removed),
      save.reordered? && gettext("Blocks reordered")
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  @doc """
  A save's time, as the version list beside it writes one (UTC), to the
  second: autosaves land several to a minute.
  """
  @spec timestamp(DateTime.t()) :: String.t()
  def timestamp(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S")

  defp older_note(:more), do: gettext("Only the most recent saves are listed.")
  defp older_note(:pruned), do: gettext("Earlier changes are no longer kept.")
end
