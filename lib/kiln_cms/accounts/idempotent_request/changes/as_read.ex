defmodule KilnCMS.Accounts.IdempotentRequest.Changes.AsRead do
  @moduledoc """
  Writes the ledger row only while it is as the caller read it (#3508): a
  compare-and-swap on `status` and `updated_at`, which every claim, takeover and
  settlement moves.

  Without it a takeover could overwrite a settlement, or a second takeover, that
  committed since the read, and run the write a second time; and a slow request
  that lost its claim could overwrite, or delete, the row of the one that took
  it over. A miss is an `Ash.Error.Changes.StaleRecord`.
  """
  use Ash.Resource.Change

  import Ash.Expr

  @impl true
  def change(%{data: read} = changeset, _opts, _context) do
    Ash.Changeset.filter(
      changeset,
      expr(status == ^read.status and updated_at == ^read.updated_at)
    )
  end
end
