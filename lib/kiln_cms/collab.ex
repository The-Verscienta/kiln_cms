defmodule KilnCMS.Collab do
  @moduledoc """
  Collaborative block editing over the one event substrate (Kiln v2 — D5/D14/F).

  `apply_op/4` takes a coarse-grained block operation (add/remove/update/
  reorder), **persists it as a `DocumentEvent`** and broadcasts it over PubSub.
  `KilnCMS.Collab.Locks` guards concurrent block edits.

  Nothing calls `apply_op/4` yet. The editor subscribes via `subscribe/2` for
  the other messages below and saves through the content actions, and it is
  those saves that write the event log: every write that changes a page's or
  post's live blocks records what changed
  (`KilnCMS.CMS.Changes.RecordBlockEvents`). An event `apply_op/4` appended
  carries no `"head"` digest, so the next save of that document starts its log
  over from a snapshot of the stored blocks.

  ## What `topic/2` carries

  Today a subscriber receives:

    * `{:block_op, %{op: op, seq: seq, actor_id: actor_id}}` from `apply_op/4`,
      which nothing calls yet;
    * `{:typing, user_id, name, block_id}`, a comment composer's typing
      indicator;
    * `{:block_thread_changed, block_id}` and `{:block_task_changed, block_id}`
      (`Changes.BroadcastComment`, `Changes.BroadcastTaskBlock`), `block_id`
      `nil` for a document-level one;
    * `{:content_lifecycle, event, id}`, `event` one of `:trashed`,
      `:purged` or `:restored`.

  This list is not a contract, and plugins and overlays get no promise about
  it: a release may add a message, as #2529 added `:content_lifecycle`.
  Anything that subscribes must end its `handle_info/2` with a catch-all
  clause, or the next message it does not know takes it down with a
  `FunctionClauseError`.
  """
  alias KilnCMS.History

  @topic_prefix "content"

  @doc """
  PubSub topic for a document's collaborative session.

  `type` is the editor's content-kind atom (`:page`), or the string form the
  soft-polymorphic resources store it as (`"page"`, from `Comment.content_type`
  / `Task.content_type`) — they interpolate to the same topic, which is what
  lets `Changes.BroadcastComment` and `Changes.BroadcastTaskBlock` reach the
  editors from a resource action without knowing the atom.

  `Changes.BroadcastContentLifecycle` sends `{:content_lifecycle, event, id}`
  here when the document is trashed, purged or restored, with
  `KilnCMS.Firing.Engine.public_type/1` as `type`: a dynamic entry's topic is
  its type definition's name, the `kind` its editors subscribe with.
  """
  @spec topic(atom() | String.t(), term()) :: String.t()
  def topic(type, id), do: "#{@topic_prefix}:#{type}:#{id}"

  @doc "Subscribe the calling process to a document's collaborative events."
  @spec subscribe(atom(), term()) :: :ok | {:error, term()}
  def subscribe(type, id), do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, topic(type, id))

  @doc """
  Apply a block operation: persist it as an event and broadcast it.

  Ops: `{:add_block, block_map, index}`, `{:remove_block, block_id}`,
  `{:update_block, block_id, block_map}`, `{:reorder, [block_id]}`.
  """
  @spec apply_op(atom(), term(), tuple(), keyword()) :: {:ok, KilnCMS.History.DocumentEvent.t()}
  def apply_op(type, id, op, opts \\ []) do
    {kind, payload} = to_event(op)

    # `:org_id` (when the caller provides it) stamps the event with the document's
    # site (epic #336); History reads key on the globally-unique document id.
    {:ok, event} =
      History.record(type, id, kind, payload, actor_id: opts[:actor_id], org_id: opts[:org_id])

    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      topic(type, id),
      {:block_op, %{op: op, seq: event.seq, actor_id: opts[:actor_id]}}
    )

    {:ok, event}
  end

  defp to_event({:add_block, block, index}),
    do: {:block_added, %{"block" => block, "index" => index}}

  defp to_event({:remove_block, block_id}), do: {:block_removed, %{"block_id" => block_id}}

  defp to_event({:update_block, block_id, block}),
    do: {:block_updated, %{"block_id" => block_id, "block" => block}}

  defp to_event({:reorder, order}), do: {:blocks_reordered, %{"order" => order}}
end
