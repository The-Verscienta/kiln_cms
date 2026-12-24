defmodule KilnCMS.CMS.SiteRegistration do
  @moduledoc """
  Whether a self-registration on this site waits for a site admin's approval
  (#2251): `approval_required`, off by default and for a site with no row.

  When it is on, `:register_with_password` on this site's host still creates
  the account, and records a `:pending` `KilnCMS.Accounts.OrgMembership` beside
  it (`KilnCMS.Accounts.Changes.QueueRegistration`). Until an admin approves it
  under `/editor/registrations` the account may sign in but holds nothing on
  any site (`KilnCMS.Accounts.Scoping`). Invitations and the instance's SSO are
  not queued. With open registration switched off for the deployment
  (`:registration_enabled`) the setting has nothing to act on.

  `approval_for_site_sso` does the same for a **new** account this site's own
  single sign-on provisions (`KilnCMS.Accounts.SiteSso.Admission`): the
  account is created and its membership here is `:pending`, not `:viewer`.
  It is independent of `approval_required`: a site may let its own provider's
  people straight in while holding password sign-ups, or the other way round.
  An account that already exists is admitted as it always was.

  `rejected_accounts` decides what rejecting a registration does to the
  account (#2514): `:keep` (the default) keeps it, so the address cannot
  register here again; `:erase_unconfirmed` erases it when the address was
  never confirmed and the account is nothing but that application
  (`KilnCMS.Accounts.Registrations.Erasure`). A confirmed rejection is always
  kept.

  `registration_closed` turns self-registration off for this site alone: a
  password sign-up on its host is refused before anything is created
  (`KilnCMS.Accounts.Changes.RefuseClosedRegistration`), its own single
  sign-on gives nobody a first membership here (`SiteSso.Admission`), and an
  account that signed up here earlier and never confirmed its address can no
  longer confirm it (`KilnCMS.Accounts.Changes.RefuseClosedConfirmation`).
  A paid membership gives nobody a first membership here either
  (`KilnCMS.Billing.Validations.RegistrationApproved`), and a registration the
  expiry turned away does not go back on the waiting list
  (`KilnCMS.Accounts.Changes.RequeueExpiredRegistration`).
  Invitations still work, people who already belong keep signing in, and the
  operator's own provider is not a site's to close. While it is on, the two
  approval switches have nothing to act on. It only ever narrows: a site
  cannot open what the deployment closed (`:registration_enabled`).

  The site decides; there is no operator default (ADR 0018 only constrains a
  site against a ceiling, and this has none). `KilnCMS.Accounts.RegistrationPolicy`
  resolves it, failing **closed**: a row that cannot be read refuses the
  registration rather than letting it in unreviewed.

  One row per organization, created lazily, admin-only to read and write — the
  `KilnCMS.CMS.SitePasswordPolicy` shape. The registration reads it as
  `KilnCMS.OrgSettings.system(:registrations)` (`system_actions:` admits `read`
  and nothing else), because a registration has no admin actor to read it as.
  """
  use KilnCMS.CMS.OrgSettings,
    table: "site_registration",
    accept: [
      :registration_closed,
      :approval_required,
      :approval_for_site_sso,
      :rejected_accounts,
      :expire_unconfirmed_after_days
    ],
    read: :admin,
    # A save that leaves `registration_closed` out keeps the stored value:
    # its default is the open direction.
    save_changes: [KilnCMS.CMS.Changes.KeepRegistrationClosed],
    admin_columns: [
      :registration_closed,
      :approval_required,
      :approval_for_site_sso,
      :rejected_accounts,
      :expire_unconfirmed_after_days,
      :updated_at
    ],
    system_actions: [read: :registrations]

  attributes do
    # Nobody may register on this site: not with a password, not as a first
    # membership through its own single sign-on, and not by confirming an
    # address that signed up before it closed. Off by default.
    attribute :registration_closed, :boolean do
      default false
      allow_nil? false
      public? true
    end

    attribute :approval_required, :boolean do
      default false
      allow_nil? false
      public? true
    end

    # A new account this site's own single sign-on provisions waits too
    # (#2514). Off by default and independent of `approval_required`.
    attribute :approval_for_site_sso, :boolean do
      default false
      allow_nil? false
      public? true
    end

    # What rejecting does to the account (#2514). Kept by default; erased only
    # for an unconfirmed address, when nothing else hangs off the account.
    attribute :rejected_accounts, :atom do
      default :keep
      allow_nil? false
      public? true
      constraints one_of: [:keep, :erase_unconfirmed]
    end

    # Turn away a registration still unconfirmed after this many days (#2515).
    # `nil`, the default, never does. The upper bound is
    # `Registrations.bulk_max_days/0`, the console's bulk rejection's own.
    attribute :expire_unconfirmed_after_days, :integer do
      public? true
      constraints min: 1, max: 365
    end
  end

  validations do
    # Only a standing admin may change the expiry (#2515): the rejections it
    # causes run daily and outlast a temporary admin's grant.
    validate KilnCMS.CMS.Validations.RegistrationExpiryStandingAdmin,
      on: [:create, :update, :destroy]
  end
end
