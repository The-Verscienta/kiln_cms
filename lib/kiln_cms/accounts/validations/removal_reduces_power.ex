defmodule KilnCMS.Accounts.Validations.RemovalReducesPower do
  @moduledoc """
  Keeps a membership's removal on `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`
  honest while the console shares an origin (ADR 0093).

  Removing a membership usually takes a tier away. It can also hand one out:
  `KilnCMS.Accounts.Scoping` gives an account with **no memberships at all**
  its `User.role` on the default org (the legacy branch), so removing a
  person's last membership, or a pending or rejected one (which grants
  nothing while it exists), can leave them with a tier they didn't have. Of a
  platform admin the refusal is withholding power from
  (`ConsoleOrigin.withholds?/1`), this refuses those two removals: a row that
  isn't `:active`, and an account's last membership. Every other actor, and
  every removal while the refusal is off, passes.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ConsoleOrigin

  @impl true
  def validate(changeset, _opts, %{actor: actor}) do
    if ConsoleOrigin.withholds?(actor), do: check(changeset.data), else: :ok
  end

  def validate(_changeset, _opts, _context), do: :ok

  defp check(%{status: status}) when status != :active,
    do: {:error, field: :status, message: refusal()}

  defp check(%{user_id: user_id}) do
    # authorize?: false — this counts the account's memberships to decide a
    # refusal, and returns nothing to the caller; an actor-scoped read would
    # see only the actor's own rows and miscount.
    case Accounts.list_memberships_for_user(user_id, authorize?: false, query: [limit: 2]) do
      {:ok, [_, _ | _]} -> :ok
      _last_or_unreadable -> {:error, field: :user_id, message: refusal()}
    end
  end

  defp refusal,
    do:
      "can't be removed while the console shares an origin: removing it could give the account its global role"
end
