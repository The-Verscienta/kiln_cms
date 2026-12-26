defmodule KilnCMS.Provenance.SigningKey.Changes.RetireReplaced do
  @moduledoc """
  Retires the key a `:rotate` replaces and erases its private half, in the
  action's transaction and before the new row is inserted: only one row can be
  active.

  The retired row's key id stays in the changeset for the security event
  (`replaced_key_id/1`).

  The update names the status it expects. Of two rotations at once the second
  waits for the first one's row lock, then matches no row and is refused
  (`:not_active`), so a key is never replaced twice.

  Through Ecto rather than an action, so that there is no `:retire` action to
  call: retiring a key without putting another in its place would leave nothing
  signing.
  """
  use Ash.Resource.Change

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.SigningKey

  @context_key :provenance_replaced_key_id

  @doc "The key id of the row a `:rotate` has retired, as the row had it."
  @spec replaced_key_id(Ash.Changeset.t()) :: String.t() | nil
  def replaced_key_id(changeset), do: changeset.context[@context_key]

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &retire/1)

  defp retire(changeset) do
    replaced = Ash.Changeset.get_argument(changeset, :replaced_id)
    alg = Ash.Changeset.get_attribute(changeset, :alg)
    now = DateTime.utc_now()

    active =
      from k in SigningKey,
        where: k.id == ^replaced and k.alg == ^alg and k.status == ^:active,
        select: k.key_id

    case KilnCMS.Repo.update_all(active,
           set: [
             status: :retired,
             retired_at: now,
             private_key_encrypted: nil,
             updated_at: now
           ]
         ) do
      {1, [key_id]} ->
        Ash.Changeset.set_context(changeset, %{@context_key => key_id})

      {0, _} ->
        Ash.Changeset.add_error(changeset, SigningKeyRefused.exception(reason: :not_active))
    end
  end
end
