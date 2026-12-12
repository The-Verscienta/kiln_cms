defmodule KilnCMS.Accounts.AdminSignInUnlock do
  @moduledoc """
  Lifts a named account's sign-in pause on an operator's behalf (#2511): the
  run of `User.:lift_sign_in_pause`, behind "Lift sign-in pause" on
  `/editor/accounts`.

  The owner's own remedy is the emailed unlock link
  (`KilnCMS.Accounts.SignInUnlock`). This is for the owner who cannot use it —
  no access to the mailbox right now, or a link that keeps landing in a
  scanner — and asks an operator instead. It does exactly what the link does,
  `KilnCMS.Accounts.AccountThrottle.unlock/1`, and nothing else: no password
  change, no session, no second-factor budget, no free attempts before a
  challenge.

  ## Who may, and on which site

  A **standing** platform admin (`User`'s policy admits platform admins; this
  refuses a temporary one, as `:approve_restore_hold` does). A pause is what
  bounds password guessing against one account, so a temporary grantee who
  could lift it at will could take that bound off any account, an admin's
  included, for as long as the grant lasted.

  Only for an account that belongs to the site the console is served from (a
  membership there, or the legacy no-membership account on the default site:
  `KilnCMS.Security.AuthEvents.member_of/2`), the same rule the emailed link
  follows. The lift is recorded in that site's security log
  (`:sign_in_pause_lifted`, the admin as actor and the account as target), so
  the site's own admins see who lifted their member's pause and when.

  ## What it answers

    * `{:ok, :lifted}` — the account was paused, and is not now;
    * `{:ok, :not_paused}` — it was not paused; the counters were cleared anyway
      (a pause can start between the page's render and the click);
    * `{:error, %Ash.Error.Invalid{}}` — no such account, an erased one, one
      that is not a member of this site, the counter store unreachable (the
      pause is then still on), or a temporary admin.
  """
  use Ash.Resource.Actions.Implementation

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.AuthEvents
  alias KilnCMS.Security.Recorder

  @impl true
  def run(input, _opts, context) do
    user_id = Ash.ActionInput.get_argument(input, :user_id)
    org_id = input.context[Recorder.tenant_key()]

    with :ok <- standing_admin(context.actor),
         {:ok, user} <- fetch(user_id),
         :ok <- liftable(user),
         :ok <- member_here(user, org_id) do
      lift(user, org_id, context.actor, input.context)
    end
  end

  @doc """
  Whether `user` may have its pause lifted from the console on `org_id`: a live
  member of that site. For the page, to explain a disabled button rather than
  let the click fail.
  """
  @spec liftable_here?(User.t(), String.t() | nil) :: boolean()
  def liftable_here?(%User{anonymized_at: nil} = user, org_id) when is_binary(org_id),
    do: not is_nil(AuthEvents.member_of(user, org_id))

  def liftable_here?(_user, _org_id), do: false

  # A system call has no actor; only the console calls this, always with one.
  defp standing_admin(%{} = actor) do
    if RoleGrant.effective_role(actor) == :admin and Map.get(actor, :role) != :admin,
      do: invalid("only a standing admin can lift a sign-in pause — a temporary admin cannot"),
      else: :ok
  end

  defp standing_admin(_none), do: :ok

  defp fetch(user_id) do
    # authorize?: false — read only after the action's own admin-only policy
    # has run, as `KilnCMS.Accounts.AdminPasswordReset` does.
    case KilnCMS.Accounts.get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, %User{} = user} -> {:ok, user}
      _none -> invalid("no account with that id")
    end
  end

  defp liftable(%User{anonymized_at: nil}), do: :ok
  defp liftable(%User{}), do: invalid("this account has been erased")

  defp member_here(user, org_id) do
    if liftable_here?(user, org_id),
      do: :ok,
      else:
        invalid("this account is not a member of this site — lift its pause from its own site")
  end

  defp lift(user, org_id, actor, action_context) do
    address = to_string(user.email)
    was_paused? = AccountThrottle.sign_in_paused?(address)

    case AccountThrottle.unlock(address) do
      :ok ->
        AuthEvents.sign_in_pause_lifted(action_context, org_id, actor, user, was_paused?)
        {:ok, if(was_paused?, do: :lifted, else: :not_paused)}

      {:error, :unavailable} ->
        invalid("the sign-in counters couldn't be reached, so the pause is still on — try again")
    end
  end

  defp invalid(message) do
    {:error,
     Ash.Error.Invalid.exception(
       errors: [Ash.Error.Changes.InvalidArgument.exception(field: :user_id, message: message)]
     )}
  end
end
