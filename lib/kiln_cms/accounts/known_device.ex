defmodule KilnCMS.Accounts.KnownDevice do
  @moduledoc """
  The known-device cookie: what lets a browser that signed in to an account
  before keep signing in to that account without a human-verification check
  while sign-ins across many accounts are under pressure.

  It admits nothing. A password is still a password, and every per-account and
  per-address limit still applies; all it can do is say "this browser has
  completed a sign-in to *this* account on *this* site", so the checks asked
  of the crowd need not be asked of it. The web side, which reads and writes
  the cookie, is `KilnCMSWeb.KnownDeviceCookie`.

  ## What it holds

  Up to three entries, most recent first, one per account and site:

      {user_id, email_digest, org_id, stamp, issued_at}

    * `email_digest` is `KilnCMS.Accounts.AccountThrottle.digest/1` of the
      account's address, the normalisation the sign-in limits key on, so
      `Bob@example.com` and `bob@example.com` are one account here too;
    * `org_id` is the site the sign-in completed on. A cookie is only ever
      sent back to the host that set it, and the org pins it there even if
      the value is copied to another site's host;
    * `stamp` is an HMAC over the columns that change when the account's
      credentials do (see `stamp/2`);
    * `issued_at` is checked against `max_age/0` per entry, because adding
      one account re-encrypts the others.

  The whole list is encrypted with `Plug.Crypto.encrypt/4` (AES-GCM) under
  the endpoint's `secret_key_base` and a salt of its own. Encrypted rather
  than signed because the value travels in the sign-in page's LiveView
  session, which is in the page's HTML: nothing in it may be readable.
  Rotating `secret_key_base` makes every cookie worthless, which is safe.

  ## When it vouches

  `vouches?/4` is true only for an entry whose address digest matches the
  address being signed in to, whose org is the request's, which is not older
  than `max_age/0`, and whose stamp still matches the account's stored
  columns. So a password change or reset, an authenticator-app (TOTP) reset
  or new enrolment, an erasure, an email change and a deleted account each
  make the entry worthless, with no column of its own to keep. Only the
  authenticator app is stamped: adding or removing a passkey does not void
  an entry.

  "Sign out everywhere" and a site's "sign out everyone" do not: they end
  sessions, and this is not one. What it restores is only what the account
  had before pressure began.

  ## The same work for every address

  `vouches?/4` always runs exactly one `Plug.Crypto.decrypt/4`, with or
  without a cookie, and compares digests in memory. It reads the account's
  row only when an entry already matches the address typed, which only the
  holder of a cookie for that account can arrange, and they already know the
  account exists because they signed in to it. For any address no entry
  names, the work depends on whether a cookie is present, never on the
  address typed.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle

  @salt "kiln known device v1"
  @stamp_salt "kiln known device stamp v1"
  @max_entries 3
  @max_age 90 * 24 * 60 * 60
  @stamp_bytes 16

  @typedoc "One account a browser signed in to, on one site."
  @type entry ::
          {user_id :: String.t(), email_digest :: String.t(), org_id :: String.t(),
           stamp :: binary(), issued_at :: integer()}

  @doc """
  How long a cookie, and each entry in it, is good for, in seconds: 90 days.
  Each completed sign-in issues a new one, so only a browser that has not
  signed in for that long ages out.
  """
  @spec max_age() :: pos_integer()
  def max_age, do: @max_age

  @doc """
  The cookie value after `user` signed in on `org_id`: `existing` (the raw
  value the browser sent, or `nil`) with this account first, any older entry
  for the same account and site dropped, and at most three kept.

  `:error` when the account's row cannot be read, which leaves the browser's
  cookie as it was.
  """
  @spec mint(
          binary() | nil,
          %{required(:id) => String.t(), optional(atom()) => term()},
          String.t(),
          String.t()
        ) ::
          {:ok, binary()} | :error
  def mint(existing, %{id: user_id}, org_id, secret_key_base)
      when is_binary(user_id) and is_binary(org_id) and is_binary(secret_key_base) do
    case load_stamp(user_id) do
      %{} = row ->
        entry =
          {user_id, AccountThrottle.digest(to_string(row.email)), org_id,
           stamp(row, secret_key_base), System.system_time(:second)}

        kept =
          existing
          |> decrypt(secret_key_base)
          |> Enum.reject(fn {uid, _digest, org, _stamp, _iat} ->
            uid == user_id and org == org_id
          end)

        entries = Enum.take([entry | kept], @max_entries)
        {:ok, Plug.Crypto.encrypt(secret_key_base, @salt, entries, max_age: @max_age)}

      nil ->
        :error
    end
  end

  @doc """
  Whether `raw` holds an entry for the account `identifier` names on
  `org_id` whose stamp still matches the account. See the moduledoc for the
  work it does, which is the same for every `identifier` that no entry names.
  """
  @spec vouches?(binary() | nil, term(), String.t() | nil, String.t()) :: boolean()
  def vouches?(raw, identifier, org_id, secret_key_base) when is_binary(secret_key_base) do
    entries = decrypt(raw, secret_key_base)
    digest = AccountThrottle.digest(to_string(identifier || ""))

    entries
    |> Enum.filter(&names?(&1, digest, org_id))
    |> Enum.any?(&current?(&1, secret_key_base))
  end

  @doc """
  Whether `raw` holds any entry for `org_id` that has not aged out, whatever
  account it is for. Reads no account; one decrypt.
  """
  @spec entries?(binary() | nil, String.t() | nil, String.t()) :: boolean()
  def entries?(raw, org_id, secret_key_base) when is_binary(secret_key_base) do
    raw
    |> decrypt(secret_key_base)
    |> Enum.any?(fn {_uid, _digest, org, _stamp, _iat} -> same_org?(org, org_id) end)
  end

  @doc """
  The account's stamp: the first 16 bytes of an HMAC-SHA256,
  keyed from `secret_key_base`, over its id, password hash, second-factor
  enrolment time, erasure time and address. Any of them changing changes it.
  """
  @spec stamp(map(), String.t()) :: binary()
  def stamp(row, secret_key_base) when is_binary(secret_key_base) do
    key = Plug.Crypto.KeyGenerator.generate(secret_key_base, @stamp_salt, cache: Plug.Crypto.Keys)

    input =
      :erlang.term_to_binary({
        to_string(row.id),
        row.hashed_password,
        usec(row.totp_confirmed_at),
        usec(row.anonymized_at),
        to_string(row.email)
      })

    :hmac
    |> :crypto.mac(:sha256, key, input)
    |> binary_part(0, @stamp_bytes)
  end

  @doc false
  # The one read this module makes, public so a test can count it. `nil` for
  # an account that is gone or a read that failed: either way, nothing to
  # vouch for.
  @spec load_stamp(String.t()) :: Accounts.User.t() | nil
  def load_stamp(user_id) do
    case Accounts.known_device_stamp(user_id, actor: KilnCMS.SystemActor.resolve(:known_device)) do
      {:ok, %Accounts.User{} = row} -> row
      _none -> nil
    end
  end

  # Exactly one `Plug.Crypto.decrypt/4` whatever arrives: no cookie decrypts
  # the empty string, which fails as fast as a tampered value does.
  defp decrypt(raw, secret_key_base) do
    token = if is_binary(raw), do: raw, else: ""

    case Plug.Crypto.decrypt(secret_key_base, @salt, token, max_age: @max_age) do
      {:ok, entries} when is_list(entries) -> entries |> Enum.take(@max_entries) |> fresh()
      _invalid -> []
    end
  end

  defp fresh(entries) do
    oldest = System.system_time(:second) - @max_age

    Enum.filter(entries, fn
      {uid, digest, org, stamp, iat}
      when is_binary(uid) and is_binary(digest) and is_binary(org) and is_binary(stamp) and
             is_integer(iat) ->
        iat >= oldest

      _malformed ->
        false
    end)
  end

  defp names?({_uid, entry_digest, org, _stamp, _iat}, digest, org_id),
    do: same_org?(org, org_id) and Plug.Crypto.secure_compare(entry_digest, digest)

  defp same_org?(org, org_id), do: is_binary(org_id) and org == org_id

  defp current?({uid, _digest, _org, stamp, _iat}, secret_key_base) do
    case load_stamp(uid) do
      %{} = row -> Plug.Crypto.secure_compare(stamp(row, secret_key_base), stamp)
      nil -> false
    end
  end

  defp usec(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp usec(nil), do: nil
end
