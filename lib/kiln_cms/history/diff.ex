defmodule KilnCMS.History.Diff do
  @moduledoc """
  The events that turn one block list into another (Kiln v2, decision D14).

  Both lists are canonical (`KilnCMS.CMS.TypedBlocks.canonical/1`), and the
  diff is by top-level block id: a change anywhere inside a block, a nested
  child included, is a `:block_updated` of its top-level ancestor.

  Folding the events over `pre` (`KilnCMS.History.replay/3`) gives exactly
  `post`, order included. They come out in the one order that makes each
  `:block_added` index right: removals, then updates, then one
  `:blocks_reordered` if the blocks that stayed changed places, then the
  additions from the front of `post` to the back, so that every block ahead of
  an addition is already in place when it is inserted.
  """

  @type event :: {atom(), map()}

  @doc """
  The events from `pre` to `post`, or `:snapshot` when ids cannot carry the
  change:

    * a block in either list has no id, or two share one, so an event could
      not name its block;
    * both lists hold blocks and none is in both. A write without ids (an API
      client that sends none, a `body_markdown` write) gets a fresh id for
      every block, and removing and adding each of them says less than one
      snapshot does.
  """
  @spec events([map()], [map()]) :: {:ok, [event()]} | :snapshot
  def events(pre, post) when is_list(pre) and is_list(post) do
    pre_ids = ids(pre)
    post_ids = ids(post)

    cond do
      not addressable?(pre_ids) or not addressable?(post_ids) -> :snapshot
      pre != [] and post != [] and disjoint?(pre_ids, post_ids) -> :snapshot
      true -> {:ok, diff(pre, pre_ids, post, post_ids)}
    end
  end

  defp diff(pre, pre_ids, post, post_ids) do
    before = Map.new(pre, &{&1["id"], &1})
    kept_before = Enum.filter(pre_ids, &(&1 in post_ids))
    kept_after = Enum.filter(post_ids, &is_map_key(before, &1))

    removed = for id <- pre_ids, id not in post_ids, do: {:block_removed, %{"block_id" => id}}

    updated =
      for %{"id" => id} = block <- post, is_map_key(before, id), before[id] != block do
        {:block_updated, %{"block_id" => id, "block" => block}}
      end

    reordered =
      if kept_before == kept_after,
        do: [],
        else: [{:blocks_reordered, %{"order" => kept_after}}]

    added =
      for {%{"id" => id} = block, index} <- Enum.with_index(post), not is_map_key(before, id) do
        {:block_added, %{"block" => block, "index" => index}}
      end

    removed ++ updated ++ reordered ++ added
  end

  defp ids(blocks), do: Enum.map(blocks, &Map.get(&1, "id"))

  defp addressable?(ids),
    do: Enum.all?(ids, &(is_binary(&1) and &1 != "")) and ids == Enum.uniq(ids)

  defp disjoint?(pre_ids, post_ids), do: not Enum.any?(pre_ids, &(&1 in post_ids))
end
