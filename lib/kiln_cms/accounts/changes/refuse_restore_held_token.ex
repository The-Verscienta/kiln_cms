defmodule KilnCMS.Accounts.Changes.RefuseRestoreHeldToken do
  @moduledoc """
  On `Token.:store_token`: refuses to store a session (`"user"`) or
  remember-me (`"remember_me"`) token for an account held after a restore
  (`KilnCMS.Accounts.RestoreHold`).

  The one place every session is born. `store_all_tokens?` and
  `require_token_presence_for_authentication?` are both on, so a session
  token works only once this action has stored its row, and every way of
  minting one (`AshAuthentication.Jwt.token_for_user/3`, from the password,
  magic-link, remember-me, reset, confirmation and OIDC strategies, and from
  the passkey and site single sign-on reads) comes through here. A refusal
  fails the mint, so the sign-in fails rather than returning a token-less
  user.

  A backstop, not the door: each sign-in refuses a held account itself
  (`Preparations.RefuseRestoreHeld` and the others `RestoreHold` lists), so a
  refusal here means a door was missed.

  The purpose is the JWT's, not what the token is for.
  `AshAuthentication.Strategy.Password.reset_token_for/2` mints a password
  reset token with the default `"user"` purpose (it differs by its `"act"`
  claim), so a reset token for a held account is refused here too. Every
  path that mints one refuses a held account first: the anonymous request
  finds no account (`User.:get_unheld_by_email`), and
  `KilnCMS.Accounts.PasswordResetMail` refuses by name. That matters because
  `AshAuthentication.Strategy.Password.RequestPasswordReset` logs a failed
  mint with the address it was asked about. Magic-link (`"magic_link"`) and
  sign-in exchange (`"sign_in"`) tokens and revocations are other purposes
  and pass.

  Each refusal emits `[:kiln_cms, :accounts, :restore_hold, :token_refused]`
  (metadata `:purpose`; no subject, no address).

  Decided on the row as stored now, read by the subject's id, in the store's
  own transaction. A subject that does not parse is left to
  `AshAuthentication.TokenResource.StoreTokenChange`, which refuses it.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.RestoreHold

  @session_purposes ["user", "remember_me"]

  # Emitted on every refusal: a door that should have refused the account
  # first did not. The tests' seam for telling the two apart, since both fail
  # the sign-in the same way.
  @refused_event [:kiln_cms, :accounts, :restore_hold, :token_refused]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      purpose = Ash.Changeset.get_attribute(changeset, :purpose)
      subject = Ash.Changeset.get_attribute(changeset, :subject)

      if purpose in @session_purposes and held_subject?(subject) do
        :telemetry.execute(@refused_event, %{}, %{purpose: purpose})

        Ash.Changeset.add_error(
          changeset,
          Ash.Error.Changes.InvalidChanges.exception(
            fields: [:subject],
            message: "belongs to an account held after a restore"
          )
        )
      else
        changeset
      end
    end)
  end

  defp held_subject?(subject) when is_binary(subject) do
    case URI.parse(subject) do
      %URI{path: "user", query: query} when is_binary(query) ->
        case URI.decode_query(query) do
          %{"id" => id} -> RestoreHold.held_id?(id)
          _no_id -> false
        end

      _other_subject ->
        false
    end
  end

  defp held_subject?(_subject), do: false
end
