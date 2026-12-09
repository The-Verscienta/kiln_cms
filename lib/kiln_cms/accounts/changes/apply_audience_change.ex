defmodule KilnCMS.Accounts.Changes.ApplyAudienceChange do
  @moduledoc """
  Adds and removes audiences on a membership as the row stands now, for
  `OrgMembership.:change_audiences` (#3394).

  The console's audiences panel used to write exactly the boxes it posted, so
  anything written after the page rendered was overwritten: a second admin's
  save, a billing recompute, an approval. Now the page sends what each box
  showed beside what it says, the caller turns that into the `:add` and
  `:remove` arguments, and this applies only those to the stored set.

  In a `before_action` hook, declared **after** `get_and_lock_for_update()`, so
  it runs on the row re-read and locked for the rest of the transaction rather
  than on the struct the caller holds. Two writers of one row then queue on the
  lock, and the second applies its change to what the first committed.

  The result is written with `force_change_attribute`: the hook runs on the
  re-read row, and Ash drops a change equal to the data it was built on. An
  audience both added and removed is added. Only configured audiences are
  kept, each once and in a stable order, as `KilnCMS.Accounts.SiteAudiences`
  writes them.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS.Audiences

  @impl true
  def change(changeset, _opts, _context) do
    add = list(Ash.Changeset.get_argument(changeset, :add))
    remove = list(Ash.Changeset.get_argument(changeset, :remove))

    Ash.Changeset.before_action(changeset, fn changeset ->
      audiences = apply_change(changeset.data.audiences, add, remove)
      Ash.Changeset.force_change_attribute(changeset, :audiences, audiences)
    end)
  end

  @doc """
  `stored` with `remove` taken out and `add` put in, normalized.
  """
  @spec apply_change([atom()] | nil, [atom()], [atom()]) :: [atom()]
  def apply_change(stored, add, remove) do
    known = Audiences.all()

    stored
    |> list()
    |> Enum.reject(&(&1 in remove))
    |> Enum.concat(add)
    |> Enum.filter(&(&1 in known))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []
end
