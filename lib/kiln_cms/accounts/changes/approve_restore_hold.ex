defmodule KilnCMS.Accounts.Changes.ApproveRestoreHold do
  @moduledoc """
  The body of `User.:approve_restore_hold`: a platform admin lifts the hold a
  database restore put on a staff account (`KilnCMS.Accounts.RestoreHold`),
  and the account is emailed a link to set a new password.

  ## On the locked row

  In a `before_action`, on the row read `FOR NO KEY UPDATE` (the lock the
  update takes anyway):

    * an erased account is refused (`Errors.AccountErased`);
    * an account that is not held is refused (`Errors.NotRestoreHeld`): never
      held, or approved already. Decided on the row, not the struct the
      console loaded, so a second click, or two admins at once, cannot write
      over a password the owner has set since;
    * a held one gets a password nobody knows (`RestoreHold.unusable_hash/0`),
      which lifts the hold: the sentinel is gone, and no password signs in
      until the owner sets theirs with the link.

  The struct's `hashed_password` is replaced with the locked row's, so the
  audit event reads `held_since` from the sentinel that was lifted.

  Nothing else changes: role, memberships, grants and second factors are as
  the restore left them, and the authenticator app still works. To narrow
  someone first, use the existing levers before approving; the hold persists
  through them.

  ## The mail, after the commit

  `KilnCMS.Accounts.PasswordResetMail` with the `:restore_approved` kind, under
  the address's reset-mail budget. Outside the transaction, so a mail that
  cannot be queued does not undo the approval: the record's `:mail` metadata
  says what happened (`:sent`, `:over_budget` or `:failed`), and the console
  offers "Send password reset", which works now that the account is not held.
  """
  use Ash.Resource.Change

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.AccountErased
  alias KilnCMS.Accounts.Errors.NotRestoreHeld
  alias KilnCMS.Accounts.PasswordResetMail
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.Recorder

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&approve/1)
    |> Ash.Changeset.after_transaction(&mail/2)
  end

  defp approve(changeset) do
    case locked(changeset.data.id) do
      {:ok, %User{anonymized_at: %DateTime{}}} ->
        Ash.Changeset.add_error(changeset, AccountErased.exception(field: :id))

      {:ok, %User{hashed_password: hash} = row} ->
        if RestoreHold.held?(row) do
          %{changeset | data: %{changeset.data | hashed_password: hash}}
          |> Ash.Changeset.force_change_attribute(:hashed_password, RestoreHold.unusable_hash())
        else
          Ash.Changeset.add_error(changeset, NotRestoreHeld.exception(field: :id))
        end

      {:ok, nil} ->
        Ash.Changeset.add_error(changeset, NotRestoreHeld.exception(field: :id))

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp locked(user_id) do
    # authorize?: false — the system re-read, under a row lock, of the account
    # this platform-admin action (already authorized) is approving. Only
    # `anonymized_at` and `hashed_password` are used, and nothing read leaves here.
    Accounts.get_user(user_id,
      authorize?: false,
      not_found_error?: false,
      query: Ash.Query.lock(User, "FOR NO KEY UPDATE")
    )
  end

  defp mail(changeset, {:ok, %User{} = user}) do
    outcome =
      case PasswordResetMail.send(user, tenant(changeset), :restore_approved) do
        :sent ->
          :sent

        :over_budget ->
          Logger.warning("Restore-hold approval mail not sent: over the address's budget")
          :over_budget

        {:error, reason} ->
          Logger.warning("Restore-hold approval mail not sent: #{inspect(reason_class(reason))}")
          :failed
      end

    {:ok, Ash.Resource.put_metadata(user, :mail, outcome)}
  end

  defp mail(_changeset, result), do: result

  # The site the console was opened on, for the mail's branding; `nil` brands
  # it as the operator default.
  defp tenant(changeset), do: changeset.tenant || changeset.context[Recorder.tenant_key()]

  defp reason_class({:enqueue, _error}), do: :enqueue
  defp reason_class(reason), do: reason
end
