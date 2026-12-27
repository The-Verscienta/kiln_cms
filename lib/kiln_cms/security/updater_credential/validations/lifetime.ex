defmodule KilnCMS.Security.UpdaterCredential.Validations.Lifetime do
  @moduledoc """
  The lifetime of a `KilnCMS.Security.UpdaterCredential` at `:mint`:
  `expires_at` is in the future and at most
  `KilnCMS.Security.UpdaterCredential.max_ttl_days/0` days away. A missing
  one is the attribute's own error.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Security.UpdaterCredential

  @impl true
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :expires_at) do
      %DateTime{} = expires_at -> bounded(expires_at, DateTime.utc_now())
      _missing -> :ok
    end
  end

  defp bounded(expires_at, now) do
    days = UpdaterCredential.max_ttl_days()

    cond do
      not DateTime.after?(expires_at, now) ->
        {:error, field: :expires_at, message: "must be in the future"}

      DateTime.after?(expires_at, DateTime.add(now, days, :day)) ->
        {:error,
         field: :expires_at, message: "may be at most %{days} days away", vars: [days: days]}

      true ->
        :ok
    end
  end
end
