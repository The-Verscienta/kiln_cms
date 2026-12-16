defmodule KilnCMSWeb.Presence do
  @moduledoc """
  Tracks which editors currently have a given Page/Post open in the block
  editor, so the UI can show a live "who's editing" indicator and surface
  potential conflicts before two people clobber each other's work.

  Each open editor `track/3`s itself on the per-item topic `editing:<kind>:<id>`
  keyed by user id; metadata carries the display name. Joins/leaves arrive as
  `%Phoenix.Socket.Broadcast{event: "presence_diff"}` to subscribers of that
  topic.

  ## Which *block* someone is on

  The same meta carries an optional `block_id` (`focus_block/5`), so the editor
  can show "Alice is on this block" beside a block's discussion rather than only
  "Alice is here somewhere". One nullable field in the existing meta, on the
  existing topic — not a topic per block, which would fan one document out into
  as many Presence topics as it has paragraphs for a signal every peer wants
  anyway.

  Meta rather than a transient broadcast (which is what `{:cursor, _}` is) for
  one reason: a `presence_diff` carries current state, so an editor who joins
  late learns where everyone already is. A broadcast would leave them blind
  until the next time somebody happened to move.

  **Deliberately ephemeral.** Nothing about block focus is stored. On
  reconnect the LiveView re-tracks at document level with no `block_id`, and
  the browser re-sends it on the next `focusin`. There is no state to
  reconcile, and a dropped connection can't leave a stale "Alice is here"
  behind after the presence entry goes.

  ## Tabs that fell back to single-user editing

  The same meta carries a `solo` flag (`mark_solo/4`, #3387): this tab's
  rich-text blocks could not join the collab room (#2772) and edit the
  session's own form instead. Such a tab still shows in the roster (somebody
  *is* editing), but it holds none of the room's text, so it is no candidate
  in the collab persister election (`KilnCMSWeb.ContentEditor.Session`). Like
  `block_id` it is per tab and ephemeral: a rejoined LiveView re-tracks with
  `solo: false`, and the fallen-back block's hook pushes `collab_unavailable`
  again on reconnect, ahead of any body (`onReconnected` in
  `assets/js/rich_text.js`), which marks the new entry solo.
  """
  use Phoenix.Presence,
    otp_app: :kiln_cms,
    pubsub_server: KilnCMS.PubSub

  @doc "PubSub/Presence topic for a content item's editing session."
  def topic(kind, id), do: "editing:#{kind}:#{id}"

  @doc """
  Track the given user as editing `{kind, id}` on the LiveView's transport pid.
  Returns the topic so the caller can also subscribe to diffs.
  """
  def track_editor(pid, kind, id, user) do
    topic = topic(kind, id)

    track(pid, topic, user.id, %{
      name: display_name(user),
      block_id: nil,
      solo: false,
      online_at: System.system_time(:second)
    })

    topic
  end

  @doc """
  Record which block `user_id` is focused on, or `nil` on blur.

  `update/4` on the entry `track_editor/4` already made — same topic, same key,
  same pid — so peers get one `presence_diff` with the new meta rather than a
  leave/join pair. Returns `{:error, :nopresence}` when the caller isn't
  tracked yet (a disconnected mount that never tracked, or a focus arriving
  after the entry went), which callers may ignore: block focus is advisory, and
  there is nothing to retry.
  """
  def focus_block(pid, kind, id, user_id, block_id) do
    update(pid, topic(kind, id), user_id, &Map.put(&1, :block_id, block_id))
  end

  @doc """
  Mark this tab of `user_id` as editing single-user (#3387): its rich-text
  blocks could not join the collab room, so it holds none of the room's text.

  `update/4` on the entry `track_editor/4` made, as `focus_block/5` does, so
  peers get one `presence_diff` and re-run their persister election. Returns
  `{:error, :nopresence}` for an untracked caller, which callers may ignore.
  """
  def mark_solo(pid, kind, id, user_id) do
    update(pid, topic(kind, id), user_id, &Map.put(&1, :solo, true))
  end

  @doc "Presence topic for open pop-out preview windows of a content item."
  def preview_topic(kind, id), do: "previewing:#{kind}:#{id}"

  @doc "PubSub topic remote cursor positions are broadcast on for a preview."
  def preview_cursor_topic(kind, id), do: "preview_cursor:#{kind}:#{id}"

  @doc """
  Track an open pop-out preview window for `{kind, id}`. The editor subscribes
  to diffs on this topic so it can skip building preview payloads when no
  window is listening.
  """
  def track_preview(pid, kind, id) do
    topic = preview_topic(kind, id)
    track(pid, topic, "viewer", %{online_at: System.system_time(:second)})
    topic
  end

  @doc """
  Track one identified viewer of a shared preview (#343) under a per-window
  `viewer_key`, carrying the display name + a stable colour so co-viewers see
  who else is watching (and whose cursor is whose). Still lands on
  `preview_topic/2`, so the editor's `previews_open?/2` keeps working.
  """
  def track_preview_viewer(pid, kind, id, viewer_key, user) do
    topic = preview_topic(kind, id)

    track(pid, topic, viewer_key, %{
      viewer_key: viewer_key,
      name: display_name(user),
      color: viewer_color(viewer_key),
      online_at: System.system_time(:second)
    })

    topic
  end

  @doc "The identified viewers currently on a preview, as `%{key, name, color}` maps."
  def preview_viewers(kind, id) do
    kind
    |> preview_topic(id)
    |> list()
    |> Enum.map(fn {key, %{metas: [meta | _]}} ->
      %{key: key, name: Map.get(meta, :name, "Someone"), color: Map.get(meta, :color, "#64748b")}
    end)
    |> Enum.sort_by(& &1.name)
  end

  # A stable colour per viewer key, from a small accessible palette — deterministic
  # so a viewer's colour is the same in every co-viewer's window.
  @palette ~w(#e11d48 #d97706 #16a34a #0891b2 #4f46e5 #9333ea #db2777 #0d9488)
  @doc "A stable display colour for a viewer key."
  def viewer_color(key), do: Enum.at(@palette, :erlang.phash2(key, length(@palette)))

  @doc "Whether any pop-out preview window is open for `{kind, id}`."
  def previews_open?(kind, id) do
    kind |> preview_topic(id) |> list() |> map_size() > 0
  end

  @doc """
  The distinct editors currently on a content item, as
  `%{id, name, block_id, solo?}` maps — `block_id` being the block they last
  focused, or `nil`.

  `solo?` is true only when **every** tab the user has open fell back to
  single-user editing (`mark_solo/4`): one tab still in the room is enough
  for the user to hold the room's text, so they stay a persister candidate.

  `block_id` and `solo` are read with a default rather than off the struct: an
  entry tracked by an older node mid-deploy has no such key, and a roster that
  crashed on it would take the whole editor down for a cosmetic field.
  """
  def editors(kind, id) do
    kind
    |> topic(id)
    |> list()
    |> Enum.map(fn {user_id, %{metas: [meta | _] = metas}} ->
      %{
        id: user_id,
        name: meta.name,
        block_id: Map.get(meta, :block_id),
        solo?: Enum.all?(metas, &Map.get(&1, :solo, false))
      }
    end)
  end

  @doc """
  Rename a tracked preview viewer in place (#379 — a token-preview guest picking
  a display name). Co-viewers see the change via the normal presence diff.
  """
  def rename_preview_viewer(pid, kind, id, viewer_key, name) do
    update(pid, preview_topic(kind, id), viewer_key, fn meta ->
      %{meta | name: display_name(%{name: name})}
    end)
  end

  # Privacy (#214): show the user's chosen display name to other editors, never
  # their email local-part (which leaks the address / naming convention). Falls
  # back to a neutral handle when no name is set — identity stays keyed by user
  # id, so unnamed editors are still tracked distinctly.
  @doc "A display name for a user — their `name`, or a neutral fallback."
  def display_name(%{name: name}) when is_binary(name) and name != "", do: name
  def display_name(_), do: "Someone"
end
