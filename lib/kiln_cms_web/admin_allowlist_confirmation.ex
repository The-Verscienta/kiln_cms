defmodule KilnCMSWeb.AdminAllowlistConfirmation do
  @moduledoc """
  The signed token the allowlist page's **Confirm new list** form carries
  (#3941): the address the page's live connection came from.

  The confirm is a plain HTTP request, and it sees its own address only. The
  console's pages are judged on their socket's address too
  (`KilnCMSWeb.AdminAllowlist`), and on a dual-stack network the two differ: a
  list that admits the first and not the second would lock the confirming admin
  out of every live page. Only the page's own process has seen the socket, so
  it signs what it saw, and `KilnCMSWeb.AdminAllowlistController` hands that to
  `SiteAdminAllowlist`'s `:confirm_pending`.

  A token is good for one person, one site and one pending list (its
  `pending_at`), and for as long as a pending list can live. Anything else,
  a missing token included, is `:error`, and the confirm is refused.

  `:unseen` is a socket that cannot see its client (`KilnCMSWeb.Plugs.ClientIp`,
  `socket_access/2`), where the console's gate relies on the HTTP address
  alone. `:refused` is one whose handshake shows the client can't be told, which
  that gate refuses under any list, and so the confirm does too. Both are signed
  like an address, so neither can be claimed by leaving something out. A
  release that signs no `:refused` says `:unseen` for it (its tokens stay
  readable here for the 10 minutes they last), and one that does not know the
  word fails the confirm. A page that is not connected yet has seen nothing and must not
  mint one.
  """

  alias KilnCMS.CMS.SiteAdminAllowlist

  @salt "admin allowlist confirmation"

  @type seen :: :inet.ip_address() | :unseen | :refused

  @doc "The token for `user_id` confirming the list saved at `pending_at` on `org_id`."
  @spec sign(Ash.UUID.t(), Ash.UUID.t(), DateTime.t(), seen(), keyword()) :: String.t()
  def sign(user_id, org_id, %DateTime{} = pending_at, seen, opts \\ []) do
    Phoenix.Token.sign(
      KilnCMSWeb.Endpoint,
      @salt,
      {binding(user_id, org_id, pending_at), seen},
      opts
    )
  end

  @doc "The address a token vouches for, when it is this person's, site's and list's."
  @spec verify(term(), Ash.UUID.t(), Ash.UUID.t(), DateTime.t()) :: {:ok, seen()} | :error
  def verify(token, user_id, org_id, %DateTime{} = pending_at) when is_binary(token) do
    expected = binding(user_id, org_id, pending_at)

    case Phoenix.Token.verify(KilnCMSWeb.Endpoint, @salt, token,
           max_age: SiteAdminAllowlist.pending_window_seconds()
         ) do
      {:ok, {^expected, seen}} -> {:ok, seen}
      _forged_expired_or_another -> :error
    end
  end

  def verify(_missing, _user_id, _org_id, _pending_at), do: :error

  defp binding(user_id, org_id, pending_at),
    do: {user_id, org_id, DateTime.to_unix(pending_at, :microsecond)}
end
