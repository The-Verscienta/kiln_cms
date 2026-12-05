defmodule KilnCMS.CMS.Changes.BroadcastContentLifecycle do
  @moduledoc """
  Tells every editor open on a document that it was trashed, purged or
  restored, so an editor learns it the moment it happens rather than on its
  next write (#2529).

  Attached to `:destroy` (`event: :trashed`), `:purge` (`event: :purged`) and
  `:restore` (`event: :restored`) in `KilnCMS.CMS.Content`. It hangs off the
  actions, not the editor, for the reason `BroadcastTaskBlock` does: most
  trashes never pass through an editor. The bulk bar, the JSON:API and GraphQL
  deletes, account removal and the `sweep_untitled`/`purge_trashed` triggers
  all run these actions, and each runs this hook once per record.

  Rides `KilnCMS.Collab.topic/2` (`content:<kind>:<id>`), the topic every
  content editor is already subscribed to for block ops. `kind` is
  `KilnCMS.Firing.Engine.public_type/1`: the compiled type's name, or the
  owning type definition's name for a dynamic entry, archived types included.
  That is the string form of the `kind` the editors subscribe with.

  ## What gets broadcast

  `{:content_lifecycle, event, id}` and nothing else. The message carries no
  row: a receiver re-reads the document with its own actor and decides from
  what it can see, which also guards against a trash and a restore arriving
  out of order.

  ## `after_transaction`, deliberately

  Heard before the commit, an editor's re-read would still find the row live.
  A failed or refused write broadcasts nothing (the `{:error, _}` clause falls
  through), and inside a transaction this action did not open the broadcast
  goes through `KilnCMS.AfterCommit.run/1`, so a rollback sends nothing.

  ## Known limits

  A trash that skips the action (a raw SQL update) or a message lost between
  nodes reaches nobody. Editors then still learn it on their next write, the
  check #2332 added.
  """
  use Ash.Resource.Change

  alias KilnCMS.Collab
  alias KilnCMS.Firing.Engine

  @impl true
  def init(opts) do
    if opts[:event] in [:trashed, :purged, :restored] do
      {:ok, opts}
    else
      {:error, "event must be one of :trashed, :purged or :restored"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    event = opts[:event]

    changeset
    |> ensure_type_fields()
    |> Ash.Changeset.after_transaction(fn changeset, result ->
      broadcast(changeset, result, event)
    end)
  end

  # A dynamic entry's topic needs its type definition, and the JSON:API,
  # GraphQL and AshAi paths pass a narrow select. A compiled type's name is
  # on the module, so nothing has to be selected for it.
  defp ensure_type_fields(%Ash.Changeset{resource: resource} = changeset) do
    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      Ash.Changeset.ensure_selected(changeset, [:org_id, :type_definition_id])
    else
      changeset
    end
  end

  defp broadcast(_changeset, {:ok, record} = result, event) do
    topic = Collab.topic(Engine.public_type(record), record.id)

    KilnCMS.AfterCommit.run(fn ->
      Phoenix.PubSub.broadcast(KilnCMS.PubSub, topic, {:content_lifecycle, event, record.id})
    end)

    result
  end

  defp broadcast(_changeset, other, _event), do: other
end
