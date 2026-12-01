defmodule KilnCMS.Backups.OperationHold.Changes.From do
  @moduledoc """
  The status guard of every `KilnCMS.Backups.OperationHold` transition: the
  row must be in one of `from:` **as locked**. A status this release doesn't
  know (`KilnCMS.Types.UnknownAtom`) is in none, so no transition moves such
  a row, `:release` included.

  It runs in a `before_action`, declared after `get_and_lock_for_update()`,
  so it judges the row the transaction holds, not the struct the caller read
  (a validation would run before the lock). Anything else is refused with
  `Ash.Error.Changes.StaleRecord` and nothing is written: a release racing
  `:fail_operation`, or the sweeper abandoning a hold the operation is
  claiming, is decided by whichever locks the row first.

  Also judged on the locked row:

    * `also: [status: error]` admits a row in `status` only when its `error`
      is exactly `error` (a hold the sweeper marked `swept:stuck`).
    * `claimed: [status: error]` admits a row in `status` only when its
      `keep_token` is saved and this change records exactly `error` (the
      sweeper's `swept:claim`). A change that records that `error` is
      admitted from nowhere else, `from:` included: the sweeper may have
      read a claim that has started its operation since, and that one is
      running, not interrupted.
    * `token: :none` refuses a row whose `keep_token` is saved, and
      `token: :saved` one without it, unless the action's `allow_unpinned`
      argument is true.
  """
  use Ash.Resource.Change

  @impl true
  def init(opts) do
    case Keyword.get(opts, :from) do
      [_ | _] -> {:ok, opts}
      other -> {:error, "from: must be a non-empty list of statuses, got: #{inspect(other)}"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.before_action(changeset, fn %{data: hold} = changeset ->
      if status?(hold, changeset, opts) and token?(opts[:token], hold, changeset) do
        changeset
      else
        Ash.Changeset.add_error(
          changeset,
          Ash.Error.Changes.StaleRecord.exception(resource: changeset.resource)
        )
      end
    end)
  end

  defp status?(%{status: status} = hold, changeset, opts) do
    claimed = Keyword.get(opts, :claimed, [])
    error = Map.get(changeset.attributes, :error)

    if error in Keyword.values(claimed) do
      is_binary(hold.keep_token) and {status, error} in claimed
    else
      status in Keyword.fetch!(opts, :from) or
        {status, hold.error} in Keyword.get(opts, :also, [])
    end
  end

  defp token?(nil, _hold, _changeset), do: true
  defp token?(:none, hold, _changeset), do: is_nil(hold.keep_token)

  defp token?(:saved, hold, changeset) do
    is_binary(hold.keep_token) or
      Ash.Changeset.get_argument(changeset, :allow_unpinned) == true
  end
end
