defmodule KilnCMS.Provenance.SigningKey.Changes.CheckForgettable do
  @moduledoc """
  Refuses a `:forget` of any row but a retired one whose sealed public half
  opens with none of the configured secrets
  (`KilnCMS.Provenance.Errors.SigningKeyRefused`). Judged on the row as locked:
  declare it after `get_and_lock_for_update()`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.StoredKeys

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn %{data: row} = changeset ->
      case refusal(row) do
        nil ->
          changeset

        reason ->
          Ash.Changeset.add_error(changeset, SigningKeyRefused.exception(reason: reason))
      end
    end)
  end

  @doc "Why `row` can't be forgotten, or `nil` when it can be."
  @spec refusal(KilnCMS.Provenance.SigningKey.t()) :: SigningKeyRefused.reason() | nil
  def refusal(%{status: :retired} = row) do
    case StoredKeys.check(row) do
      {:error, :undecryptable} -> nil
      {:error, :mismatch} -> :mismatch
      {:ok, _public} -> :opens
    end
  end

  def refusal(_active), do: :active
end
