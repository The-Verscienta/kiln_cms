defmodule KilnCMS.Accounts.Changes.RegisterWithSso do
  @moduledoc """
  Upsert a user from an OIDC identity (#331, SSO phase).

  Security posture:

    * **Verified email only.** The IdP must assert `email_verified` (`true`, or
      the string `"true"` from string-typed providers) — otherwise an attacker
      could register an address at a lax IdP and take over the matching Kiln
      account on first SSO sign-in. Providers that omit the claim entirely
      (e.g. Entra ID by default) are rejected unless the operator explicitly
      sets `config :kiln_cms, :sso_oidc, assume_email_verified: true` for an
      IdP known to assert only owned emails (docs/sso.md).
    * **Linking, not privilege.** An existing account (matched by provider
      identity or verified email) is signed in as-is — role and audiences
      untouched. A brand-new user lands as `:viewer` with no audiences,
      exactly like password self-registration.
    * **An unconfirmed account is taken over, not linked.** An account nobody
      confirmed may have been registered by a stranger, password and all. The
      first SSO sign-in to one replaces its password and forgets every
      credential it held (`User.:take_over_by_sso`), as a magic-link sign-in
      does.
    * **A held account is refused.** An account held after a restore
      (`KilnCMS.Accounts.RestoreHold`) is not signed in until a platform admin
      approves it. Decided on the row the upsert matched, which is known only
      after the write (the provider's linked identity may name another row
      than the email does), in an `after_action` that runs before the
      identity link and the session token are written: the refusal rolls the
      upsert back and mints nothing. A takeover of a held unconfirmed account
      is refused by `User.:take_over_by_sso` itself.
    * **The provider's second step, read here and nowhere else.** (ADR 0125)
      With `OIDC_MFA_MAX_AGE` set, `KilnCMS.Accounts.OperatorSso.second_step/3`
      reads `amr` and `auth_time` from the ID token in this action's
      `oauth_tokens`, the token map the strategy's callback has just verified
      (Assent strips both claims from `user_info`). A step it accepts is put on
      the returned record as `:sso_second_factor_at` metadata, which
      `KilnCMSWeb.AuthController` reads; it decides nothing else here. A site's
      own provider (`RegisterWithSiteSso`) never sets it.
    * **Invite-only respected.** When `:registration_enabled` is false, SSO
      only signs in *known* accounts — matched by an already-linked provider
      identity (`iss`/`sub`) **or** by email — so an identity-linked employee
      whose IdP email changed is not locked out, while unknown identities are
      refused instead of auto-provisioned.
    * **An invitation a platform admin sent admits, under invite-only.**
      (#2450) An unknown address with at least one live invitation whose
      sender is still a standing platform admin
      (`Invitations.sent_by_platform_admin?/1`) is provisioned, and every
      such invitation is honoured for the new account
      (`Invitations.honour/4`, `via: :sso`): the memberships at the invited
      tiers, the invitations consumed, `invitation_accepted` recorded. In an
      `after_action` inside the upsert's transaction, placed like the held
      refusal (before the identity link and the token), on the invitations
      re-read under a row lock with each sender checked again. None left by
      then, the sign-in is refused with the same error as an uninvited
      address, and nothing is created. A site admin's invitation does not
      admit here: this provider signs in to the whole deployment, so it is
      not a sign-in made for that site, and that invitation needs its link or
      the site's own provider. Open registration, and every known account
      (an unconfirmed one taken over included), are unchanged: their
      invitations stay live for the link.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.AlreadyConfirmed
  alias KilnCMS.Accounts.Errors.RestoreHeld
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OperatorSso
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.AfterCommit
  alias KilnCMS.Security.Recorder

  @invite_only_message "self-registration is disabled; ask an administrator for an account"
  @effects :register_with_sso_after_commit

  @impl true
  def change(changeset, _opts, _context) do
    info = Ash.Changeset.get_argument(changeset, :user_info) || %{}
    email = info["email"]

    cond do
      not (is_binary(email) and email != "") ->
        Ash.Changeset.add_error(changeset, field: :email, message: "identity carries no email")

      not email_verified?(info) ->
        Ash.Changeset.add_error(changeset,
          field: :email,
          message: "identity email is not verified by the provider"
        )

      true ->
        gate(changeset, info, email)
    end
  end

  defp gate(changeset, info, email) do
    # One short-circuited existence probe: linked identity first (the
    # stable match), then email. Reused for BOTH the invite-only gate and
    # to skip the ~250ms bcrypt hash for returning users (whose insert
    # payload is discarded by the upsert match anyway).
    known? = known_account?(info, email)

    cond do
      known? or Application.get_env(:kiln_cms, :registration_enabled, true) ->
        admit(changeset, info, email, known?)

      # Invite-only, an unknown address: admitted only on an invitation a
      # standing platform admin sent (#2450), honoured below.
      invited_by_platform_admin?(email) ->
        changeset
        |> admit(info, email, known?)
        |> Ash.Changeset.after_action(&honour_invitations/2)
        |> Ash.Changeset.after_transaction(&replay/2)

      true ->
        Ash.Changeset.add_error(changeset, invite_only_error())
    end
  end

  defp admit(changeset, info, email, known?) do
    changeset
    |> Ash.Changeset.change_attribute(:email, email)
    |> maybe_unusable_password(known?)
    |> maybe_set_name(info)
    |> Ash.Changeset.before_transaction(&take_over_unconfirmed(&1, email))
    |> Ash.Changeset.after_action(&refuse_held/2)
    |> Ash.Changeset.after_action(&stamp_second_step/2)
  end

  # After the held refusal, so a refused sign-in carries nothing. The metadata
  # rides the record to `AuthController.success/4`; nothing stores it.
  defp stamp_second_step(changeset, record) do
    case OperatorSso.second_step(Ash.Changeset.get_argument(changeset, :oauth_tokens)) do
      {:ok, at} -> {:ok, Ash.Resource.put_metadata(record, :sso_second_factor_at, at)}
      {:error, _refusal} -> {:ok, record}
    end
  end

  # The same refusal for every address the invite-only gate turns away, with
  # or without an invitation of any kind, so the answer tells nobody which
  # addresses are invited.
  defp invite_only_error,
    do: InvalidAttribute.exception(field: :email, message: @invite_only_message)

  defp invited_by_platform_admin?(email) do
    case live_invitations(email) do
      {:ok, invitations} -> Enum.any?(invitations, &Invitations.sent_by_platform_admin?/1)
      {:error, _error} -> false
    end
  end

  defp live_invitations(email, opts \\ []) do
    # authorize?: false — the system-only lookup of the invitations the
    # provider's verified address holds, on an SSO callback before anyone is
    # signed in. Only decides; nothing read is shown to the caller.
    Accounts.list_live_invitations_for_address(email, Keyword.put(opts, :authorize?, false))
  end

  # Runs after `refuse_held/2` and before the identity link and the token. The
  # gate admitted this address as unknown; the row must be the one this write
  # inserted, which alone carries the id the create generated (a matched row
  # keeps its own: `upsert_fields` is `[:email]`). An account that appeared
  # meanwhile is refused like an uninvited address, and a retry finds it known.
  defp honour_invitations(changeset, user) do
    if inserted?(changeset, user) do
      write_context = Map.take(changeset.context, [Recorder.context_key(), Recorder.tenant_key()])

      # Captured, as `Changes.AcceptInvitation` does: anything honouring
      # leaves for after the commit waits for this action's own, `replay/2`.
      {result, effects} = AfterCommit.capture(fn -> honour_each(user, write_context) end)

      case result do
        {:ok, []} -> {:error, invite_only_error()}
        {:ok, _honoured} -> {:ok, Ash.Resource.put_metadata(user, @effects, effects)}
        {:error, error} -> {:error, error}
      end
    else
      {:error, invite_only_error()}
    end
  end

  # The primary key's default is generated before the action's hooks run, so
  # the changeset an `after_action` sees carries it.
  defp inserted?(changeset, user) do
    id = Ash.Changeset.get_attribute(changeset, :id)
    is_binary(id) and user.id == id
  end

  # Every live invitation the address holds, locked, of which those a standing
  # platform admin sent (checked again under the lock) are honoured.
  defp honour_each(user, write_context) do
    with {:ok, invitations} <-
           live_invitations(to_string(user.email), query: Ash.Query.lock(Invitation, :for_update)) do
      invitations
      |> Enum.filter(&Invitations.sent_by_platform_admin?/1)
      |> Enum.reduce_while({:ok, []}, &honour_one(&1, &2, user, write_context))
    end
  end

  defp honour_one(invitation, {:ok, honoured}, user, write_context) do
    case Invitations.honour(user, invitation, write_context, via: :sso, carry_legacy?: false) do
      {:ok, outcome} -> {:cont, {:ok, [outcome | honoured]}}
      {:error, error} -> {:halt, {:error, error}}
    end
  end

  # Run what `honour_invitations/2` captured once the upsert has committed. A
  # rolled-back sign-in carries no record, and the effects are dropped with it.
  defp replay(_changeset, {:ok, user}) do
    user.__metadata__ |> Map.get(@effects, []) |> AfterCommit.replay()
    {:ok, %{user | __metadata__: Map.delete(user.__metadata__, @effects)}}
  end

  defp replay(_changeset, other), do: other

  # Anyone can register an unconfirmed account for any address and choose its
  # password. Linking the provider's identity to that account as it stands
  # would sign the address's owner in to an account a stranger can still open.
  # So the first SSO sign-in to an unconfirmed account takes it over, as a
  # magic link does (`User.:take_over_by_sso`): the password is replaced with
  # one nobody knows, and every token, second factor, passkey, push device and
  # API key it held is forgotten. Runs before the upsert's transaction opens, in
  # its own: the takeover's after-commit effects (session eviction, audit
  # events) must not wait on, or be undone with, the identity link's write.
  defp take_over_unconfirmed(changeset, email) do
    case unconfirmed_account(email) do
      {:ok, nil} ->
        changeset

      {:ok, user} ->
        # authorize?: false — a pre-auth flow with no actor: the provider's
        # verified identity is the credential, and the action is system-only
        # (`forbid_if always()`, and its change refuses any actor).
        case Accounts.take_over_by_sso(user, %{},
               authorize?: false,
               context:
                 Map.take(changeset.context, [Recorder.context_key(), Recorder.tenant_key()])
             ) do
          {:ok, _claimed} -> changeset
          {:error, error} -> keep_or_refuse(changeset, error)
        end

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # The row the upsert matched, as the write returned it. Declared on the
  # action above `IdentityChange` and `GenerateTokenChange`, so this
  # `after_action` runs before either.
  defp refuse_held(_changeset, record) do
    if RestoreHold.held?(record),
      do: {:error, RestoreHeld.exception(field: :email)},
      else: {:ok, record}
  end

  # Confirmed between the read and the lock: nothing to take over.
  defp keep_or_refuse(changeset, error) do
    if already_confirmed?(error), do: changeset, else: Ash.Changeset.add_error(changeset, error)
  end

  defp already_confirmed?(%AlreadyConfirmed{}), do: true

  defp already_confirmed?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &already_confirmed?/1)

  defp already_confirmed?(_error), do: false

  defp unconfirmed_account(email) do
    # authorize?: false — an SSO callback, before anyone is signed in. Only the
    # row's id and `confirmed_at` decide anything, and nothing read leaves here.
    Accounts.User
    |> Ash.Query.filter(email == ^email and is_nil(confirmed_at))
    |> Ash.read_one(authorize?: false)
  end

  defp email_verified?(info) do
    case Map.fetch(info, "email_verified") do
      {:ok, value} ->
        value in [true, "true"]

      :error ->
        # Claim absent: only trusted when the operator opted in for their IdP.
        :kiln_cms
        |> Application.get_env(:sso_oidc, [])
        |> Keyword.get(:assume_email_verified, false)
    end
  end

  # A valid-but-unusable bcrypt hash, minted once at compile time from random
  # bytes whose plaintext is discarded. Used as the insert placeholder for
  # KNOWN accounts, whose insert values the upsert match throws away anyway —
  # a fresh ~250ms bcrypt per returning SSO sign-in would be pure wasted CPU
  # on the auth hot path. (The value must still be well-formed: the NOT NULL
  # validation runs before upsert resolution, and `Bcrypt.verify_pass`
  # tolerates only real hashes.)
  @unusable_hash Bcrypt.hash_pwd_salt(32 |> :crypto.strong_rand_bytes() |> Base.encode64())

  # `hashed_password` is non-null (password auth), but an SSO account has none:
  # a genuinely NEW account gets its own unguessable random hash (password
  # sign-in only works after an explicit reset); a known account's discarded
  # insert payload gets the compile-time placeholder.
  defp maybe_unusable_password(changeset, true = _known?) do
    Ash.Changeset.force_change_new_attribute(changeset, :hashed_password, @unusable_hash)
  end

  defp maybe_unusable_password(changeset, false) do
    Ash.Changeset.force_change_new_attribute(
      changeset,
      :hashed_password,
      Bcrypt.hash_pwd_salt(32 |> :crypto.strong_rand_bytes() |> Base.encode64())
    )
  end

  # Only set the display name for a NEW account (no clobbering a chosen name on
  # a returning user — matched rows only write `upsert_fields`).
  defp maybe_set_name(changeset, info) do
    case info["name"] do
      name when is_binary(name) and name != "" ->
        Ash.Changeset.change_new_attribute(changeset, :name, name)

      _ ->
        changeset
    end
  end

  defp known_account?(info, email) do
    identity_linked?(info["sub"] || info["uid"]) or existing_user?(email)
  end

  # A stored provider identity for this iss/sub — the stable match the
  # strategy's resolver will coerce the upsert to.
  defp identity_linked?(sub) when is_binary(sub) and sub != "" do
    # authorize?: false — an SSO callback, before anyone is signed in — there
    # is no actor. An existence check the invite-only gate decides on.
    KilnCMS.Accounts.UserIdentity
    |> Ash.Query.filter(strategy == "sso" and uid == ^sub)
    |> Ash.exists?(authorize?: false)
  end

  defp identity_linked?(_), do: false

  # The domain's canonical email lookup (code interface — AGENTS.md), so the
  # invite-only gate can't drift from what the rest of the app considers an
  # existing account.
  defp existing_user?(email) do
    # authorize?: false — same pre-auth callback, no actor; the answer only
    # decides whether the invite-only gate admits the sign-in, and is never
    # shown to the caller.
    match?({:ok, %{}}, Accounts.get_user_by_email(email, authorize?: false))
  end
end
