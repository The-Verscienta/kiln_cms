defmodule KilnCMS.Accounts.WebAuthn do
  @moduledoc """
  The WebAuthn (passkey) ceremony for #331 — challenge minting plus
  attestation/assertion verification over `Wax`, wired to the
  `KilnCMS.Accounts.Passkey` store.

  Three ceremonies:

    * **Registration** (authenticated, from `/editor/settings` over the
      LiveView socket): mint a challenge, have the browser create a
      *discoverable* credential with *user verification* required, verify the
      attestation, store the credential.
    * **Authentication** (anonymous, from the sign-in page via
      `KilnCMSWeb.PasskeyController`): mint a challenge with no credential
      allow-list (the browser picks a discoverable credential), verify the
      assertion + clone-detection counter, and return the account with a
      session token minted — a passkey sign-in is complete on its own.
    * **Step-up** (#2247, from the second-factor prompt via
      `KilnCMSWeb.TwoFactorController`): a challenge whose allow-list is the
      pending account's own credentials, verified for that account only, and
      no token minted — it completes the sign-in the first factor started.

  Because every credential is registered with user verification required and
  every assertion must carry the UV flag, a passkey is possession *and*
  knowledge/biometric in one step — which is why passkey sign-in does not
  divert to the TOTP prompt (see `PasskeyController`).

  Verification is seam-injectable for tests
  (`config :kiln_cms, KilnCMS.Accounts.WebAuthn, verifier: MyStub`): the
  verifier implements `register/3` and `authenticate/6` with `Wax`'s
  signatures. Everything around the seam — base64url plumbing, uniqueness,
  counter regression, token minting — runs for real in tests.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Passkey

  @doc "Mint a registration challenge (discoverable credential, UV required)."
  @spec registration_challenge() :: Wax.Challenge.t()
  def registration_challenge do
    Wax.new_registration_challenge(
      origin: origin(),
      rp_id: rp_id(),
      user_verification: "required",
      attestation: "none"
    )
    |> verify_origins()
  end

  @doc """
  The client-side `navigator.credentials.create/1` options for `challenge`,
  JSON-safe (binaries as unpadded base64url).
  """
  @spec registration_options(Wax.Challenge.t(), KilnCMS.Accounts.User.t()) :: map()
  def registration_options(challenge, user) do
    %{
      challenge: b64(challenge.bytes),
      rp: %{id: challenge.rp_id, name: "KilnCMS"},
      user: %{
        id: b64(user.id),
        name: to_string(user.email),
        displayName: user.name || to_string(user.email)
      },
      pubKeyCredParams: [
        # ES256 and RS256 — the WebAuthn-recommended baseline pair.
        %{type: "public-key", alg: -7},
        %{type: "public-key", alg: -257}
      ],
      authenticatorSelection: %{
        residentKey: "required",
        userVerification: "required"
      },
      attestation: "none",
      timeout: challenge.timeout * 1000
    }
  end

  @doc """
  Verify a registration attestation and store the credential.

  `payload` carries the browser response, base64url-encoded:
  `"attestation_object"`, `"client_data_json"`, and an optional `"name"`.

  `opts[:host]` is required: the host the page that ran the ceremony was
  served on, as the server knows it (a LiveView's vouched `host_uri`, never
  anything the client reports). The registration is refused
  (`{:error, :not_ceremony_host}`) unless that host is one passkeys are
  registered on (`ceremony_host?/1`), and (`{:error, :origin_mismatch}`)
  unless the origin in `clientDataJSON` names that same host. With
  `attestation: "none"` the origin is whatever the client wrote, so Wax's
  origin check alone accepts a script on a tenant site host that claims the
  main host's origin (GHSA-mq8x-2p99-6q8c); the served host is what pins it.
  """
  @spec register_passkey(KilnCMS.Accounts.User.t(), Wax.Challenge.t(), map(), keyword()) ::
          {:ok, Passkey.t()} | {:error, term()}
  def register_passkey(user, challenge, payload, opts \\ []) do
    host = Keyword.get(opts, :host)

    with :ok <- served_on_ceremony_host(host),
         {:ok, attestation} <- decode(payload["attestation_object"]),
         {:ok, client_data} <- decode(payload["client_data_json"]),
         :ok <- origin_on_host(client_data, host),
         {:ok, {auth_data, _attestation_result}} <-
           verifier().register(attestation, client_data, challenge) do
      credential = auth_data.attested_credential_data

      Accounts.register_passkey_credential(
        %{
          user_id: user.id,
          name: presence(payload["name"]) || "Passkey",
          credential_id: b64(credential.credential_id),
          public_key: :erlang.term_to_binary(credential.credential_public_key),
          sign_count: auth_data.sign_count
        },
        # authorize?: false — a ceremony-only write (see the domain) that
        # this verified attestation is the grant for. No policy runs, but the
        # demo-mode refusal reads the actor
        # (Validations.NotDemoSharedAccount), so the enrolling user rides along.
        actor: user,
        authorize?: false,
        # The audit context of the enrolling request (#2241).
        context: Keyword.get(opts, :context, %{})
      )
    else
      :error -> {:error, :invalid_encoding}
      {:error, _reason} = error -> error
    end
  end

  defp served_on_ceremony_host(host) when is_binary(host) do
    if ceremony_host?(normalize_host(host)), do: :ok, else: {:error, :not_ceremony_host}
  end

  defp served_on_ceremony_host(_no_host), do: {:error, :not_ceremony_host}

  # The origin the client says the ceremony ran on must be the host the page
  # was served on. Wax checks it against the hosts ceremonies may run on;
  # this ties it to the one this request actually came from.
  defp origin_on_host(client_data, host) do
    with {:ok, %{"origin" => origin}} when is_binary(origin) <- Jason.decode(client_data),
         %URI{host: origin_host} when is_binary(origin_host) <- URI.parse(origin),
         true <- normalize_host(origin_host) == normalize_host(host) do
      :ok
    else
      _mismatch -> {:error, :origin_mismatch}
    end
  end

  defp normalize_host(host), do: host |> String.trim_trailing(".") |> String.downcase()

  @doc "Mint an authentication challenge (no allow-list — discoverable credentials)."
  @spec authentication_challenge() :: Wax.Challenge.t()
  def authentication_challenge do
    Wax.new_authentication_challenge(
      origin: origin(),
      rp_id: rp_id(),
      user_verification: "required",
      allow_credentials: []
    )
    |> verify_origins()
  end

  @doc "The client-side `navigator.credentials.get/1` options for `challenge`."
  @spec authentication_options(Wax.Challenge.t()) :: map()
  def authentication_options(challenge) do
    %{
      challenge: b64(challenge.bytes),
      rpId: challenge.rp_id,
      allowCredentials: [],
      userVerification: "required",
      timeout: challenge.timeout * 1000
    }
  end

  @doc """
  Verify a sign-in assertion and return the credential's account, with a
  session token in its metadata (via the `:sign_in_with_passkey` action).

  `payload` carries `"credential_id"`, `"authenticator_data"`, `"signature"`,
  and `"client_data_json"`, base64url-encoded. Fails closed on unknown
  credentials, verification errors, and signature-counter regressions
  (a cloned-authenticator signal).

  `context` is the request context the sign-in action runs with
  (`KilnCMS.Security.AuthEvents.context/1`): the client address in it lets
  the sign-in resolve the address's failed password sign-ins per network
  (`KilnCMS.Accounts.SignInVelocity.release/2`).
  """
  @spec authenticate(Wax.Challenge.t(), map(), map()) ::
          {:ok, KilnCMS.Accounts.User.t()} | {:error, term()}
  def authenticate(challenge, payload, context \\ %{}) do
    with {:ok, credential_raw} <- decode(payload["credential_id"]),
         {:ok, auth_data_bin} <- decode(payload["authenticator_data"]),
         {:ok, signature} <- decode(payload["signature"]),
         {:ok, client_data} <- decode(payload["client_data_json"]),
         {:ok, passkey} <- lookup(b64(credential_raw)),
         {:ok, auth_data} <-
           verifier().authenticate(
             credential_raw,
             auth_data_bin,
             signature,
             client_data,
             challenge,
             [{credential_raw, decode_cose_key(passkey.public_key)}]
           ),
         :ok <- user_verified(auth_data),
         :ok <- check_sign_count(passkey, auth_data.sign_count) do
      bump_usage(passkey, auth_data.sign_count)
      sign_in(passkey.user_id, context)
    else
      :error -> {:error, :invalid_encoding}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Mint a step-up challenge for `user` (#2247): the second factor of a sign-in
  that has already passed its first.

  Unlike `authentication_challenge/0` it carries an allow-list — `user`'s own
  credentials, with their keys — so Wax itself refuses an assertion from any
  other credential (it looks the key up in the challenge, not in anything the
  caller passes). `verify_step_up/3` checks the owner as well.
  """
  @spec step_up_challenge(KilnCMS.Accounts.User.t()) :: Wax.Challenge.t()
  def step_up_challenge(%KilnCMS.Accounts.User{} = user) do
    Wax.new_authentication_challenge(
      origin: origin(),
      rp_id: rp_id(),
      user_verification: "required",
      allow_credentials: allow_credentials(user)
    )
    |> verify_origins()
  end

  @doc """
  The client-side `navigator.credentials.get/1` options for a step-up
  `challenge`: `allowCredentials` names the account's credentials, so the
  browser offers only those.
  """
  @spec step_up_options(Wax.Challenge.t()) :: map()
  def step_up_options(%Wax.Challenge{} = challenge) do
    %{
      challenge: b64(challenge.bytes),
      rpId: challenge.rp_id,
      allowCredentials:
        Enum.map(challenge.allow_credentials, fn {credential_raw, _cose_key} ->
          %{type: "public-key", id: b64(credential_raw)}
        end),
      userVerification: "required",
      timeout: challenge.timeout * 1000
    }
  end

  @doc """
  Verify a step-up assertion against `challenge` for `user` (#2247).

  `{:ok, user}` — the same struct, so the first-factor token in its metadata
  rides through — or `{:error, reason}`. **No session token is minted**: the
  sign-in is the one the first factor started, and its held token is what a
  verified step-up releases (`KilnCMS.Accounts.PendingSignIn.claim/1`).

  Refused when the credential is not `user`'s, when the challenge has no
  allow-list, when Wax refuses the assertion (an unlisted credential among
  its reasons), when the authenticator did not verify the user, and on a
  counter regression. Called through
  `KilnCMS.Accounts.SecondFactor.check_passkey/3`, which charges the shared
  second-factor budget first.
  """
  @spec verify_step_up(Wax.Challenge.t(), map(), KilnCMS.Accounts.User.t()) ::
          {:ok, KilnCMS.Accounts.User.t()} | {:error, term()}
  def verify_step_up(%Wax.Challenge{} = challenge, payload, %KilnCMS.Accounts.User{} = user)
      when is_map(payload) do
    with {:ok, credential_raw} <- decode(payload["credential_id"]),
         {:ok, auth_data_bin} <- decode(payload["authenticator_data"]),
         {:ok, signature} <- decode(payload["signature"]),
         {:ok, client_data} <- decode(payload["client_data_json"]),
         {:ok, passkey} <- lookup(b64(credential_raw)),
         :ok <- owned_by(passkey, user),
         :ok <- has_allow_list(challenge),
         # No credentials passed: with an allow-list on the challenge, Wax takes
         # the key from there, so a credential outside it has no key at all.
         {:ok, auth_data} <-
           verifier().authenticate(
             credential_raw,
             auth_data_bin,
             signature,
             client_data,
             challenge,
             []
           ),
         :ok <- user_verified(auth_data),
         :ok <- check_sign_count(passkey, auth_data.sign_count) do
      bump_usage(passkey, auth_data.sign_count)
      {:ok, user}
    else
      :error -> {:error, :invalid_encoding}
      {:error, _reason} = error -> error
    end
  end

  def verify_step_up(_challenge, _payload, _user), do: {:error, :invalid_encoding}

  @doc """
  Whether a passkey ceremony can run on `host` (#2247): the canonical host, or
  a console host while passkeys work there. The same hosts
  `origin_allowed?/2` accepts as origins, so a page on any other host — a
  tenant site host — offers no passkey it cannot verify.
  """
  @spec ceremony_host?(String.t() | nil) :: boolean()
  def ceremony_host?(host) when is_binary(host) do
    host = String.downcase(host)

    host == rp_id() or
      (KilnCMSWeb.Plugs.ConsoleHost.console_host_name?(host) and
         KilnCMSWeb.Plugs.ConsoleHost.passkey_capable?())
  end

  def ceremony_host?(_host), do: false

  # The account's credentials as Wax's allow-list: the raw credential id and
  # the COSE key it verifies with. Read as the account itself, which the
  # `Passkey` read policy allows for its own rows.
  defp allow_credentials(user) do
    user.id
    |> Accounts.list_passkeys!(actor: user)
    |> Enum.flat_map(fn passkey ->
      case Base.url_decode64(passkey.credential_id, padding: false) do
        {:ok, raw} -> [{raw, decode_cose_key(passkey.public_key)}]
        :error -> []
      end
    end)
  end

  defp owned_by(%Passkey{user_id: user_id}, %KilnCMS.Accounts.User{id: user_id}), do: :ok
  defp owned_by(_passkey, _user), do: {:error, :not_owner}

  # An empty allow-list is Wax's "discoverable credential" mode, in which it
  # takes keys from the caller instead — not a step-up.
  defp has_allow_list(%Wax.Challenge{allow_credentials: [_ | _]}), do: :ok
  defp has_allow_list(_challenge), do: {:error, :no_allow_list}

  # Wax refuses a missing UV flag when the challenge requires it, which every
  # Kiln challenge does. Checked here as well, so the guarantee a passkey
  # counts as both factors on does not rest on one option.
  defp user_verified(%{flag_user_verified: true}), do: :ok
  defp user_verified(_auth_data), do: {:error, :user_not_verified}

  # The stored key is our own `term_to_binary` of Wax's CBOR-decoded COSE map
  # (see register_passkey/3) — decoded non-executably as defense-in-depth.
  defp decode_cose_key(binary), do: Plug.Crypto.non_executable_binary_to_term(binary, [:safe])

  defp lookup(credential_id) do
    # authorize?: false — a passkey sign-in, so no actor yet. An unknown
    # credential fails closed (`:unknown_credential`), and a bypass cannot be
    # refused into one.
    case Accounts.get_passkey_by_credential_id(credential_id,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %Passkey{} = passkey} -> {:ok, passkey}
      _ -> {:error, :unknown_credential}
    end
  end

  # WebAuthn §6.1.1: a counter that fails to advance (when either side is
  # non-zero) signals a cloned credential. Synced passkeys report 0/0 — pass.
  defp check_sign_count(%{sign_count: stored}, reported) do
    if (stored == 0 and reported == 0) or reported > stored do
      :ok
    else
      {:error, :sign_count_regression}
    end
  end

  defp bump_usage(passkey, sign_count) do
    # authorize?: false — ceremony-only bookkeeping on the credential that just
    # verified; there is no signed-in actor until `sign_in/2` below.
    Accounts.bump_passkey_usage(passkey, %{sign_count: sign_count}, authorize?: false)
  end

  # The dedicated sign-in read mints the session token (metadata) exactly like
  # the built-in strategies — see User.sign_in_with_passkey.
  defp sign_in(user_id, context) do
    # authorize?: false — the sign-in itself: the verified assertion is the
    # grant, and the action is system-only (see the domain).
    case Accounts.complete_passkey_sign_in(user_id,
           authorize?: false,
           not_found_error?: false,
           context: context
         ) do
      {:ok, %KilnCMS.Accounts.User{} = user} -> {:ok, user}
      _ -> {:error, :account_unavailable}
    end
  end

  @doc "The user's registered passkeys, for the settings page."
  @spec list(KilnCMS.Accounts.User.t()) :: [Passkey.t()]
  def list(user) do
    Accounts.list_passkeys!(user.id, actor: user, query: [sort: [inserted_at: :asc]])
  end

  @challenge_cache :kiln_cms_passkey_challenges

  @doc "The dedicated Cachex instance for in-flight challenges (supervised)."
  @spec challenge_cache() :: atom()
  def challenge_cache, do: @challenge_cache

  @doc """
  Park a challenge server-side for its Wax timeout, returning an opaque
  nonce. `take_challenge/1` consumes it atomically — a challenge is verified
  at most once even if the request (cookies included) is replayed.
  """
  @spec stash_challenge(Wax.Challenge.t()) :: String.t()
  def stash_challenge(challenge) do
    nonce = 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
    Cachex.put(@challenge_cache, nonce, challenge, expire: :timer.seconds(challenge.timeout))
    nonce
  end

  @doc """
  Consume a parked sign-in challenge (single use). `nil` when absent, expired,
  or parked by `stash_step_up_challenge/2`.
  """
  @spec take_challenge(term()) :: Wax.Challenge.t() | nil
  def take_challenge(nonce) when is_binary(nonce) do
    case Cachex.take(@challenge_cache, nonce) do
      {:ok, %Wax.Challenge{} = challenge} -> challenge
      _ -> nil
    end
  end

  def take_challenge(_nonce), do: nil

  @doc """
  Park a step-up challenge for the pending sign-in of `user_id` (#2247),
  returning an opaque nonce. Bound to that account: `take_step_up_challenge/2`
  hands it back only for the same one, and `take_challenge/1` never does, so
  neither ceremony's nonce completes the other.
  """
  @spec stash_step_up_challenge(Wax.Challenge.t(), String.t()) :: String.t()
  def stash_step_up_challenge(%Wax.Challenge{} = challenge, user_id) when is_binary(user_id) do
    nonce = 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

    Cachex.put(@challenge_cache, nonce, {:step_up, user_id, challenge},
      expire: :timer.seconds(challenge.timeout)
    )

    nonce
  end

  @doc """
  Consume a parked step-up challenge (single use) for `user_id`'s pending
  sign-in. `nil` when absent, expired, parked for another account, or parked by
  `stash_challenge/1`. Taken either way, so a nonce tried against the wrong
  account is spent.
  """
  @spec take_step_up_challenge(term(), String.t()) :: Wax.Challenge.t() | nil
  def take_step_up_challenge(nonce, user_id) when is_binary(nonce) and is_binary(user_id) do
    case Cachex.take(@challenge_cache, nonce) do
      {:ok, {:step_up, ^user_id, %Wax.Challenge{} = challenge}} -> challenge
      _ -> nil
    end
  end

  def take_step_up_challenge(_nonce, _user_id), do: nil

  # Relying-party identity from the endpoint's canonical URL — passkeys are
  # scoped to this host. Ceremonies run on the main host and, with
  # `KILN_CONSOLE_HOST` set, on the console hosts (`origin_allowed?/2`); tenant
  # site hosts authenticate on one of those.
  # The WebAuthn origin is scheme://host[:port] with NO path and no default
  # port — the browser's clientDataJSON origin is compared by exact string, so
  # a URL config carrying a path or an explicit :443 would fail every
  # ceremony.
  defp origin do
    uri = URI.parse(KilnCMSWeb.Endpoint.url())

    port =
      case {uri.scheme, uri.port} do
        {"https", 443} -> ""
        {"http", 80} -> ""
        {_, nil} -> ""
        {_, port} -> ":#{port}"
      end

    "#{uri.scheme}://#{uri.host}#{port}"
  end

  defp rp_id, do: URI.parse(KilnCMSWeb.Endpoint.url()).host

  @doc """
  Wax's `origin_verify_fun`: whether the browser-reported `client_origin` of a
  ceremony is one Kiln runs passkey ceremonies on (#1688).

  The challenge's own origin (the canonical `PHX_HOST` one) always is. So is a
  console host — `KILN_CONSOLE_HOST` or an org's `<slug>.<console host>`, see
  `KilnCMSWeb.Plugs.ConsoleHost` — reached with the canonical scheme and port:
  the console is where editors sign in and enroll once a console host is set,
  and until this, every ceremony there failed Wax's exact-origin match. The RP
  ID does not change, so no registered passkey is orphaned; the browser itself
  refuses the RP ID on a console host outside it
  (`ConsoleHost.passkey_capable?/0`).

  Tenant **site** hosts are deliberately not accepted. The RP ID is their
  parent domain too, so the browser would hand an org admin's code injection
  an assertion for it; accepting that origin is what would make it usable.
  """
  @spec origin_allowed?(String.t(), String.t() | [String.t()]) :: boolean()
  def origin_allowed?(client_origin, challenge_origin) when is_binary(client_origin) do
    Wax.origins_match?(client_origin, challenge_origin) or console_origin?(client_origin)
  end

  # Set on the struct rather than passed as an option: Wax reads
  # `:origin_verify_fun` from its options, but its `Wax.opt()` type omits it,
  # so passing it there makes Dialyzer judge both challenge builders as never
  # returning.
  defp verify_origins(%Wax.Challenge{} = challenge),
    do: %{challenge | origin_verify_fun: {__MODULE__, :origin_allowed?, []}}

  defp console_origin?(client_origin) do
    client = URI.parse(client_origin)

    client.path in [nil, ""] and is_nil(client.query) and
      client_origin == console_origin_for(client.host) and
      KilnCMSWeb.Plugs.ConsoleHost.console_host_name?(client.host)
  end

  # The canonical origin with its host swapped for `host` — what a browser on
  # that console host reports, if it reached it over the canonical scheme and
  # port. Built the way `origin/0` is, so a default port is never spelled out.
  defp console_origin_for(host) when is_binary(host) do
    origin()
    |> URI.parse()
    |> Map.put(:host, host)
    |> URI.to_string()
  end

  defp console_origin_for(_host), do: nil

  defp verifier do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:verifier, Wax)
  end

  defp b64(bytes), do: Base.url_encode64(bytes, padding: false)

  defp decode(value) when is_binary(value), do: Base.url_decode64(value, padding: false)
  defp decode(_value), do: :error

  defp presence(value) when is_binary(value) and value != "", do: value
  defp presence(_value), do: nil
end
