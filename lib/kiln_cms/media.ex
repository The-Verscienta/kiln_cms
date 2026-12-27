defmodule KilnCMS.Media do
  @moduledoc """
  The media pipeline behind `KilnCMS.CMS.MediaItem`: `KilnCMS.Media.Ingest`
  stores an upload, `KilnCMS.Media.VariantWorker` and `KilnCMS.Media.AVWorker`
  derive its variants, poster and dimensions, `KilnCMS.Media.AVStripWorker`
  strips an A/V upload's metadata and releases its quarantine,
  `KilnCMS.Media.QuarantineReaper` removes a quarantine that never cleared, and
  `KilnCMS.Media.Regeneration` re-enqueues that work over a library. What is
  still owed to an item is recorded on it (`KilnCMS.Media.Derivation`), and
  `KilnCMS.Media.DeriveSweepWorker` asks again after a storage outage.

  This module holds the one thing they share: the actor that pipeline runs as
  (#1659).
  """

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor the media pipeline runs as: the workers' re-read of the item they
  were enqueued for, their `:record_processing` and `:release_quarantine`
  writes, the record of outstanding derivation and its sweep (#3295), the
  regeneration scan, and the strip's and the reaper's
  `:purge_quarantined`.

  A `KilnCMS.SystemActor`, admitted by action name on `CMS.MediaItem` (see
  `docs/policy-matrix.md`, "The system actor"), rather than `authorize?:
  false`, which would skip every policy on it. It may not run `:update`
  (which can gate an item and relocate its blob), `:update_metadata`, the soft
  `:destroy`, the trash's `:purge`, or `:purge_quarantined` on an item that is
  not quarantined.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:media)
      actor -> actor
    end
  end

  @doc """
  Whether `item`'s original is held in **private** storage: a gated item
  (`audience` other than `:public`) or one still quarantined. Those bytes
  are reached through `KilnCMS.Storage.fetch_private/2` and removed with
  `KilnCMS.Storage.delete_private/2`, never at the item's public key.
  """
  @spec private_original?(map()) :: boolean()
  def private_original?(item), do: item.quarantined == true or item.audience != :public

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process. It exists so a test can take the grant away and prove that the
  # reads a worker decides on fail CLOSED rather than filtering to "gone",
  # which is how a refused read answers. Process-local, and nothing on a
  # request path calls it; code that could call it could equally pass any
  # actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end
end
