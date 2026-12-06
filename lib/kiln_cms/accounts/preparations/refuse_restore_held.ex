defmodule KilnCMS.Accounts.Preparations.RefuseRestoreHeld do
  @moduledoc """
  On `User`'s sign-in reads: an account held after a restore
  (`KilnCMS.Accounts.RestoreHold`) is not found, so no session is minted for
  it. Each read then fails exactly as it does for an account that does not
  exist or a token that does not verify.

  Declared on every read that mints a session: the sign-in token exchange,
  the magic link, the remember-me cookie, the passkey and a site's single
  sign-on, and the API key. `test/kiln_cms/accounts/restore_hold_doors_test.exs`
  fails when a read that mints a token lacks it.

  ## The password read: `pad_timing?: true`

  The password sign-in is not filtered. The sentinel in a held account's
  `hashed_password` is no bcrypt hash, so `Bcrypt.verify_pass/2` refuses it
  on any release, and the strategy fails the sign-in as it fails a wrong
  password, through the same `ThrottleSignIn` budget and `AuditSignIn` record.
  But it refuses at once, where a real hash costs a full bcrypt round, and a
  sign-in that fails fast would tell anyone guessing at an address that its
  account is held. So this pads: for a held row it runs
  `Bcrypt.no_user_verify/0`, the strategy's own stand-in for an unknown
  address, and returns the rows unchanged. Declared above
  `SignInPreparation`, so its `after_action` runs first.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  alias KilnCMS.Accounts.RestoreHold

  @impl true
  def init(opts) do
    if is_boolean(Keyword.get(opts, :pad_timing?, false)),
      do: {:ok, opts},
      else: {:error, "pad_timing?: must be a boolean"}
  end

  @impl true
  def prepare(query, opts, _context) do
    if Keyword.get(opts, :pad_timing?, false) do
      Ash.Query.after_action(query, fn _query, records -> {:ok, pad(records)} end)
    else
      Ash.Query.filter(query, not restore_held?)
    end
  end

  # The telemetry event is the tests' seam: the pad's whole effect is time.
  defp pad(records) do
    if Enum.any?(records, &RestoreHold.held?/1) do
      Bcrypt.no_user_verify()
      :telemetry.execute([:kiln_cms, :accounts, :restore_hold, :timing_pad], %{}, %{})
    end

    records
  end
end
