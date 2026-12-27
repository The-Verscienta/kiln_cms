defmodule KilnCMS.History.Changes do
  @moduledoc """
  A document's event log as a list of saves, for the editor's read-only
  Changes list (`KilnCMS.History.changes/3`).

  One save is one recorded batch: every event up to and including the one
  that carries `"head"` (`KilnCMS.CMS.Changes.RecordBlockEvents` puts it on
  the last event of each batch). The head event's sequence number is the only
  cut at which `KilnCMS.History.replay/3` answers a state the document held;
  a cut inside a batch folds half a save.

  Works from each event's `seq`, `kind`, `actor_id`, `inserted_at` and `head`
  alone. The payloads are never needed here, and a snapshot's is the whole
  document.
  """

  @typedoc """
  One save. `seq` is its last event's. The counts are of top-level blocks;
  `replaced?` is a save recorded as a whole copy of the list, with no
  block-by-block detail to count.
  """
  @type save :: %{
          seq: pos_integer(),
          at: DateTime.t(),
          actor_id: Ecto.UUID.t() | nil,
          added: non_neg_integer(),
          removed: non_neg_integer(),
          updated: non_neg_integer(),
          reordered?: boolean(),
          replaced?: boolean()
        }

  @typedoc """
  Whether the document has saves the list leaves out: `:more` when the list
  was cut at its limit, `:pruned` when the log itself no longer reaches the
  document's first event (`KilnCMS.History.prune/1`), `:none` otherwise.
  """
  @type older :: :none | :more | :pruned

  @type t :: %{saves: [save()], older: older()}

  @doc """
  Group `events`, **newest first**, into saves, newest first, at most
  `:limit` of them.

  `:complete?` says the events reach back to the oldest one the log holds.
  When they do not (the read was cut off), the oldest group may be the tail
  of a batch and is left out.

  Events newer than the newest head belong to no finished save and are left
  out as well.

  Unless the events reach the document's first one (`seq` 1), a save older
  than the oldest snapshot among them is left out too: it has nothing to
  replay from.
  """
  @spec list([map()], keyword()) :: t()
  def list(events, opts) do
    limit = Keyword.fetch!(opts, :limit)
    complete? = Keyword.fetch!(opts, :complete?)

    batches =
      events
      |> Enum.drop_while(&is_nil(&1.head))
      |> batches()

    # The cut-off group last: it is no save to list, but a snapshot in it is
    # still one the saves above it replay from.
    batches = if from_first_event?(events, complete?), do: batches, else: replayable(batches)
    batches = if complete?, do: batches, else: Enum.drop(batches, -1)

    %{
      saves: batches |> Enum.take(limit) |> Enum.map(&save/1),
      older: older(events, batches, limit, complete?)
    }
  end

  defp from_first_event?([], _complete?), do: true
  defp from_first_event?(events, complete?), do: complete? and List.last(events).seq == 1

  # A replay starts at the newest snapshot at or before its cut, or at an
  # empty document when there is none. That is right for a log that starts at
  # its first event and wrong for one that does not: a prune deletes oldest
  # first in separate statements, and one that stopped halfway leaves block
  # events with no snapshot under them, which fold onto nothing into a state
  # the document never held. So unless the events reach the first one, a save
  # older than the oldest snapshot among them is not listed.
  defp replayable(batches) do
    batches
    |> Enum.reverse()
    |> Enum.drop_while(fn batch -> not Enum.any?(batch, &(&1.kind == :snapshot)) end)
    |> Enum.reverse()
  end

  # Each batch newest event first: its head event, then the events before it
  # down to the previous head.
  defp batches(events) do
    events
    |> Enum.chunk_while(
      [],
      fn
        %{head: nil} = event, batch -> {:cont, [event | batch]}
        event, [] -> {:cont, [event]}
        event, batch -> {:cont, Enum.reverse(batch), [event]}
      end,
      fn
        [] -> {:cont, []}
        batch -> {:cont, Enum.reverse(batch), []}
      end
    )
  end

  defp older(_events, batches, limit, complete?)
       when length(batches) > limit or not complete?,
       do: :more

  defp older([], _batches, _limit, _complete?), do: :none

  defp older(events, _batches, _limit, _complete?) do
    if List.last(events).seq > 1, do: :pruned, else: :none
  end

  defp save([head | _earlier] = batch) do
    kinds = Enum.map(batch, & &1.kind)

    %{
      seq: head.seq,
      at: head.inserted_at,
      actor_id: head.actor_id,
      added: Enum.count(kinds, &(&1 == :block_added)),
      removed: Enum.count(kinds, &(&1 == :block_removed)),
      updated: Enum.count(kinds, &(&1 == :block_updated)),
      reordered?: :blocks_reordered in kinds,
      # A snapshot ahead of block events is the baseline a log that was behind
      # the document starts from, not what the save did.
      replaced?: Enum.all?(kinds, &(&1 == :snapshot))
    }
  end
end
