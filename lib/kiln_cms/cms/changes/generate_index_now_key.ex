defmodule KilnCMS.CMS.Changes.GenerateIndexNowKey do
  @moduledoc """
  Gives a `KilnCMS.CMS.SiteIndexNow` row its key (#2257): 32 random hex
  characters, when the row has none. With `force: true` (the `regenerate_key`
  action) it replaces the stored one.

  On the `:save` upsert the changeset's data is a fresh struct, so this sets a
  key on every save; `key` is not among the upsert's fields, so a row that
  already has one keeps it.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _context) do
    if Keyword.get(opts, :force, false) or is_nil(Map.get(changeset.data, :key)) do
      Ash.Changeset.force_change_attribute(changeset, :key, new_key())
    else
      changeset
    end
  end

  @doc "A new IndexNow key: 32 lowercase hex characters."
  @spec new_key() :: String.t()
  def new_key, do: 16 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
end
