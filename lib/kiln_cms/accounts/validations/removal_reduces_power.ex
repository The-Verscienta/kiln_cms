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
  isn't `:active`, and an account's last membership. A last membership passes
  when the account has nothing of its own to fall back to: a plain `:viewer`,
  with no live temporary role and nothing else set on the account. That is
  every self-registered reader (ADR 0118). Every other actor, and every
  removal while the refusal is off, passes.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.Accounts.RoleGrant

  @impl true
  def validate(changeset, _opts, %{actor: actor}) do
    if ConsoleOrigin.withholds?(actor), do: check(changeset.data), else: :ok
  end

  def validate(_changeset, _opts, _context), do: :ok

  # Anything but `:active`, a status this release does not know (#3508)
  # included: such a row grants nothing while it exists, as a pending one does.
  defp check(%{status: status}) when status != :active,
    do: {:error, field: :status, message: refusal()}

  defp check(%{user_id: user_id}) do
    # authorize?: false — this counts the account's memberships to decide a
    # refusal, and returns nothing to the caller; an actor-scoped read would
    # see only the actor's own rows and miscount.
    case Accounts.list_memberships_for_user(user_id, authorize?: false, query: [limit: 2]) do
      {:ok, [_, _ | _]} -> :ok
      {:ok, _last} -> check_fallback(user_id)
      _unreadable -> refuse_user()
    end
  end

  defp check_fallback(user_id) do
    # authorize?: false — the account as stored, only to decide the refusal
    case Accounts.get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, %{role: :viewer, audiences: []} = user} ->
        if RoleGrant.live?(user), do: refuse_user(), else: :ok

      _other ->
        refuse_user()
    end
  end

  defp refuse_user, do: {:error, field: :user_id, message: refusal()}

  defp refusal,
    do:
      "can't be removed while the console shares an origin: removing it could give the account its global role"
end
