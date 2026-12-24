defmodule KilnCMS.Accounts.SiteSso.Admission do
  @moduledoc """
  Who a site's own identity provider may sign in (#1561).

  `KilnCMS.Accounts.SiteSso` has already verified the ID token — signature,
  issuer, audience, expiry, nonce. That proves *the site's provider* asserted
  these claims. It proves nothing about whether the site may speak for the
  account they name, because accounts belong to the whole deployment and the
  provider is one a site admin chose. So every rule below must pass, in order,
  on every sign-in:

    1. **A verified email.** The claims carry `email`, and `email_verified` is
       `true` (or `"true"`). No opt-out, unlike the operator's
       `assume_email_verified`: a site cannot vouch for an address its own
       provider will not vouch for.
    2. **A domain the site verified.** The address's domain is one of the
       site's `KilnCMS.CMS.SiteSsoDomain` rows with `verified_at` set, **and**
       its TXT record is still published right now
       (`KilnCMS.Accounts.SiteSso.DomainCheck.published?/2`). Exact match: a
       verified `example.com` does not cover `mail.example.com`.
    3. **An account with no access anywhere else.** See below.
    4. **A confirmed account.** An existing account whose owner never confirmed
       its address may have been registered by someone else in advance (a
       pre-hijack); signing the provider's user into it would hand them that
       stranger's password too. Refused, as the operator's provider does.
    5. **No new account under invite-only, unless invited.** An unknown
       address is provisioned (`:viewer`, with a `:viewer` membership on this
       site only) while open registration is on (`:registration_enabled`).
       An address with a live invitation to this site (#2450) is provisioned
       in either mode, with the membership the invitation names, as
       accepting it does; see below. Otherwise, under invite-only, refused.

    6. **No first membership on a site that closed registration, unless
       invited.** See "A site that closed registration" below.

  ## An invited address

  The provider's verified address, on a domain this site verified (rules 1
  and 2), proves the mailbox as the mailed link would. So an address with no
  account and a live invitation to this site, from any sender, gets a
  confirmed account and the invitation is honoured in the same transaction
  (`KilnCMS.Accounts.Invitations.honour/4`, `via: :sso`): the membership at
  the invited tier, the invitation consumed, and `invitation_accepted`
  recorded. An `:admin` invitation only while its sender is still a standing
  platform admin (`Invitations.inviter_still_admin?/1`). The invitation is
  read again under a row lock inside the transaction; gone or expired by then
  (revoked, or accepted by its link meanwhile), or its sender no longer
  qualifying, the address is judged by the rules as if it had never been
  invited. The invitation is the site's decision, so it is honoured whatever
  the registration mode and the approval setting below: nothing is queued.
  The account holds this site's membership and nothing else, so rule 3 holds.
  An existing account is admitted by the rules above and accepts an
  invitation with its link.

  ## A new account may wait for approval

  When the site has `approval_for_site_sso` on (`KilnCMS.CMS.SiteRegistration`,
  #2514), a provisioned account's membership is a **pending** registration
  (`OrgMembership.:queue_registration`, `method: :site_sso`) instead of an
  active `:viewer` one (`:register_member`). The account signs in, holds
  nothing on any site until a site admin approves it under
  `/editor/registrations`, and the site's admins are told it is waiting once
  the account commits. The switch is independent of `approval_required`
  (password sign-ups).

  ## A site that closed registration

  With `registration_closed` on (`KilnCMS.CMS.SiteRegistration`), the site's
  provider gives nobody a first membership here: an unknown address is not
  provisioned, and an existing account with no row on this site is not given
  one. Both are refused (`:registration_closed`) and nothing is written. An
  invited address is provisioned as above, since the invitation is the site's
  own decision. An account that already has a row here, in any status, signs
  in as before; so does one the next section carries or leaves without a row,
  which is not a registration. The switch is read with the approval setting,
  in the same read, and an unreadable one refuses the same way.

  ## An existing account joins the site

  An existing account the rules admit, with no membership on this site, gets
  one the same way (ADR 0118): pending when `approval_for_site_sso` is on, an
  active `:viewer` otherwise. One that has a row here, in any status, keeps it
  as it is, so a rejected person stays rejected. Two cases come first, for an
  account with no memberships at all:

    * on the default site, one that holds more there than a new viewer would (a
      standing or temporary tier above `:viewer`, or account-wide audiences)
      is carried by `LegacyAffiliation.ensure_default_membership/2` and never
      queued, so approving a registration never lowers anyone (#3179). Rule 3
      refuses such a tier on any other site;
    * on another site, one with account-wide audiences gets no row: it would
      make the account affiliated, and `LegacyAudiencesWorker` would then no
      longer move its audiences to the default site.

  It is decided and written under the account's lock
  (`AccountLock.no_key_update/1`) on the account and rows as re-read there, so
  a demotion or a new membership elsewhere that lands during the sign-in is
  seen, and the rules are asked again.

  The setting is read before the transaction, and only when a membership
  would be written. An unreadable setting refuses the sign-in
  (`:registration_settings_unavailable`) and creates nothing: letting the
  account in as a `:viewer` is the direction a site that turned approval on
  meant to prevent.

  Then, and only then, a session token is minted
  (`Accounts.complete_site_sso_sign_in/2`), and the web layer completes the
  sign-in through `KilnCMSWeb.AuthController.success/4` — so an account with a
  second factor still has to enter it.

  ## Rule 3: the cross-site line

  A site-provider sign-in yields an ordinary, deployment-wide session. Kiln has
  no session scoped to one site, so the guarantee is made at admission instead:
  **a site's provider never signs in an account that has any access on any
  other site.** Concretely it refuses an account that

    * is a platform admin — by its standing role or a live temporary grant
      (`KilnCMS.Accounts.RoleGrant.effective_role/1`);
    * holds an `OrgMembership` on any other organization, unless that row is a
      **plain viewer**: `:viewer`, with no live
      temporary tier, audiences, custom role, scopes or field grants. Such a
      row reads what an anonymous visitor reads, so it is no more than the
      membership-less viewer this rule always admitted (ADR 0118). A viewer
      row carrying any of those is access, whatever its status. A registration
      still pending or rejected is judged the same way: it grants nothing
      while it is one, and approving it as it stands makes a plain viewer, so
      a bare one is no access either;
    * holds no memberships at all and an `:editor` or `:admin` global role,
      when this site is not the default org — that role is a tier on the
      default org (`Scoping.effective_tier/2`'s legacy branch).

  Refused accounts can still sign in every other way (password, magic link,
  passkey, the operator's provider). The refusal is checked on every sign-in, so
  an account that gains access elsewhere later stops being admissible here from
  its next sign-in.

  What rule 3 does not cover: a session a site's provider minted *before* the
  account gained access elsewhere keeps working until it ends, like any other
  session. That is no wider than what rule 2 already concedes: whoever controls
  a domain's DNS controls its mail, and could take the same account over with a
  password reset. `docs/threat-model.md` records it.
  """

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountLock
  alias KilnCMS.Accounts.Changes.KeepMemberSince
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.LegacyAffiliation
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.SiteSso.DomainCheck
  alias KilnCMS.AfterCommit
  alias KilnCMS.CMS
  alias KilnCMS.Notifications.Registrations
  alias KilnCMS.Security.Recorder
  alias KilnCMS.SystemActor

  @type refusal ::
          :no_email
          | :email_unverified
          | :domain_not_verified
          | :domain_check_failed
          | :access_elsewhere
          | :unconfirmed_account
          | :restore_held
          | :registration_disabled
          | :registration_closed
          | :registration_settings_unavailable
          | :sign_in_failed

  @doc """
  Admit `claims` (a verified ID token's) to `org_id`: `{:ok, user}` with a
  session token in `user.__metadata__.token`, or `{:error, refusal}`.

  `context` is the request's Ash context (`KilnCMS.Security.AuthEvents.context/2`),
  so the audit event of a membership written here carries the client address.
  """
  @spec admit(Ash.UUID.t(), map(), map()) :: {:ok, Accounts.User.t()} | {:error, refusal()}
  def admit(org_id, claims, context \\ %{})
      when is_binary(org_id) and is_map(claims) and is_map(context) do
    write_context = Map.take(context, [Recorder.context_key(), Recorder.tenant_key()])

    with {:ok, email} <- email(claims),
         :ok <- email_verified(claims),
         :ok <- domain_verified(org_id, DomainCheck.email_domain(email)),
         {:ok, user} <- account(org_id, email, claims, write_context) do
      mint(user)
    end
  end

  @doc """
  The site's verified domains (`verified_at` set) — `:error` when they cannot
  be read, which callers treat as "none may be vouched for".
  """
  @spec verified_domains(Ash.UUID.t()) :: {:ok, [CMS.SiteSsoDomain.t()]} | :error
  def verified_domains(org_id) when is_binary(org_id) do
    # authorize?: false — a pre-auth read on the sign-in path, with no actor
    # yet. Safe: the tenant is the request's own org, and nothing read is shown.
    case CMS.list_site_sso_domains(tenant: org_id, authorize?: false) do
      {:ok, rows} -> {:ok, Enum.reject(rows, &is_nil(&1.verified_at))}
      {:error, _error} -> :error
    end
  rescue
    _exception -> :error
  end

  @doc """
  Rule 3 alone: `:ok` when `user` has no access on any org but `org_id`; a
  plain viewer membership elsewhere is not access. Public so the rule can be
  tested exhaustively on its own.
  """
  @spec isolated(Accounts.User.t(), Ash.UUID.t()) :: :ok | {:error, :access_elsewhere}
  def isolated(user, org_id) do
    # authorize?: false — every membership the account holds, on every org, is
    # exactly the question — a caller-scoped read would hide the ones that
    # refuse. Pre-auth, and only used to decide; nothing is returned.
    memberships = Accounts.list_memberships_for_user!(user.id, authorize?: false)

    cond do
      platform_admin?(user) ->
        {:error, :access_elsewhere}

      Enum.any?(memberships, &(&1.organization_id != org_id and not plain_viewer?(&1))) ->
        {:error, :access_elsewhere}

      memberships == [] and legacy_access_elsewhere?(user, org_id) ->
        {:error, :access_elsewhere}

      true ->
        :ok
    end
  end

  # A membership that gives its holder nothing an anonymous visitor lacks.
  # Every axis is named, so a row carrying any of them is access. Asked on
  # every sign-in: a row that gains one refuses from the next. `status` is not
  # weighed: a row that is not active grants less than the same row active.
  defp plain_viewer?(
         %{
           role: :viewer,
           role_id: nil,
           audiences: [],
           editable_types: [],
           readable_types: [],
           field_grants: field_grants,
           field_read_grants: field_read_grants
         } = membership
       )
       when field_grants == %{} and field_read_grants == %{},
       do: RoleGrant.effective_role(membership) == :viewer

  defp plain_viewer?(_membership), do: false

  @doc "A sentence fragment for a refusal, for logs."
  @spec describe_refusal(refusal()) :: String.t()
  def describe_refusal(:no_email), do: "the ID token carries no email"
  def describe_refusal(:email_unverified), do: "the provider did not verify the email"

  def describe_refusal(:domain_not_verified),
    do: "the email's domain is not one this site has verified"

  def describe_refusal(:domain_check_failed),
    do: "the site's verified domains could not be read"

  def describe_refusal(:access_elsewhere),
    do: "the account has access on another site or on the whole deployment"

  def describe_refusal(:unconfirmed_account), do: "the account's email was never confirmed"

  def describe_refusal(:restore_held),
    do: "the account is held after a restore until an administrator approves it"

  def describe_refusal(:registration_disabled), do: "open registration is off"

  def describe_refusal(:registration_closed),
    do: "the site has closed registration and the account does not belong to it"

  def describe_refusal(:registration_settings_unavailable),
    do: "the site's registration settings could not be read"

  def describe_refusal(:sign_in_failed), do: "the session could not be created"
  def describe_refusal(other), do: inspect(other)

  # -- the rules -------------------------------------------------------------

  defp email(%{"email" => email}) when is_binary(email) do
    case String.trim(email) do
      "" -> {:error, :no_email}
      trimmed -> {:ok, trimmed}
    end
  end

  defp email(_claims), do: {:error, :no_email}

  defp email_verified(%{"email_verified" => value}) when value in [true, "true"], do: :ok
  defp email_verified(_claims), do: {:error, :email_unverified}

  defp domain_verified(_org_id, nil), do: {:error, :domain_not_verified}

  defp domain_verified(org_id, domain) do
    case verified_domains(org_id) do
      {:ok, rows} -> rows |> Enum.find(&(&1.domain == domain)) |> still_published()
      :error -> {:error, :domain_check_failed}
    end
  end

  # The stamp says an admin proved control once; the record has to be there
  # now, too.
  defp still_published(nil), do: {:error, :domain_not_verified}

  defp still_published(row) do
    if DomainCheck.published?(row.domain, row.verification_token),
      do: :ok,
      else: {:error, :domain_not_verified}
  end

  defp account(org_id, email, claims, write_context) do
    # authorize?: false — a pre-auth lookup of the account the verified ID
    # token names (rules 1 and 2 have passed); there is no actor to ask as.
    case Accounts.get_user_by_email(email, authorize?: false) do
      {:ok, %Accounts.User{} = user} ->
        with :ok <- isolated(user, org_id),
             :ok <- confirmed(user),
             :ok <- not_held(user) do
          join(org_id, user, write_context)
        end

      _no_account ->
        provision(org_id, email, claims, write_context)
    end
  end

  defp confirmed(%{confirmed_at: %DateTime{}}), do: :ok
  defp confirmed(_user), do: {:error, :unconfirmed_account}

  # Held after a restore (`KilnCMS.Accounts.RestoreHold`) until a platform
  # admin approves it. The session read refuses a held account too
  # (`Preparations.RefuseRestoreHeld`); refused here first, by name, so the
  # sign-in page can say why.
  defp not_held(user),
    do: if(RestoreHold.held?(user), do: {:error, :restore_held}, else: :ok)

  # An existing account on a site it has no membership on — see the moduledoc.
  defp join(org_id, user, write_context) do
    if member_here?(user.id, org_id) do
      {:ok, user}
    else
      with {:ok, mode} <- registration_mode(org_id),
           do: join_in_transaction(org_id, user, mode, write_context)
    end
  end

  # `deferring/1`: the writes' after-commit effects wait for this commit.
  defp join_in_transaction(org_id, user, mode, write_context) do
    result =
      AfterCommit.deferring(fn ->
        KilnCMS.Repo.transaction(fn ->
          org_id |> join_locked(user.id, mode, write_context) |> or_rollback()
        end)
      end)

    case result do
      {:ok, outcome} ->
        announce(org_id, outcome == :queued)
        {:ok, user}

      {:error, refusal}
      when refusal in [
             :access_elsewhere,
             :unconfirmed_account,
             :restore_held,
             :registration_closed
           ] ->
        {:error, refusal}

      {:error, error} ->
        settle_join(org_id, user, error)
    end
  end

  defp or_rollback({:ok, outcome}), do: outcome
  defp or_rollback({:error, reason}), do: KilnCMS.Repo.rollback(reason)

  # Asked after the transaction has ended: a membership another writer
  # created meanwhile (a second sign-in, an invitation accepted) is the row
  # this one wanted, and anything else fails the sign-in.
  defp settle_join(org_id, user, error) do
    if member_here?(user.id, org_id) do
      {:ok, user}
    else
      # The error's kind only: an Ash error can carry the address.
      Logger.warning(
        "Site single sign-on could not give an account its membership: " <>
          inspect(error_kind(error))
      )

      {:error, :sign_in_failed}
    end
  end

  defp join_locked(org_id, user_id, mode, write_context) do
    with {:ok, %{erased?: false}} <- AccountLock.no_key_update(user_id),
         # authorize?: false — the account being signed in, as stored now
         # that its row is locked; there is no actor yet.
         {:ok, user} <- Accounts.get_user(user_id, authorize?: false),
         :ok <- isolated(user, org_id),
         :ok <- confirmed(user),
         :ok <- not_held(user) do
      # authorize?: false — every row the account holds decides which one is
      # written; nothing is returned.
      memberships = Accounts.list_memberships_for_user!(user_id, authorize?: false)
      write_membership(placement(user, memberships, org_id), org_id, user, mode, write_context)
    else
      {:ok, %{erased?: true}} -> {:error, :sign_in_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp placement(user, [], org_id) do
    default? = org_id == Accounts.default_org_id()
    carries? = RoleGrant.effective_role(user) != :viewer or user.audiences != []

    cond do
      default? and carries? -> :carry
      # A viewer there already: the row starts when the account did.
      default? -> {:join, user.inserted_at}
      carries? -> :none
      true -> {:join, nil}
    end
  end

  defp placement(_user, memberships, org_id) do
    if Enum.any?(memberships, &(&1.organization_id == org_id)), do: :none, else: {:join, nil}
  end

  defp write_membership(:none, _org_id, _user, _mode, _context), do: {:ok, :kept}

  defp write_membership(:carry, _org_id, user, _mode, write_context) do
    # authorize?: false — the system carrying the account's own standing tier
    # onto the default site's membership; it grants nothing it did not hold.
    with {:ok, _membership} <-
           LegacyAffiliation.ensure_default_membership(user,
             authorize?: false,
             context: Map.merge(write_context, AfterCommit.context())
           ),
         do: {:ok, :joined}
  end

  # A first membership here is a registration, and the site takes none.
  defp write_membership({:join, _since}, _org_id, _user, :closed, _write_context),
    do: {:error, :registration_closed}

  defp write_membership({:join, _since}, org_id, user, :queue, write_context) do
    with {:ok, _membership} <- membership(org_id, user, false, true, write_context),
         do: {:ok, :queued}
  end

  defp write_membership({:join, since}, org_id, user, :open, write_context) do
    context = Map.put(write_context, KeepMemberSince.context_key(), since)

    with {:ok, _membership} <- membership(org_id, user, false, false, context),
         do: {:ok, :joined}
  end

  defp member_here?(user_id, org_id) do
    # authorize?: false — whether the account being signed in has a row on this
    # site, in any status; only decides.
    match?(
      {:ok, %{}},
      Accounts.get_org_membership(user_id, org_id, authorize?: false, not_found_error?: false)
    )
  end

  # An invited address first (#2450); without a live invitation, or when it
  # is gone by the time it is locked, the rules as for anyone else.
  defp provision(org_id, email, claims, write_context) do
    case invitation(org_id, email) do
      %Invitation{} ->
        case provision_invited(org_id, email, claims, write_context) do
          {:error, :invitation_gone} -> provision_uninvited(org_id, email, claims, write_context)
          result -> result
        end

      nil ->
        provision_uninvited(org_id, email, claims, write_context)
    end
  end

  defp provision_uninvited(org_id, email, claims, write_context) do
    if Application.get_env(:kiln_cms, :registration_enabled, true),
      do: provision_member(org_id, email, claims, write_context),
      else: {:error, :registration_disabled}
  end

  # One transaction: an account left without its membership would be a
  # membership-less `:viewer`, whose legacy tier lands on the default org rather
  # than on this site. The approval setting is read before it opens, so no
  # connection is held for the read.
  defp provision_member(org_id, email, claims, write_context) do
    with {:ok, mode} <- registration_mode(org_id),
         :ok <- open(mode),
         queue? = mode == :queue,
         {:ok, user} <- provision_in_transaction(org_id, email, claims, queue?, write_context) do
      announce(org_id, queue?)
      {:ok, user}
    end
  end

  # After the commit: the admins are told about a row that exists.
  defp announce(org_id, true), do: AfterCommit.run(fn -> Registrations.announce_org(org_id) end)
  defp announce(_org_id, false), do: :ok

  defp provision_in_transaction(org_id, email, claims, queue?, write_context) do
    case KilnCMS.Repo.transaction(fn ->
           create_member(org_id, email, claims, queue?, write_context)
         end) do
      {:ok, user} ->
        {:ok, user}

      {:error, error} ->
        Logger.warning("Site single sign-on could not provision an account: #{inspect(error)}")
        {:error, :sign_in_failed}
    end
  end

  # The address's live invitation to this site that may still be honoured, or
  # nil. `query` locks it when read inside the transaction.
  defp invitation(org_id, email, opts \\ []) do
    # authorize?: false — the system-only lookup of the invitation the
    # verified address holds on this site (rules 1 and 2 have passed). Only
    # decides; nothing read is shown to the caller.
    case Accounts.get_live_invitation_for_address(
           org_id,
           email,
           Keyword.merge([authorize?: false, not_found_error?: false], opts)
         ) do
      {:ok, %Invitation{} = invitation} ->
        if Invitations.inviter_still_admin?(invitation), do: invitation

      _none ->
        nil
    end
  end

  # One transaction: the account, then the invitation read again under a lock
  # and honoured. Gone by then, everything rolls back and the caller applies
  # the rules as for an uninvited address. `deferring/1`: what honouring an
  # invitation leaves for after the commit waits for this one.
  defp provision_invited(org_id, email, claims, write_context) do
    result =
      AfterCommit.deferring(fn ->
        KilnCMS.Repo.transaction(fn ->
          create_invited(org_id, email, claims, write_context)
        end)
      end)

    case result do
      {:ok, user} ->
        {:ok, user}

      {:error, :invitation_gone} ->
        {:error, :invitation_gone}

      {:error, error} ->
        # The error's kind only: an Ash error can carry the address.
        Logger.warning(
          "Site single sign-on could not provision an invited account: " <>
            inspect(error_kind(error))
        )

        {:error, :sign_in_failed}
    end
  end

  defp error_kind(%{__struct__: kind}), do: kind
  defp error_kind(other), do: other

  defp create_invited(org_id, email, claims, write_context) do
    with {:ok, user} <- register(email, claims, true),
         %Invitation{} = invitation <-
           invitation(org_id, email, query: Ash.Query.lock(Invitation, :for_update)),
         {:ok, _outcome} <-
           Invitations.honour(user, invitation, write_context, via: :sso, carry_legacy?: false) do
      user
    else
      nil -> KilnCMS.Repo.rollback(:invitation_gone)
      {:error, error} -> KilnCMS.Repo.rollback(error)
    end
  end

  # What a first membership on the site becomes: nothing (`:closed`), a
  # pending registration (`:queue`), or an active viewer row (`:open`).
  defp registration_mode(org_id) do
    case RegistrationPolicy.settings(org_id) do
      {:ok, %{registration_closed: true}} -> {:ok, :closed}
      {:ok, %{approval_for_site_sso: true}} -> {:ok, :queue}
      {:ok, _settings} -> {:ok, :open}
      {:error, :unavailable} -> {:error, :registration_settings_unavailable}
    end
  end

  defp open(:closed), do: {:error, :registration_closed}
  defp open(_mode), do: :ok

  defp create_member(org_id, email, claims, queue?, write_context) do
    with {:ok, user} <- register(email, claims, false),
         {:ok, _membership} <- membership(org_id, user, true, queue?, write_context) do
      user
    else
      {:error, error} -> KilnCMS.Repo.rollback(error)
    end
  end

  # `invited?`: the address holds a live invitation to this site, honoured in
  # the same transaction, so invite-only does not refuse it (rule 5).
  defp register(email, claims, invited?) do
    name = if is_binary(claims["name"]), do: claims["name"]

    # authorize?: false — the system-only provisioning action, reachable no
    # other way (see `User`'s policies), for an address that passed rules 1-2
    # and has no account yet.
    Accounts.register_with_site_sso(%{email: email, name: name, invited?: invited?},
      authorize?: false
    )
  end

  # The account's registration on this site, written by the one actor both
  # actions admit: pending when the site requires approval for its provider's
  # accounts, an active viewer otherwise.
  defp membership(org_id, user, new_account?, queue?, write_context) do
    attrs = %{
      organization_id: org_id,
      user_id: user.id,
      method: :site_sso,
      new_account?: new_account?
    }

    opts = [actor: SystemActor.new(:registrations), context: write_context]

    if queue?,
      do: Accounts.queue_registration(attrs, opts),
      else: Accounts.register_member(attrs, opts)
  end

  defp mint(user) do
    # authorize?: false — the system-only token read, which refuses any actor
    # itself; every admission rule above has passed for this user.
    case Accounts.complete_site_sso_sign_in(user.id, authorize?: false, not_found_error?: false) do
      {:ok, %Accounts.User{} = signed_in} -> {:ok, signed_in}
      _failure -> {:error, :sign_in_failed}
    end
  end

  defp platform_admin?(user),
    do: user.role == :admin or RoleGrant.effective_role(user) == :admin

  # A membership-less account's global editor/admin role is a tier on the
  # default org. (Its `User.audiences` no longer grant anything anywhere: 1.0
  # removed that fallback, #1543.)
  defp legacy_access_elsewhere?(user, org_id) do
    org_id != Accounts.default_org_id() and
      RoleGrant.effective_role(user) in [:editor, :admin]
  end
end
