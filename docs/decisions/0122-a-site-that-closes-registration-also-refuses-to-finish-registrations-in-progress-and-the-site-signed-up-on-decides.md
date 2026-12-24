# 0122. A site that closes registration also refuses to finish registrations in progress, and the site signed up on decides

- **Status**: accepted (2026-12-24)
- **References**: [ADR 0118](0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)
  (a sign-up belongs to the site it was made on, and writes a membership
  there); [ADR 0024](0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md)
  (the approval queue); [ADR 0050](0050-a-site-invitation-is-its-own-row-not-an-account-written-up-front.md)
  (invitations); #2594 (how an unconfirmed account becomes a confirmed one).
- **Changelog**: the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added and Upgrade notes.

## The problem

Registration could be closed only for the whole deployment, at build time
(`config :kiln_cms, :registration_enabled, false`). A site admin on a
deployment with several sites had no way to stop sign-ups on their own site.
Approval (`SiteRegistration.approval_required`) is not that: it still creates
an account for anyone who asks, and leaves an admin a queue to empty.

A per-site switch that refuses `:register_with_password` is the obvious
build, and it leaves three questions the obvious build answers wrongly or not
at all.

- **What about the sign-ups already made?** An account that signed up
  yesterday and has not confirmed its address is a registration in progress.
  Anyone can register addresses they do not own, so a site that closes
  because of a wave of them would see the wave finish registering after the
  door was shut.
- **Which site is being asked?** A sign-up names its site by the request's
  host. A confirmation link, a reset link and a magic link work on any host
  of the installation.
- **Which other ways in are the site's to close?** A site's own single
  sign-on creates accounts and memberships. So does the operator's provider,
  and so does an invitation.

## Decision

`SiteRegistration.registration_closed` (boolean, off by default, saved by an
admin of the site like the approval switches) means **nobody registers on
this site**, and a registration is anything that would give a person their
first standing here by their own act.

1. **A password sign-up is refused before anything is spent or looked up.**
   `Changes.RefuseClosedRegistration` is declared on
   `User.:register_with_password` right after the per-address throttle, in a
   `before_transaction` hook. No verification token, breach lookup, hash or
   address lookup happens first, so a known and an unknown address get the
   same answer and nobody is mailed.
2. **The site's own single sign-on gives nobody a first membership**
   (`SiteSso.Admission`, rule 6): an unknown address is not provisioned and
   an existing account with no row on the site is not given one. A row in
   any status signs in as before.
3. **An unconfirmed account that signed up on the site cannot confirm.**
   `Changes.RefuseClosedConfirmation` refuses `:confirm_new_user`,
   `:reset_password_with_token` on an unconfirmed row, and
   `:take_over_by_magic_link` (so the magic-link sign-in fails). A confirmed
   account is never touched.
4. **The account's site decides, not the request's.** The sites consulted
   for a confirmation are those where the account holds a membership its own
   sign-up wrote and no admin has let in since: an active row still
   `self_registered` (ADR 0118), or a `created_account` row that still waits
   or was turned away. Any one of them closed refuses. A row an admin wrote,
   approved or changed does not count, and an account with memberships but
   no such row is not refused. An account with no memberships at all holds
   its tier on the default site, so the default site decides for it.
5. **An invitation and the operator's provider stay open.**
   `:register_with_invitation`, `:accept_invitation_with_password`,
   `:register_with_sso` and `:take_over_by_sso` do not read the switch, and
   the site's provider still provisions an invited address.
6. **The side ways onto the site close with it.** A paid membership gives no
   first membership there (`Billing.Validations.RegistrationApproved`,
   `Billing.Entitlements`): closed is judged as approval-required is, so an
   account that already holds a tier may pay. A registration the expiry
   turned away cannot be put back on the waiting list
   (`Changes.RequeueExpiredRegistration`), and
   `Accounts.ConfirmationResend.request/2` mails no link that could not
   confirm.
7. **It fails closed, and it only narrows.** An unreadable setting refuses
   with a retryable error and spends no confirmation token. The deployment's
   switch is still checked: a site cannot open what the operator closed.

Why each:

- *Confirmation is refused* because the alternative makes closing depend on
  when the attacker started. The refusal is told only after the token (and,
  for the confirmation link, the sign-up password) checks out, so it reaches
  the applicant and nobody else.
- *The account's site* because the host a link is opened on is the
  applicant's choice. Judging by the request would let them confirm on any
  open site's host, and would refuse a member of an open site who happened
  to follow a link on a closed one.
- *An admin's decision outranks the closure* because closing is about people
  nobody chose. An account an admin approved, added or edited was chosen, so
  the site's closure does not stop it confirming its address.
- *Invitations stay open* because an invitation is an admin's decision about
  one address, which is what closing registration leaves as the way in. It is
  the same rule as the deployment's invite-only mode.
- *The operator's provider stays open* because it signs in to the whole
  installation and belongs to the operator. A site admin closing their site
  must not be able to stop the operator's users signing in, and an account
  that provider creates holds nothing on the closed site.

## Consequences

- An account that signed up before the close on a site **without** approval
  is already an active viewer there, and signs in with its password whether
  or not it is confirmed. Closing stops it confirming; it does not remove
  it. An admin removes or rejects the row.
- The default site's switch decides for every unconfirmed account that holds
  no membership at all, wherever it signed up.
- An existing account that holds an invitation is still refused by the
  closed site's own single sign-on, and accepts by its invitation link.
- An unconfirmed account that signed up on a closed site can still be
  confirmed by the two open doors: an accepted invitation, and a sign-in
  through the operator's provider, both of which take the account over.
- The sign-in page hides the register form only when the setting was read as
  closed. On an unreadable setting the form shows and the action refuses.
- While a site is closed its two approval switches have nothing to act on.
- `CMS.save_site_registration/2` is an upsert whose omitted switches arrive
  as their defaults, and this switch's default is the open direction. A save
  that leaves `registration_closed` out therefore keeps the stored value
  (`CMS.Changes.KeepRegistrationClosed`), and is refused if that cannot be
  read.
- A node on a release before the switch ignores it. Sites close only once
  every node runs the release, and a rollback reopens them.

## Rejected

- **Refusing only new sign-ups.** Simplest, and it leaves the registrations
  the site most wants stopped free to finish.
- **Erasing or rejecting unconfirmed sign-ups when the site closes.** Closing
  is a switch an admin may flip back the same afternoon. A refusal is undone
  by reopening; an erasure is not. Rejecting and erasing stay explicit acts
  on **Registrations**.
- **Judging a confirmation by the request's host.** See above: the applicant
  picks the host.
- **Refusing confirmation on every host while any site is closed.** One site's
  admin would then decide for every other site's applicants.
- **Closing the operator's provider for the site.** It has no site: its
  accounts hold no membership, and there is nothing of the closed site's for
  it to be refused from.
- **Refusing invitations too.** Then a closed site could admit nobody without
  reopening to everybody.
- **A policy instead of a change.** The four actions have no actor to judge,
  and the refusal has to carry a reason the pages can tell apart from a bad
  token.
- **A resource-wide change on `User`.** Every other update would be asked for
  an atomic form of it; the three confirming actions are not atomic, so it is
  declared on each.
