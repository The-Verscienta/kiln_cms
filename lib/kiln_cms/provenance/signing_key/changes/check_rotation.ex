defmodule KilnCMS.Provenance.SigningKey.Changes.CheckRotation do
  @moduledoc """
  Refuses a `:rotate` that can't or mustn't happen
  (`KilnCMS.Provenance.Errors.SigningKeyRefused`): the state doesn't allow it
  (`KilnCMS.Provenance.MlDsaKey.rotation_refusal/0`), or the row named isn't the
  active one.

  In a before-action hook, not a validation: those run before the caller is
  authorized, and would tell anyone what state the keys are in.
  """
  use Ash.Resource.Change

  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.MlDsaKey

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &check/1)

  defp check(changeset) do
    replaced = Ash.Changeset.get_argument(changeset, :replaced_id)

    case MlDsaKey.replaceable() do
      {:ok, %{id: ^replaced}} -> changeset
      {:ok, _another} -> refuse(changeset, :not_active)
      {:error, reason} -> refuse(changeset, reason)
    end
  end

  defp refuse(changeset, reason),
    do: Ash.Changeset.add_error(changeset, SigningKeyRefused.exception(reason: reason))
end
