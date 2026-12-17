defmodule KilnCMS.Accounts.Validations.LiveWritesKey do
  @moduledoc """
  The mint-time rule for an API key's `live_writes` capability: only a
  `:read_write` key may carry it.

  The capability widens what a write key may do over `/mcp` (see
  `KilnCMS.Accounts.ApiKey`, "Live writes"). A `:read` or `:draft_write` key
  can never write taxonomy or links in the first place, so the flag would
  grant nothing on one, and a key list that shows it there would read as if
  it did. Refused rather than dropped, so a caller learns the key is not what
  they asked for.
  """
  use Ash.Resource.Validation

  @impl true
  def validate(changeset, _opts, _context) do
    if Ash.Changeset.get_attribute(changeset, :live_writes) == true and
         Ash.Changeset.get_attribute(changeset, :access) != :read_write do
      {:error, field: :live_writes, message: "only a read + write key can make live writes"}
    else
      :ok
    end
  end
end
