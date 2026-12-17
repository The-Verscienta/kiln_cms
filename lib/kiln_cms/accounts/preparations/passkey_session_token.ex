defmodule KilnCMS.Accounts.Preparations.PasskeySessionToken do
  @moduledoc """
  Mints the session token for a passkey sign-in (#331), exactly like the
  built-in strategies' sign-in preparations: a `"purpose" => "user"` JWT
  (stored, per `store_all_tokens?`) placed in the record's `:token` metadata,
  which `store_in_session/2` requires
  (`require_token_presence_for_authentication?`).

  Also the token step for a site's own identity provider (#1561,
  `:sign_in_with_site_sso`), which passes `forgive_throttle?: false`: a provider
  a site chose is not a stronger proof than the password the per-account budget
  protects, so it does not release that budget the way a passkey does.

  Two fail-closed guards:

    * an **actor-carrying** call returns nothing — token minting is reserved
      for the `authorize?: false` ceremony path
      (`KilnCMS.Accounts.WebAuthn.authenticate/2`, post-Wax-verification), so
      even the admin policy bypass cannot turn this read into a
      mint-a-session-for-anyone primitive;
    * a token-minting failure **errors the read** instead of returning a
      token-less user — a silent nil token would report sign-in success and
      then bounce the browser at the session check, untraceably.
  """
  use Ash.Resource.Preparation

  alias AshAuthentication.Jwt

  require Ash.Query

  @impl true
  def prepare(query, opts, context) do
    if context.actor do
      Ash.Query.filter(query, false)
    else
      forgive? = Keyword.get(opts, :forgive_throttle?, true)

      query
      |> Ash.Query.after_action(fn _query, users -> mint_all(users, forgive?) end)
      |> resolve_failures(forgive?)
    end
  end

  # A passkey sign-in resolves the address's failed sign-ins on the
  # deployment-wide signal, as it releases the account's budget. After the
  # transaction: that counter cannot be written inside one.
  defp resolve_failures(query, false), do: query

  defp resolve_failures(query, true) do
    Ash.Query.after_transaction(query, fn
      query, {:ok, users} = result ->
        ip = KilnCMS.Accounts.SignInVelocity.client_ip(query.context)

        Enum.each(
          List.wrap(users),
          &KilnCMS.Accounts.SignInVelocity.release(to_string(&1.email), ip)
        )

        result

      _query, result ->
        result
    end)
  end

  defp mint_all(users, forgive?) do
    # A passkey is a strictly stronger proof of ownership than the password the
    # per-account budget is protecting, so completing one releases it (#478) —
    # the owner of an address someone is guessing at shouldn't have to wait out
    # a window they didn't cause.
    if forgive?,
      do: Enum.each(users, &KilnCMS.Accounts.AccountThrottle.forgive(to_string(&1.email)))

    users
    |> Enum.reduce_while({:ok, []}, fn user, {:ok, acc} ->
      case Jwt.token_for_user(user, %{"purpose" => "user"}) do
        {:ok, token, _claims} ->
          {:cont, {:ok, [Ash.Resource.put_metadata(user, :token, token) | acc]}}

        _ ->
          {:halt, {:error, "passkey session token could not be minted"}}
      end
    end)
    |> case do
      {:ok, minted} -> {:ok, Enum.reverse(minted)}
      error -> error
    end
  end
end
