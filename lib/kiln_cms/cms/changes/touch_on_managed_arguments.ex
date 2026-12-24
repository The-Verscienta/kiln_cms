defmodule KilnCMS.CMS.Changes.TouchOnManagedArguments do
  @moduledoc """
  Stamps `updated_at` when the caller supplied one of the named relationship
  arguments, so a write that carries nothing else still updates its row (#3900).

  JSON:API and GraphQL run an update as a bulk update. When no column changes,
  Ash's bulk path skips the `UPDATE` statement and goes straight on to
  `manage_relationship`. Any filter the action put on the row is skipped with
  it, so a request that only changed tags tagged a media item someone had
  trashed since the request read it. With a changed column the `UPDATE` runs
  first, matches nothing on a trashed row, and the relationships are left alone.
  It also locks the row, so a trash can't land between it and the tags.

      change {TouchOnManagedArguments,
        arguments: [:tag_ids, :add_tag_ids, :remove_tag_ids]}

  Any supplied value counts, `[]` and `nil` included: on a complete-set
  argument both clear the relationship. An argument the caller left out doesn't.

  Core's content actions that take such arguments don't need this: their
  `optimistic_lock` changes `lock_version` on every write. An overlay's own
  action that manages a relationship needs one or the other
  (`docs/overlay-contract.md`).
  """
  use Ash.Resource.Change

  @impl true
  def init(opts) do
    case Keyword.fetch(opts, :arguments) do
      {:ok, arguments} when is_list(arguments) and arguments != [] -> {:ok, opts}
      _ -> {:error, ":arguments must be a non-empty list of argument names"}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    if Enum.any?(opts[:arguments], &supplied?(changeset, &1)),
      do: Ash.Changeset.force_change_attribute(changeset, :updated_at, DateTime.utc_now()),
      else: changeset
  end

  defp supplied?(changeset, argument),
    do: match?({:ok, _value}, Ash.Changeset.fetch_argument(changeset, argument))
end
