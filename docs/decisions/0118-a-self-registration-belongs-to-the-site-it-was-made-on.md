# 0118. A self-registration belongs to the site it was made on

- **Status**: accepted (2026-12-19), built. Steps 1 and 2 of the build order
  shipped in 1.18.0; steps 3 and 4 ship in the release after it. Amended
  2026-12-22 while building them: see
  [As built](#as-built). "Today" below means before steps 3 and 4.
- **References**: [#2515](https://github.com/The-Verscienta/kiln_cms/issues/2515)
  item 4; [ADR 0024](0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md)
  (the approval queue, which left this open); #336 (memberships), #419
  (per-site tiers), [#1543](https://github.com/The-Verscienta/kiln_cms/issues/1543)
  (the audiences fallback 1.0 removed),
  [#3179](https://github.com/The-Verscienta/kiln_cms/issues/3179) (approving
  never lowers anyone).
- **Changelog**: the release that ships it, under Changed and Upgrade notes.

## The problem

Where a new account belongs depends on a switch that is not about that.
Someone signs up with a password on site B, which is not the default site:

| B requires approval | The default site requires approval | Today |
|---|---|---|
| yes | either | a pending row on B; once approved, a viewer on **B** |
| no | yes | a pending row on the **default site**, in its admins' queue |
| no | no | no row: a viewer on the **default site**, nothing on B |

The last two rows come from one rule in `KilnCMS.Accounts.Scoping`: an account
with no memberships holds its `User.role` on the default site. It was written
for accounts older than memberships, and every open sign-up still lands in it.

- **B's admins cannot see who signed up on B.** The account is not on B's Team
  page. If the default site requires approval, B's applicants wait in another
  site's queue, in front of admins who never heard of them.
- **B's rules do not reach B's readers.** A second factor required "for
  everyone" on B covers B's tiers, and these accounts have none there.
- **The default site collects readers it never asked for.**
- **The first membership moves the account.** A paid membership or an
  invitation anywhere makes it affiliated, and the default-site tier is gone.

On an install with one site the question barely shows: the site signed up on is
the default site.

## Decision

**1. Every password sign-up writes a membership on the site it was made on, in
the account's transaction.** `Changes.QueueRegistration` already writes a
pending row when that site requires approval. When it does not, it writes an
active `:viewer` row there, with no audiences, custom role or scopes. The
default site is no exception.

**2. The default-site fallback queue goes.** It exists because a sign-up on B
would otherwise be an unreviewed viewer on the default site. With a row on B
the account is affiliated and holds nothing on the default site, so there is
nothing to review there. A sign-up then reads one setting, its own site's, and
fails closed on that one only.

**3. The row has its own system-only action**, admitted to
`SystemActor.new(:registrations)` like `:queue_registration`, and its own
security event. It does not use the general `:create`, which records
`role_granted`: nobody granted anything, and a wave of sign-ups would bury the
grants an admin reads that log for. It raises no alert.

**4. A bare viewer row elsewhere no longer counts as access for a site's own
single sign-on.** `SiteSso.Admission` refuses an account that holds a
membership on any other site. Today an open sign-up has none, so site A's
provider may sign it in. With part 1 alone, anyone who had ever signed up on
the default site would be refused at A. So `isolated/2` ignores a row that is
active, `:viewer`, and carries no live grant, audiences, custom role, scopes
or field grants. Such a row reads what an anonymous visitor reads, which is
what the rule already concedes to a membership-less viewer. A row that gains
any of those is access from the next sign-in on. A pending or rejected row is
judged the same way (amended 2026-12-21): a bare one grants less than an active
viewer row, so it is not access; one that carries any of those is.

**5. An existing account admitted by a site's single sign-on gets a row
there.** Today it signs in and holds nothing on the site whose provider
vouched for it. If it has no row on that site, admission writes one in the
same way as for a new account: pending when `approval_for_site_sso` is on,
active otherwise. One case comes first. An account with no memberships and a
standing or temporary tier above viewer (admitted only on the default site) is
carried by `LegacyAffiliation.ensure_default_membership/2` and never queued,
so #3179 still holds.

**6. Other existing accounts are left alone.** Kiln never recorded which site a
membership-less account signed up on, so any backfill onto another site would
be a guess. They keep their standing tier on the default site until something
gives them a row, as today.

Two ways in are not covered:

- **The operator's own provider** (`:register_with_sso`) signs in to the whole
  installation, not to a site. Its new accounts stay membership-less.
- **`/setup` and accepted invitations** already decide where the account
  belongs.

## What changes for whom

| | Before | After |
|---|---|---|
| New sign-up on the default site, no approval | viewer there, no row | viewer there, with a row |
| New sign-up on B, no approval | viewer on the default site, nothing on B | viewer on B, nothing on the default site |
| The same, default site requires approval | waits on the default site | viewer on B, waits nowhere |
| Sign-up on a site that requires approval | pending there | the same |
| An existing account with no row, first admitted by site A's own single sign-on | viewer on the default site, nothing on A | viewer (or pending) on A, nothing on the default site |
| Any other account that exists already | | the same |

A viewer reads what an anonymous visitor reads, plus the audiences on their
row, and neither path gives audiences. So nobody gains or loses content. What
moves is which site lists the account, whose second-factor and password rules
cover it, and where it counts as "let in" when a site that requires approval
decides who may pay.

**The third row is a loosening, accepted deliberately.** An operator may have turned approval on at the default site
expecting it to catch sign-ups on every other site. After this it does not:
each site decides for itself. The account still gets nothing on the default
site without an admin there.

## What it costs

- **The Team page has to change first.** `TeamLive` loads every membership of
  the site in one read. With open registration that becomes every reader. It
  needs paging, and self-registered readers kept out of the default view.
- **Sign-ups add rows**, one per account, and bots sign up. The expiry job
  (#2515) clears pending rows only. Clearing active, never-confirmed ones is a
  separate question, left out here.
- **Adding someone who signed up answers "already on this site".** An admin
  changes their tier on Team instead. An accepted invitation at a higher tier
  still raises it, a site admin's only while no admin has decided about the
  row ([As built](#as-built)).
- **Removing someone's last membership makes them a default-site viewer**
  (`Changes.RevokeLegacyTier`). That is so today, but more accounts will have
  a last membership to remove. On a default site that requires approval,
  removing a reader from B would therefore let them in on the default site
  without review. In that case the removal leaves a rejected row on B instead
  of no row ([As built](#as-built)).

## Considered

- **Leave it, and document it.** No work and no upgrade note. Every site but
  the default stays unable to see its own readers, and ADR 0024's fallback
  queue stays. This is the right answer if sites other than the default never
  open registration.
- **Write the row only on sites other than the default.** Smaller, and the
  default site's Team page stays short. It keeps two kinds of reader on the
  default site for good, and the legacy rule could never be retired.
- **Remove the legacy rule outright**, so an account with no membership holds
  nothing anywhere. The cleanest end state, but it takes the tier from every
  account older than memberships. This decision stops new accounts depending on
  the rule, which is the first step towards that; removing it belongs in a
  major release, after a backfill onto the default site like
  `LegacyAudiencesWorker`'s.
- **Put new rows on the default site whatever the host.** It matches today's
  tier and no one's intent.
- **A per-site switch for the old behaviour.** It would keep both models alive
  in every later change to registration.

## Upgrade notes

- New sign-ups on a site other than the default belong to that site and are no
  longer viewers on the default site.
- **If the default site requires approval and other sites do not**, sign-ups on
  those sites stop waiting in the default site's queue. Turn approval on for
  each site that wants it, before upgrading. Rows already waiting stay and are
  decided as before.
- One additive migration, for `org_memberships.self_registered`; the row itself
  needs no schema change. During a rolling deploy an
  older node still creates membership-less accounts, which keep working as
  existing accounts do. A rollback reads the new rows as ordinary viewers,
  but on a node older than 1.18 a site's single sign-on refuses accounts that
  hold one on another site. So go through 1.18 first, or don't roll.
- During a rolling deploy, a tier edit made on an older node doesn't clear
  `self_registered`. Change members' tiers once every node is upgraded.
- The new security event type must be tolerated by a rollback, as ADR 0024
  notes for its own.

## Build order

1. Page the Team list, and separate self-registered readers.
2. The single sign-on rule (part 4), on its own: it changes nothing until rows
   exist, and must be on every node before they do.
3. The row, the action and event, and removing the fallback queue (parts 1 to
   3), with the last-membership case settled.
4. The row for existing single sign-on accounts (part 5).

## As built

Steps 3 and 4 follow the decision, with these amendments (2026-12-22). Where
the text above differs, this section is right.

**A site admin's invitation may raise an untouched self-registration.** An
invitation from anyone but a standing platform admin raises no existing member,
so that a site admin's link can't undo a platform admin's demotion. With part
1, that would have made a site admin's *Editor* invitation do nothing for
anyone who had signed up first, though the same invitation creates an editor
otherwise. So `org_memberships.self_registered` marks a row `:register_member`
wrote, and such a row may be raised. The mark goes when an admin changes the
tier, custom role, type scopes or field grants, gives a temporary tier, or when
an invitation raises the row; an edit of the audiences alone, which billing
also makes, keeps it. The action checks it on the locked row. A row that came
through the approval queue never has it: an admin decided there.

**The row a last removal leaves is conditional.** Removing an account's last
membership leaves a `:rejected` viewer row on the site it was removed from
(`OrgMembership.:keep_removed`, system-only) only when the **default site**
requires approval, whichever site the removal was on. A setting that can't be
read counts as "requires approval", which grants less. On a default site that
needs no approval the account becomes a viewer there, as anyone could by
signing up, and no row is kept. A platform admin, standing or temporary, and
an erased account get none. The removal's `role_revoked` is the only event. An
admin of that site lets the person back in by approving them, which takes a
confirmed address, or with a newer invitation.

**An account with account-wide audiences gets no row from another site's
single sign-on.** It signs in and holds nothing there, as before. Its audiences
belong to the default site, and it joins that one first. On the default site
it is carried like an account with a tier above viewer: part 5's first case
covers both.

**A default-site row that replaces a legacy tier starts when the account did.**
A site's second-factor grace period counts from the membership's creation, so a
row dated now would hand a fresh grace period to someone past theirs.
`Changes.KeepMemberSince` dates the row from the account, both when the legacy
tier is carried and when a membership-less viewer joins the default site by its
single sign-on. A row that waits for approval is dated when it was queued.

**Part 5 is decided under the account's lock**, on the account and its rows as
re-read there, and the single sign-on rules are asked again. A setting that
can't be read refuses the sign-in, for an existing account with no row as for a
new one. `approval_for_site_sso` therefore holds existing accounts too, and
its label in the console speaks of people who join, not of new accounts.

**A removed person can come back.** Someone removed from site A with no row
left there, because they belong elsewhere or the default site needs no
approval, becomes a viewer of A again when they sign in with A's provider, or
waits when `approval_for_site_sso` is on. This is accepted: the site chose the
provider. A rejected row stays rejected.

**Consequences elsewhere.** The *Editor* and *Viewer* platform roles do nothing
for an account with a membership, which is now every new sign-up; the Accounts
page says so and points to Team. `mix kiln.beta.round` sets an adopted
tester's default-site membership as well as the account's role. While the
console shares an origin, a last membership may be removed when the account has
no more than a plain viewer role to fall back to
([ADR 0093](0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)).

## Settled with the owner

1. A self-registration belongs to the site it was made on.
2. Approval on the default site stops covering sign-ups on other sites; the
   upgrade note above tells operators what to turn on first.
3. The operator's own provider is left out for now.
4. It ships in a minor release, with the upgrade note: who reads what does not
   change.
