defmodule KilnCMS.Accounts.Changes.ResetSecondFactor do
  @moduledoc """
  The body of `User.:reset_second_factor` (#2536): a standing platform admin
  resets the two-step sign-in of someone who has lost their authenticator app
  **and** every recovery code, and has no passkey left to sign in with. Once a
  site requires a second factor (#2247), that person has no other way back.

  ## On the locked row, before the write

  In a `before_action` (after authorization, so a person who may not reset
  anyone is told that rather than any of this), on the account's row read
  `FOR NO KEY UPDATE`, the lock the update takes anyway:

    * the admin's **own** account is refused: they reset their own factor in
      Settings, where turning the authenticator app off asks for a code;
    * an **erased** account is refused (`Errors.AccountErased`);
    * an account that is not a live member of the site the console is served
      from (`KilnCMS.Accounts.AdminSignInUnlock.liftable_here?/2`, the same
      rule as lifting a sign-in pause) is refused: the reset is recorded in
      that site's security log, so it is done from a site the person belongs
      to;
    * an account with **nothing to reset** (no confirmed authenticator app, no
      recovery code, no passkey) is refused with `Errors.NothingToReset`, so
      no event is recorded, no session ends and no one is mailed.

  The TOTP columns are copied from the locked row onto the changeset's `data`
  before they are set to empty, for the reason
  `Changes.ForgetPriorCredentials` gives: Ash drops a change equal to `data`,
  so clearing against a struct the console loaded before the person enrolled
  would write nothing. The plaintext legacy columns go too. The counts the
  event reports (`totp`, `recovery_codes`, `passkeys`) are taken from that row
  and the passkeys read under the lock, and wait in the changeset context.

  A passkey registration takes the same row `FOR SHARE`
  (`Changes.GuardAccountTakeover`), so one in flight either commits before the
  lock and is removed here, or waits until the reset commits.

  ## The passkeys, inside the transaction

  In an `after_action`, each passkey read under the lock is destroyed through
  `Passkey.:forget_on_second_factor_reset`, as
  `SystemActor.new(:second_factor_reset)`, which that action admits and
  nothing else does. It is declared above the admin bypass, so no person can
  reach it to skip `:destroy`'s step-up. The read fails closed
  (`authorize_with: :error`), and any error rolls the whole reset back: the
  admin is told it failed rather than that it worked over a passkey that still
  signs in.

  API keys and push devices are left alone: neither is a second factor.

  ## What the action declares around it

  The step-up (`KilnCMS.CMS.Changes.SaverVerifiedSecondFactor`: the admin's own
  factor, verified in the last 15 minutes or given as a code),
  `Validations.StandingAdminOnly`, `Changes.RevokeAllTokens`,
  `Changes.EvictSessions` (`:second_factor_reset`, after the commit), the
  `second_factor_reset` event in the site's log and the instance log, and the
  owner's mail (`Changes.NotifyFactorRemoved`, `kind: :reset`).
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AdminSignInUnlock
  alias KilnCMS.Accounts.Errors.AccountErased
  alias KilnCMS.Accounts.Errors.NothingToReset
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.Recorder

  @totp_cleared [
    totp_secret: nil,
    legacy_totp_secret: nil,
    totp_confirmed_at: nil,
    totp_pending_secret: nil,
    legacy_totp_pending_secret: nil,
    totp_recovery_hashes: []
  ]

  @counts :second_factor_reset_counts
  @passkeys :second_factor_reset_passkeys

  @own_account "is your own account — reset your own two-step sign-in in Settings, where turning it off asks for a code"
  @not_member "this account isn't a member of this site — reset its two-step sign-in from the console of a site it belongs to"

  @doc """
  The counts the reset recorded, from the changeset an `after_action` or
  `after_transaction` hook receives: `%{"totp" => 0 | 1, "recovery_codes" =>
  n, "passkeys" => n}`. Empty before the reset has run.
  """
  @spec counts(Ash.Changeset.t()) :: %{optional(String.t()) => non_neg_integer()}
  def counts(changeset), do: Map.get(changeset.context, @counts, %{})

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_action(&reset/1)
    |> Ash.Changeset.after_action(&forget_passkeys/2)
  end

  defp reset(changeset) do
    with :ok <- not_own(changeset),
         {:ok, row} <- locked(changeset.data.id),
         :ok <- live(row),
         :ok <- member_here(row, changeset),
         {:ok, passkeys} <- passkeys(row, changeset) do
      clear(changeset, row, passkeys)
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp clear(changeset, row, passkeys) do
    counts = %{
      "totp" => if(row.totp_confirmed_at, do: 1, else: 0),
      "recovery_codes" => length(row.totp_recovery_hashes || []),
      "passkeys" => length(passkeys)
    }

    if Enum.all?(counts, fn {_kind, count} -> count == 0 end) do
      Ash.Changeset.add_error(changeset, NothingToReset.exception(field: :id))
    else
      fresh_totp = Map.take(row, Keyword.keys(@totp_cleared))

      %{changeset | data: struct(changeset.data, fresh_totp)}
      |> Ash.Changeset.force_change_attributes(@totp_cleared)
      |> Ash.Changeset.set_context(%{@counts => counts, @passkeys => passkeys})
    end
  end

  defp not_own(changeset) do
    case changeset.context[:private][:actor] do
      %User{id: id} when id == changeset.data.id -> {:error, field: :id, message: @own_account}
      _someone_else -> :ok
    end
  end

  defp locked(user_id) do
    # authorize?: false — the system re-read, under a row lock, of the account
    # this platform-admin action (already authorized) is resetting. Only its
    # factor columns, `anonymized_at` and its memberships are used, and nothing
    # read leaves this change but the counts.
    case Accounts.get_user(user_id,
           authorize?: false,
           not_found_error?: false,
           query: Ash.Query.lock(User, "FOR NO KEY UPDATE")
         ) do
      {:ok, %User{} = row} -> {:ok, row}
      {:ok, nil} -> {:error, field: :id, message: "no account with that id"}
      {:error, error} -> {:error, error}
    end
  end

  defp live(%User{anonymized_at: nil}), do: :ok
  defp live(%User{}), do: {:error, AccountErased.exception(field: :id)}

  defp member_here(row, changeset) do
    if AdminSignInUnlock.liftable_here?(row, tenant(changeset)),
      do: :ok,
      else: {:error, field: :id, message: @not_member}
  end

  defp passkeys(row, changeset),
    do: Accounts.list_passkeys(row.id, Keyword.put(system(changeset), :authorize_with, :error))

  defp forget_passkeys(changeset, user) do
    opts = system(changeset)

    changeset.context
    |> Map.get(@passkeys, [])
    |> Enum.reduce_while({:ok, user}, fn passkey, ok ->
      case Accounts.forget_passkey_on_second_factor_reset(passkey, opts) do
        :ok -> {:cont, ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  # The reset's own system actor, with the request context riding along.
  defp system(changeset) do
    [
      actor: KilnCMS.SystemActor.new(:second_factor_reset),
      context: Map.take(changeset.context, [Recorder.context_key(), Recorder.tenant_key()])
    ]
  end

  # The site the console is served from: the event's log and the membership
  # the account must hold.
  defp tenant(changeset), do: changeset.tenant || changeset.context[Recorder.tenant_key()]
end
