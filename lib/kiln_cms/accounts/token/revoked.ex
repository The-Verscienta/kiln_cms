defmodule KilnCMS.Accounts.Token.Revoked do
  @moduledoc """
  The token store's `:revoked?` answer: a token is valid only while the store
  holds a live row for its `jti`.

  AshAuthentication's own `IsRevoked` looks for a `"revocation"` row and
  treats anything else, including no row at all, as valid. Kiln stores every
  token it mints (`store_all_tokens?`, which
  `KilnCMS.Accounts.Verifiers.SecondFactorHoldContract` requires), so a token
  whose `jti` names no row was never issued by this database, or its row is
  gone. Either way the store cannot vouch for it, and this answers "revoked".

  A row counts unless its purpose is `"revocation"` or the pending-sign-in
  record (`KilnCMS.Accounts.Token.pending_sign_in_purpose/0`), which records
  a spent blob and says nothing about a JWT. Purposes are not compared with
  the JWT's own: a confirmation link's row is renamed by the add-on, and a
  held first-factor token's row is parked under another purpose on purpose.
  The session checks still refuse a held row on its purpose.

  There is no expiry condition: Joken checks the JWT's `exp`, and a held row
  is deliberately shorter-lived than its JWT.

  A read error is returned as `{:error, reason}`, which
  `AshAuthentication.TokenResource.Actions` logs and reads as revoked. The
  query keeps AshAuthentication's private context, so the resource's bypass
  applies exactly as it does for the library's own check, and a call without
  that context stays forbidden.
  """
  use Ash.Resource.Actions.Implementation

  require Ash.Query

  alias Ash.Error.Action.InvalidArgument
  alias AshAuthentication.Errors.InvalidToken
  alias KilnCMS.Accounts.Token

  @impl true
  def run(%{resource: resource, arguments: %{jti: jti}}, _opts, context)
      when is_binary(jti) and jti != "" do
    not_live = ["revocation", Token.pending_sign_in_purpose()]

    resource
    |> Ash.Query.filter(jti == ^jti and purpose not in ^not_live)
    |> Ash.Query.set_context(%{private: %{ash_authentication?: true}})
    |> Ash.Query.set_tenant(context.tenant)
    |> Ash.exists()
    |> case do
      {:ok, live?} -> {:ok, not live?}
      {:error, error} -> {:error, error}
    end
  end

  def run(%{arguments: %{token: token}} = input, opts, context) when is_binary(token) do
    # `peeked_jti/1` reads the claim without verifying the token, and answers
    # `nil` rather than raising on a malformed one.
    case Token.peeked_jti(token) do
      jti when is_binary(jti) and jti != "" ->
        run(%{input | arguments: %{jti: jti}}, opts, context)

      _ ->
        {:error, InvalidToken.exception(type: :revocation)}
    end
  end

  def run(_input, _opts, _context) do
    {:error,
     InvalidArgument.exception(
       field: :jti,
       message: "At least one of `jti` or `token` arguments must be present"
     )}
  end
end
