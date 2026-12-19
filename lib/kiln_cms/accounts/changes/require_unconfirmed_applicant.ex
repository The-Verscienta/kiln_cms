defmodule KilnCMS.Accounts.Changes.RequireUnconfirmedApplicant do
  @moduledoc """
  A rejection that applies only to an applicant who has **not** confirmed
  their address, checked under the account's lock (#2515), on
  `OrgMembership.:reject_registration`.

  The bulk rejection of "every unconfirmed registration older than N days"
  (`KilnCMS.Accounts.Registrations.bulk_reject/3`) chooses its rows with a
  plain read. An applicant can confirm between that read and their row's
  turn, and would then be rejected, and mailed the rejection, by a run that
  promised to leave confirmed applicants alone. So that run sets
  `require_unconfirmed: true` in the action's context, and this change takes
  the account's row `FOR UPDATE` (`AccountLock.exclusive/1`), which waits for
  a confirmation in flight and holds off the next one, and refuses the
  rejection when the account is now confirmed (`RegistrationRefused`
  `:confirmed`). The run counts that row as skipped.

  Declared before `get_and_lock_for_update()`, so the lock order stays the
  account's row first, then the membership's. Without the flag it does
  nothing: a single rejection, or a selected row, may reject anyone.

  ## `always?: true`

  On `OrgMembership.:expire_registration` (#2515), which exists only to turn
  away unconfirmed applicants: the check runs whatever the context says, so
  no caller can leave it off.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.AccountLock
  alias KilnCMS.Accounts.Errors.RegistrationRefused

  @context_key :require_unconfirmed

  @doc "The context key that asks for the check: `context: %{require_unconfirmed: true}`."
  @spec context_key() :: atom()
  def context_key, do: @context_key

  @impl true
  def init(opts) do
    if is_boolean(Keyword.get(opts, :always?, false)),
      do: {:ok, opts},
      else: {:error, "always?: must be a boolean"}
  end

  @impl true
  def change(changeset, opts, _context) do
    if Keyword.get(opts, :always?, false) or changeset.context[@context_key] == true,
      do: Ash.Changeset.before_action(changeset, &check/1),
      else: changeset
  end

  @impl true
  def atomic(_changeset, _opts, _context),
    do: {:not_atomic, "locks the applicant's account before the rejection"}

  defp check(changeset) do
    case AccountLock.exclusive(changeset.data.user_id) do
      {:ok, %{confirmed?: true}} ->
        Ash.Changeset.add_error(
          changeset,
          RegistrationRefused.exception(field: :status, reason: :confirmed)
        )

      _unconfirmed_or_gone ->
        changeset
    end
  end
end
