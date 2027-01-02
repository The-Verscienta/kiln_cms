# Account administration

`/editor/accounts` is the instance-wide account register: who has signed up,
what they can do, and how to take it away. Platform-admin only
(`KilnCMS.Accounts.User.role == :admin`), because every resource behind it is
instance-wide rather than per-site.

## Where it sits next to `/editor/team`

The two pages answer adjacent questions and are deliberately separate surfaces,
because they are about different objects:

| | `/editor/team` | `/editor/accounts` |
|---|---|---|
| Lists | `OrgMembership` rows for **this site** | every `User` on the **instance** |
| Answers | who may author what *here* | who has registered at all |
| Sets | site tier, custom role, per-member scope axes | platform role, temporary role, audiences on this site |
| Can do | add an existing account to this site, or [invite an address by email](#invite-someone-to-a-site) (a site admin invites from Registrations) | create nothing — accounts arrive by sign-up, SSO, an accepted invitation or the first-run wizard |
| Also | publishing policy for the site | password resets, session revocation, account removal |

Both offer **temporary tiers** — the team page for the site tier, this page for
the platform role. See [Granular RBAC](granular-rbac.md) for how the tier
interacts with the scope axes.

## While the console shares an origin

On an install with more than one organization and `KILN_CONSOLE_HOST` unset,
both pages show a notice and turn their write controls off
([ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)).
A site's injected code runs on the same origin as the console there, and
could use your session to grant itself the platform role or mint a key, so
your platform-admin role authorizes none of that until `KILN_CONSOLE_HOST`
is set:

- **Off:** changing a platform role, granting a temporary role, audiences,
  password resets, approving an account held after a restore, lifting a
  sign-in pause, resetting someone's two-step sign-in, signing an account out
  everywhere, deleting an account,
  adding or inviting members, changing a member's tier or custom role,
  resending an invitation, and the custom roles.
- **Still on:** on the team page, removing a member, revoking an invitation
  and ending a member's temporary tier on this site; signing everyone out on
  every site. Removing a member is refused when the membership is pending or
  rejected, or when it is the account's last one and the account itself is
  more than a plain viewer: with no membership left, an account holds its
  account-wide role on the default site. Someone who only signed up to read
  can be removed.
- **Not affected:** a standing admin of a site inviting, resending and
  revoking on that site's **Registrations** page
  ([Invite someone as a site admin](#invite-someone-as-a-site-admin)). That
  is a site admin acting on their own site from its own host, not platform
  power, so it works whether or not `KILN_CONSOLE_HOST` is set, also for a
  platform admin who is a standing admin of that site.
- **Hidden:** other accounts on the register, which shows your own account
  only, so another account's platform role can't be ended there. The team
  page lists this site's members and invitations, with each member's account
  shown as "Hidden account". Other sites' rows aren't listed.

The rest is the reason to set `KILN_CONSOLE_HOST`
([code-injection.md](code-injection.md#what-a-platform-admin-cannot-do-while-the-console-shares-an-origin)).

## The register

Search matches email or name; the filters narrow by **Standing role** and by
**Status** (*Email not confirmed*, *Temporary role*, *Erased*, *Held after a
restore*). The role filter
is the **standing** role, not the effective one: it is what an admin set, and
hiding someone because they happen to be an admin until Friday would hide them
from the page that ends the grant. So a standing viewer with a live admin grant
is listed under *Viewer*, even though their row's badge reads *Admin*.

Each row leads with **Platform:** and one badge, the platform role that applies
now (see [See which role applies now](#see-which-role-applies-now)). The
account's status (*Email not confirmed*, *erased*, *Held after restore*) is a separate line of badges
under it, because none of it changes what the role allows.

**Email not confirmed is not a sign-in block.** Password sign-in, magic links
and the instance's own SSO all work for an unconfirmed account. A magic-link
sign-in to one confirms the address and takes the account over, password
included ([Confirming an address](#confirming-an-address)). The one thing that
waits on confirmation is a site's **own** single sign-on: it refuses to sign
its provider's user into an existing account whose address was never
confirmed, because someone else may have registered that address in advance
(`KilnCMS.Accounts.SiteSso.Admission`, rule 4).

## See which role applies now

Every screen that shows a role leads with the tier that applies **now**, as one
badge after a label that says which scope it is:

- **Platform:** is the account's platform role (`User.role`, or a live grant on
  the user). It decides instance-wide administration, such as this page.
- **On this site:** is the tier on one site, decided the same way the
  policies decide it (`Scoping.effective_tier/2`). A platform admin is admin on
  every site whatever their membership holds; otherwise it's the membership's
  tier, or for an account with no memberships at all, its platform role on the
  default site.

When a live temporary grant is behind the badge, a line under it says until
when and what it returns to:

> Admin is temporary: until 2026-11-14 17:00 UTC (7 days left), then Viewer.

When two grants are live and the second outlasts the first (a temporary
platform admin who also holds a temporary site tier), the line names both
steps:

> Admin is temporary: until 2026-11-10 09:00 UTC (3 days left), then Editor until 2026-11-14 17:00 UTC, then Viewer.

No line means nothing is due to change. That includes a temporary platform
admin whose membership on the site is a standing admin: the grant expiring
changes nothing there, so it isn't mentioned. Times are UTC; the count in
brackets reads *under an hour left*, *N hours left* below two days, and
*N days left* after that.

### Check an account's role

You need the platform admin role.

1. Open **Accounts** (`/editor/accounts`). Each row shows **Platform:** and the
   platform role that applies now, with the grant line under it if a temporary
   role is live.
2. Click the account's email (or **Manage**). The header repeats **Platform:**
   and its badge; the status line under it adds *2FA on* and *this is you* where
   they apply, and explains *Email not confirmed* in a sentence.
3. Scroll to **Sites**. Each site the account is a member of shows
   **On this site:** and the tier there. For a platform admin the badge reads
   *Admin* and a note names the tier the membership holds, for example
   "Site tier Viewer, overridden by the platform admin role." A custom role is
   listed under the badge as **Custom role:**.

   An account with no memberships at all (one made by `/setup`, or before
   per-site memberships existed) shows **On the default site:** instead, with
   the tier it holds there, and "No memberships: on the default site this
   account uses its platform role." It has no tier on any other site. For an
   erased account it says "No memberships. This account was erased, so it has
   no access to any site."

### Check a team member's role on this site

You need the platform admin role: **Team** is a platform-admin screen, and an
admin of one site is sent to the access-denied page.

1. Open **Team** (`/editor/team`). Each member row shows **On this site:** and
   the tier that applies now, with the grant line when a temporary tier is
   live.
2. A platform admin's row reads **On this site:** *Admin* with the
   "Site tier …, overridden by the platform admin role." note. Platform admins
   with no membership on the site are listed too, each with
   **On this site:** *Admin* and a line saying they are admin on every site
   through their account role. Neither carries a separate *Site admin* badge:
   the summary already says it.
3. Viewers with no custom role are in their own list, **Readers**, below the
   members. It shows the newest 50 and the total; **Load more** adds 50, and
   **Search readers by email** finds anyone in it (not offered
   [while the console shares an origin](#while-the-console-shares-an-origin), when addresses are hidden). Rows have the same **Edit**
   and remove buttons. Someone given a higher tier (a temporary one included)
   or a custom role moves to the members.

### Check your own access

Anyone who can reach the console (editor or admin on the site) can do this.

1. Open **Your settings** (`/editor/settings`).
2. In **Profile**, the **Your access** box shows **On this site:** and your tier
   now, with *platform admin* beside it when that's why. A temporary tier has
   its grant line.
3. If your tier will drop to viewer or no access, which ends your use of the
   console, the box also says "Your access to this console ends at
   2026-11-14 17:00 UTC." Save your work before then: pages you have open
   [close at that moment](#what-happens-to-an-open-page-when-a-temporary-role-ends).

### When the badge looks wrong

- **Someone else's badge still shows a tier whose grant has expired.** The page
  worked it out when it loaded. Reload it. The policies stopped honoring the
  grant the moment it expired, whatever the page still says. (When your own
  temporary role ends, the page
  [reloads or closes by itself](#what-happens-to-an-open-page-when-a-temporary-role-ends).)
- **A standing viewer with an admin grant doesn't appear under the *Admin*
  filter.** The **Standing role** filter matches the stored role, not the
  badge, and says so under the select: "Matches the stored role; a temporary
  grant doesn't count." That viewer is listed under *Viewer* while their badge
  reads *Admin*. Use the *Temporary role* status filter to find live grants.
- **The accounts list says *Viewer*, but the person edits a site.** **Platform:**
  is the platform role. Their tier on a site is under **Sites** on the account
  page, or on that site's **Team** page.
- **After a rollback, someone has no access and their role select shows a value
  Kiln doesn't offer.** A newer release gave them a role this one doesn't know,
  and an unknown role grants nothing. As a platform admin, choose a role for them
  on their account page or on **Team**, or roll forward
  ([New values in an atom column](releasing.md#new-values-in-an-atom-column)).
  A temporary role can't be granted until they have a role Kiln knows.
- **After a rollback, a site on someone's account page reads "No access" with a
  word in brackets**, such as "No access (suspended)". The word is the status a
  newer release gave their membership. This release doesn't know it, so the
  membership gives no tier and no audiences, and nobody can approve it here. The
  person is on neither **Team** nor **Registrations**. Roll forward to get the
  membership back.
- **After a rollback, a pending invitation reads "(not known to this release)"**
  after its tier, on **Team** and **Registrations**. It can't be accepted or sent
  again on this release. Revoke it and invite the person again with a tier this
  release has, or roll forward.

### When someone is turned away from a console page

A console page someone lacks the role for sends them to `/access-denied`, a
page answered with `403`, rather than to the home page with a passing message.
It says which role the page needs, what their own role on this site is, and
whom to ask. Someone whose temporary role ended while the page was open also
sees "Your temporary access has ended.":

- The heading reads "This page needs editor access", "This page needs admin
  access" or "This page needs platform admin access". Platform admin pages are
  the ones backed by the whole installation (Team, Accounts, Billing, Mail,
  API keys, Backups, System): an admin of one site cannot open them either.
- "You are signed in as (role) on (site)." with a line on what that role can
  do. An account with no role on the site (a member of another site, or a
  registration still [waiting for approval](#approving-registrations)) reads
  "You are signed in, but your account has no role on (site)." and is offered
  **Sign out**, to sign in with another account.
- "To get access, ask an admin of (site) to change your role." (or "... to give
  your account a role.", or, for a platform admin page, "ask the person who
  administers this installation.").
- An editor who opens **New** for a content type they haven't been given lands
  on the same page with the heading "You can't create (type) content on
  (site)" and "Editors write only the content types they have been given, and
  (type) isn't one of yours." It asks the person who administers this
  installation to add the type to the content types they may edit, under
  **Team**. For a custom type it names the **Custom content types (all of
  them)** choice, which covers every custom type. A link to this page for a
  type the editor can already create shows the generic copy instead.

To let them in, raise their tier on that site's **Team** page
([See which role applies now](#see-which-role-applies-now)). For a page that
needs platform admin access, give them the *Admin* platform role on
**Accounts**. *Editor* there does nothing for someone who belongs to a site,
and everyone who signs up does
([Change the platform role of an account](#change-the-platform-role-of-an-account)). For a
missing content type, tick it under **Content types they may edit** on
**Team**. They reload the page they wanted; nothing else needs clearing.

`access-denied` is a reserved root slug. A page slugged `access-denied`, or a
path alias under `/access-denied`, made before the upgrade that added this
page is shadowed by it. Operators list such records with
`mix kiln.reserved_paths` (in a release,
`bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'`) and give each a new
slug or alias. When a built-in page reserves its address and when it waits
behind your content instead:
[ADR 0059](decisions/0059-a-generated-page-is-served-only-as-the-last-fallback-of-the-404-funnel-not-as-a-route-or-a-reserved-segment.md).

Paging is `limit`/`offset` with one extra row read to decide whether "Next"
exists — the authentication resource's primary read carries no `pagination`, and
an account register is not worth teaching it to count.

## Change the platform role of an account

You need the platform admin role as your **standing** role: a temporary
platform admin is refused here, for the reason in
[Temporary roles](#temporary-roles) ("A grantee cannot grant").

1. Open **Accounts** (`/editor/accounts`) and click the account's email (or
   **Manage**).
2. To change the standing role: under **Platform access**, pick **Admin**,
   **Editor** or **Viewer** in **Platform role** and click **Save access**.
   The page says "Access updated." and the header's **Platform:** badge
   shows the new role. For an account that belongs to a site, only **Admin**
   changes what it can do: see below.
3. To grant a higher role for a while instead: under **Temporary role**, pick
   the **Grant role** and a duration in **For** (6 hours to 30 days), or a
   time in **Or until (UTC)**, and click **Grant**. The page says, for
   example, "Admin until 2026-11-21 17:00 UTC." The header's **Platform:**
   line then says until when and what follows; the **Temporary role** panel
   doesn't repeat it, and says instead "The temporary role under the
   platform role above ends on its own. To extend it or change the role, end
   it now and grant a new one." **End it now** ends it early.

**Editor and Viewer do nothing for an account that belongs to a site.** Such
an account takes its tier on each site from its membership there, and only
the *Admin* platform role overrides that. Everyone who signs up belongs to the
site they signed up on
([Which site a sign-up belongs to](#which-site-a-sign-up-belongs-to)), so this
is the usual case. The page says so under **Platform role**: "This account
belongs to a site, so only Admin changes what it can do here. To make it an
editor or a viewer, change its tier on that site's Team page." Under
**Temporary role** it says the same of a temporary editor. To make someone an
editor:

1. Open **Team** (`/editor/team`) on the host of the site they should edit.
2. Find them under **Readers** (**Search readers by email** finds anyone),
   click **Edit**, pick *Editor* and click **Save**. They move up to the
   members, and **On this site:** reads *Editor*.

If they aren't on that site's Team page, add them with **Add or invite**
([Invite someone to a site](#invite-someone-to-a-site)). *Editor* as a platform
role still applies to an account with no membership at all, on the default site
only.

**An erased account can't be given a platform role** (#3010). An erased
account's page shows "This account was erased. It can't be given a platform
role, a temporary role or audiences." in place of the **Platform access**,
**Audiences** and **Temporary role** panels: a tier or audiences on a
tombstone would put it back on the rosters erasure took it off. If the account
was erased while you had its page open, the first change you try fails with
"This account was erased after this page loaded, so nothing was changed." and
the page reloads to show the note. Ending a temporary role is refused too.
Erasure clears the temporary role itself, and one left on the row another way
still expires on its own.

A platform admin is an administrator on every site. So when the change makes
the account a platform admin and it has no second factor, the confirmation
goes on to say which sites
[require two-step sign-in](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)
of administrators: those that will ask for it at once, and those that give a
grace period, with the earliest deadline. For example: "sam@example.com has
no second factor, and a platform administrator is an administrator on every
site. Main requires one of them now: they'll be asked to set one up before
anything else." Up to three sites are named, and more are counted. The
warning never blocks the change; to spare the person the surprise, ask them
to add an authenticator app or a passkey first
([When you give someone a covered role](two-factor-auth.md#when-you-give-someone-a-covered-role)).

## Temporary roles

A grant is "admin until Friday": a higher role that expires on its own.

For a temporary **editor**, use the site's **Team** page. A temporary platform
role of *Editor* on **Accounts** does nothing for an account that belongs to a
site, for the reason in
[Change the platform role of an account](#change-the-platform-role-of-an-account); a
temporary *Admin* there works for anyone.

```elixir
KilnCMS.Accounts.grant_user_temporary_role(
  user,
  %{granted_role: :admin, granted_role_expires_at: ~U[2026-09-19 17:00:00Z]},
  actor: admin
)
```

Two columns carry it, on `User` (the platform role) and `OrgMembership` (the
site tier) alike: `granted_role` and `granted_role_expires_at`. The rules live
in `KilnCMS.Accounts.RoleGrant`.

**The standing role is never overwritten.** The obvious modelling — write the
elevated role into `role`, remember what to put back — makes a background sweep
load-bearing for authorization: miss it and a 48-hour admin is an admin forever.
Here `role` keeps the standing value for the whole life of the grant and
`granted_role` shadows it, so expiry is a *comparison* rather than an event.
Nothing has to run on time.

**How it reaches the policies: at the decision.** A loaded `role` is always the
standing tier — nothing rewrites it on read. Every place that decides what
someone may do asks `RoleGrant.effective_role/1`, which compares
`granted_role_expires_at` with the clock *now*:
`KilnCMS.Accounts.Checks.PlatformAdmin` (on every platform resource, in place of
`actor_attribute_equals(:role, :admin)`), `Scoping.effective_tier/2` (every
org-scoped tier check and the console nav) and
`LiveUserAuth.platform_admin_user?/1`. Rosters ask the same rule in SQL,
`RoleGrant.expression/1`.

Deciding at the decision matters because an actor struct outlives its load: a
LiveView assigns `current_user` once at mount, and the GraphQL socket freezes it
at connect. A grant stops authorizing the second it expires, whether or not
anything re-reads the account.

An earlier version folded a live grant into `role` on every read instead. It
still needed the decision-time check for those long-lived actors, and the fold
made every *write* of `role` hazardous: Ash drops a submitted attribute equal to
`changeset.data`, so promoting a temporary admin from an ordinary read silently
wrote nothing. It also fails in the unsafe direction — code that trusts a folded
`role` keeps honoring an expired grant — where code that reads `role` directly
today merely ignores a live one.

**Reading a tier in new code.** `user.role` is the standing tier. To ask what
someone may do *now*, call `RoleGrant.effective_role(user)` (platform role) or
`Scoping.effective_tier(user, org)` (on a site).

**Showing a tier on a page.** A page that has to *explain* a tier, not only act
on it, uses `KilnCMS.Accounts.Scoping.tier_source/2`. It returns the same tier
with the branch that decided it and the row whose grant columns govern it:

```elixir
Scoping.tier_source(user, org)
#=> {:admin, :platform, %User{}}       # platform admin, standing or granted
#=> {:editor, :member, %OrgMembership{}}
#=> {:viewer, :legacy, %User{}}        # no memberships, on the default org
#=> {:none, :none, nil}
```

`effective_tier/2` is `elem(tier_source(actor, subject), 0)`, so the two can't
disagree. `Scoping.tier_changes/2` lists the changes ahead as live grants
expire, as `[{expires_at, tier_after}]`, and `[]` when nothing is due to
change. The `*_for_membership/3` twins take a membership the page has just
read (`nil` for none on that org), so a re-read after a write shows what the
write left rather than the policy checks' memo. No policy calls any of these.
An open console page uses `tier_changes/2` to know when to check its reader
again (`KilnCMSWeb.RoleExpiry`). `KilnCMSWeb.RoleDisplay` renders all of this (`role_summary/1`,
`role_label/1`, `platform_access/1`, `site_access/2`); use it rather than
re-deriving a tier in a template.

**A grantee cannot grant.** `Validations.StandingAdminOnly` refuses
`:manage_access` and `:grant_temporary_role` on `User`, and every create/update
on `OrgMembership`, from an actor who is an admin only temporarily. Otherwise a
grantee could write `role: :admin` onto their own account or renew their own grant
indefinitely, and the bound would be whatever they chose. Ordinary admin work —
password resets, signing someone out, removing an account — stays available to
them. It is a validation rather than a policy because both resources open with an
admin bypass that would short-circuit a `forbid_if`.

**Only elevations.** A grant must name a higher tier than the row's own. A
temporary *demotion* is a demotion: write it to `role`, where it holds until
someone decides to undo it, rather than expiring quietly back into access nobody
re-approved.

**Setting the window.** Both consoles offer five durations (6 hours through 30
days) plus an explicit "or until" datetime in UTC, which wins when it is filled.
The presets cover what this is usually for ("cover me while I'm on call"); the
field covers what they cannot ("until the contractor's last day"). A past or
unparseable value is refused with a message rather than becoming "no expiry",
which `RoleGrant` would read as no grant at all.

**The hourly sweep** (`AshOban` triggers `expire_role_grants` on both resources)
clears the two dead columns and evicts the holder's live sockets. Enforcement does
not depend on it — see above. Both resources grant
`AshOban.Checks.AshObanInteraction` as an **unconditional** bypass, like
`KilnCMS.Accounts.Token`: the scheduler *reads* the rows before any worker writes,
and a grant scoped to the write action leaves that read filtered to nothing.

### What happens to an open page when a temporary role ends

A console page that was opened with a temporary role is checked again at the
moment the role ends, whether or not anyone touches it. It doesn't wait for the
hourly sweep.

| The person's own role | What the open page does |
| --- | --- |
| May not open the page | Goes to the access-denied page with "Your temporary access has ended." It doesn't ask about unsaved changes, and they are lost. |
| May still open it | Reloads itself within a second or two and shows what the remaining role may see. |
| May still open it, and the page is one that holds unsaved work (below) | Stays open with the unsaved work the remaining role may still save. If that role may not edit what is open, it goes to the access-denied page. |

A page that needs a platform admin (Team, Accounts, Billing, Mail, API keys,
Backups, System and the instance security log) closes when a temporary platform
role ends, also for someone who is still an admin of the site.

These pages stay open with unsaved work:

- **The content editor.** The text stays. A value typed into a field that only
  the ended role could change is dropped, and an open picker, version
  comparison or restore preview closes. A related record's card keeps its edits
  if the person may still edit that record.
- **The SEO bulk editor.** Rows with unsaved edits stay, with the edits the
  person may still save. With none left, the page reloads.
- **The form builder, the in-context editor and the Presentation console.** The
  unsaved edits stay.

Work that matters should be saved before the role ends. The person finds the
time under [Check your own access](#check-your-own-access). To give them longer,
a standing admin ends the temporary role and grants a new one; their open pages
then reconnect under the new role.

**When Kiln can't tell whether the person may stay**, for example because the
database is not answering, the page stays as it is and says "We can't check
your access right now. Nothing is being saved until we can, so keep this page
open." It asks again every few seconds. Nothing is saved or loaded meanwhile,
and no upload starts.

- In the content editor, what is typed during the wait is kept and saved once
  access is confirmed
  ([When the editor cannot check your access](working-copy.md#when-the-editor-cannot-check-your-access)).
- On any other page, what is typed during the wait isn't taken in, and it may
  disappear from the screen. Wait until the notice has gone, then check your
  latest edits and make them again where needed.
- With no answer after one minute in the content editor, or ten minutes on any
  other page, the page reconnects. Unsaved work on those other pages can be
  lost then.

The server log has a line for each time a page that holds unsaved work could
not be checked: "KilnCMSWeb.ContentEditorLive could not be judged again after a
role ended", with the page's own module name. If it repeats, look at the
database.

For a plugin's own console pages, see *Plugin console pages when a temporary
role ends* in [plugin-extensibility.md](plugin-extensibility.md).

## Audiences

The audience checkboxes set what gated content the account can read **on the
site the page is served from**, and they write that site's `OrgMembership` —
the value the read policy consults (see
[Reading gated content](memberships.md#reading-gated-content)). They never
write the global `User.audiences` column, which no access decision reads since
1.0 removed the no-membership fallback. To edit another site's audiences, open the page on
that site's host.

An account with no membership on the site gets one on the first save. Its role
is the tier the account already holds there, so the save changes what it can
read and never what it can author: a membership-less account on the default
site keeps its standing platform role (and a live temporary role, with its
expiry), and anyone else joins as a `:viewer`. The note under the heading says
which case applies before you save. The details, including the one extra write
for a membership-less account edited from another site, are in
[Paid memberships](memberships.md#editing-audiences-from-the-console).

An audience a billing tier has ever claimed is billing's to grant: a tick there
lasts until the next entitlement recompute. Comp a membership instead.

**A registration that is waiting or was rejected.** You can set audiences on a
registration that is [waiting for approval](#approving-registrations) or was
rejected. The boxes show what is stored on its registration, and the note
under the heading says it reads nothing gated here, and that the ticked
audiences apply once it is approved (or, for a rejected one, if it is approved
later). They take effect when it is approved, by a site admin from **Registrations** or by
an invitation, and grant nothing before that.

## Invite someone to a site

Bring a person onto one site with the tier they should have there, whether or
not they have an account yet. Who can invite, and from where:

| You are | Invite from | Tiers | Custom role | Resend and revoke |
|---|---|---|---|---|
| a platform admin | **Team** (`/editor/team`), or **Registrations** | any on Team; *Editor*, *Viewer* on Registrations | yes, on Team | every invitation |
| an admin of this site | **Registrations** (`/editor/registrations`), on this site's host | *Editor*, *Viewer* | no | invitations below admin with no custom role, whoever sent them |

Either way the role must be your **standing** one: a temporary admin, of the
platform or of the site, cannot invite or resend, because an accepted
invitation would outlast the grant. A temporary platform admin who stands admin
of the site is refused too. A site admin invites only to their own site, and
only from that site's own host: asking from another site's host is refused, so
a script on another site's pages can't use your session to invite people to
yours. Site admins invite from [Registrations](#invite-someone-as-a-site-admin);
the steps below are the platform admin's, on Team.

Invitations work on an invite-only site (`:registration_enabled` false) too,
and on a site that [closed registration](#close-registration-on-a-site):
that is what they are for there.

Why an invitation is not an account until it is accepted: [ADR 0050](decisions/0050-a-site-invitation-is-its-own-row-not-an-account-written-up-front.md).

1. Open the console on the host of the site you are inviting them to, then
   **Team** under **Operations** in the sidebar (`/editor/team`). Team acts on
   the site the console is showing.
2. Under **Members**, enter the address in **Email**. Pick a **Site tier**
   (*Viewer* is the default) and, if the site has custom roles, a **Custom
   role**. The note under the fields ends in **Learn more**, which opens this
   section in a new tab.
3. Click **Add or invite**. You see one of these results:
   - "Invitation sent to (address)." The address now appears under **Pending
     invitations (n)** with its tier, its custom role, "Invited by (you)." and
     "Expires (date and time, UTC)". The line under that heading sums up the
     rules in [Resend or revoke an invitation](#resend-or-revoke-an-invitation):
     "Links work for 7 days. Resending mails a new link and restarts the
     clock; the old link stops working. Expired invitations stay listed for
     30 days, and inviting the address again resends it."
   - "Member added to this site." The address already had a confirmed account,
     so it is on **Team** now (a viewer under **Readers**). Its owner is mailed "You were added to
     (site)" with a sign-in link. There is nothing more to do.
   - "Their registration on this site is approved, and they are now a
     member." The address has a confirmed account whose registration was
     [waiting for approval](#approving-registrations) here. Adding it approves
     the registration with the tier you picked, and the owner is mailed as
     for an add.
   - "Their registration on this site had been rejected; it's now approved,
     and they are a member." The same, for a registration an admin had
     rejected: adding the address reverses that rejection
     ([Invitations and registrations](#invitations-and-registrations)).

   - "They were already an editor here, above the tier you picked; nothing
     was lowered. Use Edit to change it." (or "an admin"). The address has a
     confirmed account with **no membership at all** that still holds a
     legacy editor or admin role (it shows as *legacy* on the default site),
     and you picked a lower tier on the default site. **Add or invite** never
     lowers anyone, as an accepted invitation never does
     ([If the invitee is already a member](#if-the-invitee-is-already-a-member)):
     the legacy tier is written to a membership of its own and kept, and the
     notice mail names that tier. A custom role you picked is not applied,
     because it went with the lower tier. If you did mean to lower the
     account, click **Edit** on its row in the member list and pick the tier
     there. A tier at or above the legacy role is an ordinary add.

   If the site [requires two-step sign-in](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)
   of the tier you picked and the person has no second factor, the message
   goes on to say when they must set one up
   ([When you give someone a covered role](two-factor-auth.md#when-you-give-someone-a-covered-role)).
   Changing a member's tier, a temporary tier and approving a registration
   warn the same way.
4. The invitee receives "You've been invited to (site)". The mail names you,
   the site and the tier, and carries an **Accept the invitation** link that
   works once and expires in 7 days.
5. They open the link. The page reads "Join (site)" and "You've been invited to
   (site) as (tier), at (address)." What they do next depends on the address:
   - **No account:** they fill in **Display name (optional)**, **Password** and
     **Password (again)**, and click **Set up my account**. They get a confirmed
     account with the invited tier on this site.
   - **A confirmed account:** they click **Accept invitation**. Nothing else
     about the account changes. If they are already a member of the site at a
     lower tier, accepting raises them to the invited tier, as long as you
     are still a standing platform admin when they accept
     ([If the invitee is already a member](#if-the-invitee-is-already-a-member)).
   - **An account that was registered but never confirmed:** they see the
     password form, with a note that an unconfirmed account was already started
     with this address. Choosing a password takes the account over: the old
     password stops working, every session the account held is signed out, and
     a display name the first registrant chose is cleared unless they enter one.
     Anyone can register an unconfirmed account for any address, so its old
     password proves nothing about who holds the mailbox. For the same reason
     every other credential on the account goes too
     ([What taking over an account removes](#what-taking-over-an-account-removes)).
6. They are sent to the sign-in page with "Your account is ready — sign in to
   (site)." or "You've joined (site) — sign in to continue." Someone who was
   already a member sees "You're now (tier) on (site) — sign in to continue."
   when the invitation raised them, or "You're already a member of (site) as
   (tier); nothing changed." when it did not ("Your account is ready. You were
   already a member of (site) as (tier), and that is unchanged." if they set a
   password). When taking over an unconfirmed account removed two-step
   verification, a passkey or an API key, the message goes on: "Any two-step
   verification, passkeys or API keys set up on this address before were
   removed; set them up again." They sign in as usual; a second factor still
   applies (a confirmed account keeps its own). On
   **Team** they are listed (a viewer under **Readers**), and their invitation is gone from
   **Pending invitations**.

The link opens on the invited site, whichever host you were on when you sent it.
A viewer's link uses the site's public host. An editor's or admin's link uses
the console host when `KILN_CONSOLE_HOST` is set, and the site's own host if it
is not ([Serving the console from its own host](multi-tenancy.md#serving-the-console-from-its-own-host)).
Opening the link changes nothing until a button is pressed, so a mail scanner
that follows it does no harm.

### What taking over an account removes

Accepting an invitation with a password over an account that was registered
but never confirmed (step 5) treats everything on that account as set up by a
stranger, because it may have been: whoever registered the address first could
sign in with their own password, and an admin may since have raised the
account's role or minted it a key. A password reset finished on such an
account, and a sign-in to one with a magic link or through the deployment's
single sign-on, do the same
([Confirming an address](#confirming-an-address)). In the same write as the
new password, the takeover:

- turns off **two-step verification**: the authenticator secret, its recovery
  codes, and any enrollment that was started but not confirmed;
- deletes every **passkey**;
- deletes every link to an **identity provider** (single sign-on);
- deletes every **push device**, so review notifications stop going to the
  stranger's browser;
- revokes every **API key** still live, including a draft-write key, which can
  then no longer sign in or rotate itself.

If any of these fails, nothing is accepted: the password, the invitation and
every credential stay as they were, the page shows an error, and the invitee
can submit again.

The invitee signs in with the new password alone. An editor or admin sets up
**Two-factor authentication** and **Passkeys** again under **Settings**
(`/editor/settings`), on the main host or a console host: on a site's own
address that page links to the main host instead
([Where second factors are managed](two-factor-auth.md#where-second-factors-are-managed)).
A viewer cannot reach that page, and sets up an
authenticator app or a passkey on `/account/two-factor` instead, where they
can also remove a passkey later
([Remove a passkey](passkeys.md#remove-a-passkey)). Each factor they add
emails them ([We email you when a second factor is added](two-factor-auth.md#we-email-you-when-a-second-factor-is-added)). An
admin who minted an API key for the account mints a new one under **API keys**
if it is still wanted; the old key stays listed as revoked.

The security log of the site the page was opened on records *Second factor
removed* and *Passkey removed* (with `via` `invitation`, `password_reset`,
`magic_link` or `sso`) and *API key revoked*, each with no person
([The security log](security-events.md)). Identity links and push devices are
removed without an entry.

A passkey, push device, two-step verification, new set of recovery codes or
new password the stranger was saving at that moment does not survive either:
it is either saved first and then removed or overwritten with the rest, or
refused once the account has changed hands. The stranger sees the page's
ordinary failure ("Couldn't verify that passkey — try again.", "Couldn't
register this device for notifications.", "That code isn't valid — try
again." for two-step verification and recovery codes, or "Couldn't change
your password. Check your current password and try again."), and their
sessions end as the accept commits.

A **confirmed** account accepting with one click keeps all of it, as does a
confirmed account resetting its password or signing in by magic link.

### Invite someone as a site admin

As a standing admin of a site, you invite people to it from
**Registrations** (`/editor/registrations`), on the site's own host (#2451).
Team stays a platform admin's page. You need the admin tier on the site as
your standing role; a temporary admin tier doesn't show the form.

1. Open the console on the site's host, then **Registrations** under
   **Sign-in & access** in the sidebar (`/editor/registrations`). Below the
   registration lists is **Invite someone**: "Email someone a link to join
   this site as an editor or a viewer. The link works for 7 days. To invite
   an admin or give a custom role, ask a platform admin."
2. Enter the address in **Email** and pick a **Site tier**, *Viewer* (the
   default) or *Editor*.
3. Click **Send invitation**. You see "Invitation sent to (address)." and the
   address appears under **Pending invitations (n)** with its tier, "Invited
   by (your name)." on your own invitations, and "Expires (date and time)
   UTC" (or "Expired" once the 7 days are up).
4. The invitee receives the same mail as for any invitation, naming you, the
   site and the tier, and accepts as in steps 5 and 6 above. Once they have,
   the row is gone from **Pending invitations** and the site's security log
   records *Invitation accepted*.

Three things differ from a platform admin's **Add or invite**:

- **It always sends an invitation.** An address that already has an account,
  is already a member here, or has a registration waiting here is invited all
  the same: nothing is added or approved, and the page says the same thing
  whatever the address holds, so it can't be used to find out who has an
  account. Approving a waiting registration is done in the list above, with
  **Approve**.
- **It raises only someone who joined by themselves.** If the invitee signed
  up here, or came in through the site's own single sign-on, and no admin has
  changed their tier since, accepting raises them to the tier you picked. Any
  other member keeps their tier and the page says "You're already a member of
  (site) as (tier); nothing changed."
  ([If the invitee is already a member](#if-the-invitee-is-already-a-member)).
- **A suppressed address is not named as one.** You see "Couldn't send an
  invitation to that address.": the suppression list is instance-wide and
  records other sites' bounces. Ask a platform admin if it should be cleared.

Each pending invitation below admin tier with no custom role has **Resend** and
the **×** revoke button, whoever sent it; an admin-tier invitation, or one
naming a custom role, has neither (a platform admin manages it on Team). A
temporary site admin sees no **Invite someone** at all.

If you stop being an admin of the site, the invitations you sent stay pending
until someone revokes them or they expire (7 days), as a platform admin's do.
They are at most *Editor*, they raise nobody whose tier an admin has decided,
and Team lists them with you as the sender. On Registrations another site
admin sees the row without the "Invited by" line, since they can't read your
account, and can still resend or revoke it.

A platform admin sees **Invite someone** on Registrations too. Their send
there does what **Add or invite** on Team does (it may add an account or
approve a registration, with the messages in step 3 of
[Invite someone to a site](#invite-someone-to-a-site)), at
*Editor* or *Viewer*: the form offers no other tier.

### Resend or revoke an invitation

Both buttons are on the invitation's row under **Pending invitations**, on
Team and, for a site admin, on Registrations.

- **Resend** mails a new link and restarts the 7 days. The previous link stops
  working. You see "Invitation sent again to (address)." A standing admin
  only, as for inviting: a site admin may resend invitations below admin with
  no custom role, and may not change one to admin or add a custom role. A
  resend makes you the invitation's sender. When a site admin resends one a
  platform admin sent, it becomes the site admin's: from then on, accepting it
  no longer raises someone who is already a member at a lower tier, and a
  single sign-on through the deployment's own provider no longer admits the
  address on it (the site's own provider and the link still do).
- The **×** button ("Revoke the invitation to (address)") asks "Revoke this
  invitation? Its link will stop working." Confirm, and you see "Invitation
  revoked." The row is gone.

An expired invitation stays listed as *Expired* until it is 30 days past its
expiry, when a daily job deletes it. Entering the same address in **Add or
invite** while it is expired resends it with the tier and custom role you
picked this time.

Below **Pending invitations** the page also says: "Changing a member's tier or
custom role, or removing them, deletes their pending invitation. So does adding
an invited address directly." Each of those deletes the invitation and records
*Invitation revoked* in the security log with you as the person
([If the invitee is already a member](#if-the-invitee-is-already-a-member)).

### If the invitee is already a member

**Add or invite** refuses an address that is already on the site, but a
person can join between the invitation and the accept: through the site's own
single sign-on, or by registering and being approved. Accepting then compares
the invited tier with the one they hold:

- **Lower than the invited tier, and a standing platform admin sent it:** the
  membership is raised to it. So is it when anyone else sent the invitation
  and the member is still an **untouched self-registration** (below). If the
  invitation names a custom role, the membership takes that too; if not, it
  keeps its own. Everything else on the row stays: audiences, content type
  scopes, field grants. The member's sessions are signed out once the accept
  commits, so their next request runs with the new tier. The security log
  records *Role granted*, with the previous role and no person.
- **The invited tier or higher, or anyone else sent it to a member an admin
  has decided about:** nothing changes, and the invitation is used up. An
  invitation never lowers anyone, and a site admin's link can't undo a
  platform admin's demotion (#2451): membership tiers are a platform admin's to
  change. The same holds for an invitation whose sender's account was deleted.

**An untouched self-registration** is a member who signed up on a site that
needs no approval, or came in through its own single sign-on, and whom no admin
has decided anything about
([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).
Had they not signed up first, the same invitation would have created their
membership at the invited tier, so it raises them to it. This ends for good
once an admin changes their tier, custom role, content type scopes or field
grants on **Team**, or gives them a temporary tier there, and once an
invitation has raised them. Changing only their audiences, or their paying for
a membership, doesn't end it. Someone let in from the approval queue was
decided about already, so only a platform admin's invitation raises them.
Memberships made before the release that added this count as decided.

An account that has **no membership at all** but still carries a legacy
editor or admin role (the account was created before site memberships and
shows as *legacy* on the default site) is treated the same way when the
invitation is to the **default site** and its tier is **lower** than the
standing role. The standing tier is written to a membership first (the
security log records *Role granted* with the legacy carry as its source;
audiences and a live temporary role come along, the temporary role with its
original expiry), and the accept then reports "You're already a member of
(site) as (tier); nothing changed." and uses the invitation up. Before this, such
an accept joined the account at the lower tier. An invitation at the **same
or a higher** tier is an ordinary join at the invited tier, with no carry.
Invitations to a site other than the default one already carried the legacy tier first. An admin's own
**Add or invite** follows the same rule (#3178): picking a lower tier for such
an account keeps its legacy tier and says so (step 3 of
[Invite someone](#invite-someone-to-a-site)); use **Edit** on Team afterwards
to lower it on purpose. Approving a registration never lowers such an account
either (#3179): such an account is never queued for approval. When it signs in
through the default site's own single sign-on it is let in at its standing
tier, which is written to a membership, even with
**People who join through this site's single sign-on wait for approval too** on.
Another site's single sign-on refuses it, because its legacy tier is access on
the default site.

**An invitation that changes nothing doesn't apply its custom role either**
(#3180). A custom role can narrow what someone may do, and an invitation never
lowers anyone. So when an accept changes nothing (the person already holds the
invited tier or a higher one, or the invitation may not raise them), and it
named a custom role they don't have:

- the page they accept on says a custom role was not applied, and to ask the
  administrator who invited them;
- the *Invitation accepted* entry in the site's [security log](security-events.md)
  shows **Custom role: not applied**. That entry is where you find out: nothing
  is sent to you.

To give them the role, edit their row on Team. If the custom role was deleted
before they accepted, nothing is reported. **Add or invite** says "The custom
role you picked was not applied." when it keeps an account's higher legacy tier.

The comparison is with the member's **standing** tier. A
[temporary role](#temporary-roles) above it is not counted, because it
expires; if the raise reaches or passes the temporary role, the temporary
role is cleared as no longer needed.

The invitation is the decision you made when you sent it, so a later decision
replaces it. When an admin changes a member's tier or custom role on Team
(**Edit**, then **Save**), or removes them (the trash button, "Remove
(address)"), the invitation still pending for that person's address on that
site is deleted in the same write, expired or not, and drops off **Pending
invitations**. The security log records it as *Invitation revoked*, with you
as the person. Otherwise a member you
had just demoted could use the old link to raise themselves back, and one you
had just removed could rejoin with it. Editing only a member's audiences or
type scopes, or giving them a temporary role, leaves the invitation alone.
Adding an invited address directly with **Add or invite** (it has a confirmed
account now) deletes its pending invitation too, also recorded as *Invitation
revoked* with you as the person.

Every accept is recorded as *Invitation accepted*, with the invitee as the
person and whether they joined, were raised, or already held the tier
(`outcome` `joined`, `raised` or `already_member`), and `custom_role`
`not_applied` when a custom role was dropped, so an invitation that drops
off **Pending invitations** without changing anything is still on the record
([security-events.md](security-events.md)).

Removing someone's last membership, on any site, also lowers their
account-wide role to viewer and ends a temporary role below admin on the
account, in the same write. An account with no memberships at all holds its
account-wide role on the default site, so without this a removed editor
would be an editor there again. The security log records each as *Role
revoked* at the platform level. A platform admin keeps the platform role.

### Remove someone and keep them out

Removing a member on **Team** ends their access to that site. What they hold
afterwards, and whether they can come back by themselves, depends on two
settings.

**If it was their last membership**, a rejected registration can stay behind;
the confirmation on **Team** mentions it for everyone, because it can't tell
you who belongs to another site. An account with none is a viewer on the
default site. When the default site
[requires approval](#approving-registrations), that would let them in there
unreviewed. So then, whichever site you removed them from, a **rejected**
registration is left on that site: they hold nothing anywhere, and they are
listed under **Rejected** on its **Registrations** page. The same happens when
the default site's setting can't be read at that moment. No rejected
registration is left for a platform admin or an erased account, or when the
default site doesn't require approval.

To let someone back in who was left rejected:

1. On the site you removed them from, open **Registrations** and click the
   **Rejected** tab.
2. Click **Approve** on their row. They are a *Viewer* there again. An
   invitation sent after the removal, or **Add or invite** on Team, lets them
   in too.

**Approve** isn't offered while their email address is unconfirmed. Ask them to
[reset their password](#password-resets), which confirms it. Until they are
approved they can't buy a paid membership on that site, and `/account` on that
site's address tells them "Your registration on (site) wasn't approved."

**They can come back through the site's own single sign-on.** If the site has
its own provider, a person you removed who signs in through it is a *Viewer*
there again, unless a rejected registration was left. Only a waiting
registration can be rejected, not a member. So to keep someone out:

1. Best, take them off at the provider, so it no longer signs them in.
2. Otherwise, on **Registrations**, tick **People who join through this site's
   single sign-on wait for approval too** and click **Save**, then remove them on
   **Team**. If they sign in through the provider again they appear under
   **Waiting for approval** and can read nothing gated. Click **Reject**: a
   rejected registration stays rejected however often they sign in.

### Invite from code

The Team page calls `KilnCMS.Accounts.add_or_invite_member/2`, which adds an
address with a confirmed account and invites any other. From a release shell
(`bin/kiln_cms remote`), as a standing platform admin:

```elixir
alias KilnCMS.Accounts

admin = Accounts.get_user_by_email!("you@example.com", authorize?: false)

Accounts.add_or_invite_member(
  %{organization_id: Accounts.default_org_id(), email: "new.editor@example.com", role: :editor},
  actor: admin
)
#=> {:ok, %{outcome: :invited, invitation: %KilnCMS.Accounts.Invitation{role: :editor, ...}}}
```

`outcome` is `:added` (with `membership:`), `:approved` or
`:approved_over_rejection` (a confirmed account's waiting or rejected
registration on the site approved with the chosen tier, with `membership:`),
`:kept_legacy_tier` (an account with no membership whose legacy tier is
above the one picked for the default site, kept rather than lowered, with
`membership:`, the carried row at the legacy tier, #3178, and
`custom_role_dropped?:`, whether you passed a `role_id` that was not applied),
`:invited` or `:reinvited` (an expired invitation sent again, with
`invitation:`). A refusal is
`{:error, %Ash.Error.Invalid{}}` carrying a
`KilnCMS.Accounts.Errors.InvitationRefused`;
`InvitationRefused.reason/1` returns `:already_member`, `:already_invited`,
`:suppressed`, `:undeliverable` (said to a site admin for a suppressed
address, and for an address the sites together have sent too many
invitations), `:mail_budget` (the address's budget on the inviter's own side
is spent: the operator's share for a platform admin, the site's share for
anyone else; see [Invitation mail budgets](#invitation-mail-budgets)) or
`:sender_budget`. Every read and write runs as `actor`, so an
editor, a viewer or no actor gets `Ash.Error.Forbidden` before the address is
looked up.

A standing site admin passes `tenant:` the site as well, as the Registrations
page does, and gets only `:invited` or `:reinvited`, or the `:already_invited`
refusal; without the tenant, at admin tier, or with a `role_id`, they get
`Ash.Error.Forbidden`:

```elixir
site_admin = Accounts.get_user_by_email!("site.admin@example.com", authorize?: false)
org_id = Accounts.default_org_id()

Accounts.add_or_invite_member(
  %{organization_id: org_id, email: "new.viewer@example.com", role: :viewer},
  actor: site_admin,
  tenant: org_id
)
#=> {:ok, %{outcome: :invited, invitation: %KilnCMS.Accounts.Invitation{role: :viewer, ...}}}
```

`invite_to_org/2`, `resend_invitation/3`, `revoke_invitation/2` and
`list_invitations_for_org/2` are the single steps. The accept actions are
system-only; only the invitation page calls them.

### When an invitation does not go through

On the Team page:

- **"That person is already on this site."** The address belongs to a member.
  Change their tier from their row instead.
- **"That address is already invited — resend it from Pending invitations."**
  A live invitation exists. Use **Resend**, or revoke it and invite again with a
  different tier.
- **"That address is on the mail suppression list, so the invitation would not
  arrive. Clear it under Mail first."** The address hard-bounced before. Remove
  it from the suppression list on **Mail** (`/editor/mail`, instance-wide) or
  the site's outgoing mail page (`/editor/site-mail`), then invite again.
- **"That address has been sent too many invitations in the last hour. Try
  again later."** The platform admins' share of the address is spent: 5
  invitations an hour by default, counted across every platform admin's
  sends and resends. Sites' invitations don't count toward it. See
  [Invitation mail budgets](#invitation-mail-budgets).
- **"This site has sent that address too many invitations in the last hour."**
  Shown instead of the message above when you are acting as this site's
  admin rather than as a platform admin (on a console host that withholds
  platform power): your sends spend this site's share of the address.
- **"You've sent too many invitations in the last hour. Try again later."**
  Each person can send 30 invitations an hour (sends and resends together),
  whatever the addresses, platform admins included, so a single account can't
  make the instance mail out invitation after invitation. The budget is
  described with the Registrations messages below.
- **An error ending "must be a valid email address".** The address has no `@`,
  more than one, a space in the domain, or is over 254 characters.
- **An error saying the tier "can only be granted by a standing admin".** Your
  admin role is temporary. Ask a standing platform admin to send it.

On Registrations, a site admin sees the same messages for an address that is
already invited and an invalid address, and also:

- **"You've sent too many invitations in the last hour. Try again later."**
  Your per-sender budget is spent: 30 invitations an hour per person, sends
  and resends together, whatever the addresses (#2451). It bounds what one
  account, a site admin's included, can make the instance mail out; the same
  budget applies to platform admins. An operator can change it with
  `config :kiln_cms, KilnCMS.Accounts.AccountThrottle, invitation_sender_budget: 30`;
  there is no environment variable for it.
- **"This site has sent that address too many invitations in the last hour."**
  This site's share of the address is spent: 5 invitations an hour by
  default, sends and resends together, counted for this site only. Other
  sites' invitations, and platform admins', don't spend it. Wait for the hour
  to pass. See [Invitation mail budgets](#invitation-mail-budgets).
- **"Couldn't send an invitation to that address."** No mail would go out to
  it: it is on a suppression list, or the sites together have sent it too
  many invitations in the last hour (20 by default). The page doesn't say
  which, because both record what other sites have done. Try again later,
  or ask a platform admin, who sees the reason. This site's first invitation
  to an address in an hour is never refused for the sites' total.
- **"You don't have permission to invite people to this site."** Your
  standing admin tier on this site ended, or was replaced by a temporary one,
  after you opened the page. Reload: without a standing admin tier the form
  is gone.
- **"Couldn't revoke that invitation."** The revoke was refused, for the same
  reason, or the invitation was accepted or revoked meanwhile. Reload the
  page to see the list as it stands.

On the invitation page:

- **"This invitation is no longer valid"** with "Ask a site admin to send you a
  new one." The link was made up, has expired, was revoked, was already used,
  or was replaced by a resend. An admin-tier invitation also shows this once
  the admin who sent it is no longer a standing platform admin, and so does
  an invitation to a site where the person's registration was rejected after
  the invitation was last sent
  ([Invitations and registrations](#invitations-and-registrations)). The page
  does not say which, on purpose. Send a new invitation.
- **"An account with this address already exists — accept the invitation with
  it."** An account was created for the address after the page opened, by
  sign-up or single sign-on. Nothing was set; the page now offers the branch
  that fits that account.
- **"Too many attempts from this address — try again shortly."** The same
  per-network budget as registration was spent.
- **"This password has appeared in a known data breach. Choose a different
  one."** The site's [breached-password policy](#breached-passwords) blocks it
  for the invited tier (blocking applies to administrators), or, for an
  existing account, a site the invitee already administers blocks it
  ([Someone who administers several sites](#someone-who-administers-several-sites)).
- **"You're already a member of (site) as (tier); nothing changed."** The
  invitee already held the invited tier or a higher one on the site, so the
  invitation was used up without changing anything
  ([If the invitee is already a member](#if-the-invitee-is-already-a-member)).
  To change their tier, edit their row on Team.

An invitee with no account can also accept by signing in with single sign-on
(#2450): through the site's own provider, for any invitation to that site, or
through the instance's provider, for invitations a platform admin sent (all of
them at once). The account is created with the invited tier and the invitation
is used up, as with the link, and the site's log records `invitation_accepted`
with `via` `sso`. Someone who already has an account accepts with the link. See
[Single sign-on](sso.md).

### Invitation mail budgets

Every invitation and resend is counted against two budgets before it is sent:
the sender's own (30 an hour per person, above) and one for the address.
Which address budget depends on who sends:

- **A platform admin** spends the operator's share of the address:
  `mail_budget` an hour (5 by default), shared by every platform admin.
  Sites' invitations never spend it, and it is not counted toward the
  sites' total below.
- **A site admin**, or a platform admin acting as a site's admin on a
  console host that withholds platform power, spends **this site's share**
  of the address: `invitation_site_mail_budget` an hour (5 by default). Each
  site has its own share, so one site's invitations never use up another's.
  A send the share admits is then counted against **the sites' total** for
  the address, `invitation_tenant_ceiling` an hour (20 by default), which
  bounds what all sites together send one address.

Two rules keep the total from shutting a site out:

- **A site's first invitation to an address in an hour always goes**, even
  when the sites' total is reached. It still counts toward the total.
- **An invitation the sites' total refuses is handed back** to the site's
  share, so a site's share counts only the invitations it sent.

A send refused for permissions (a site admin inviting to another site, an
editor) charges nothing. One that passes these budgets is charged even if
the write then fails, for example because the address already has a pending
invitation.

Both site budgets count an address as the mailbox it delivers to: case,
surrounding spaces, a `+tag` in the local part and a trailing dot on the
domain are ignored, so `Ada+news@Example.com.` and `ada@example.com` spend
the same share and the same total.

To change the numbers, set them in your config (there are no environment
variables for them), for example in `config/runtime.exs`:

```elixir
config :kiln_cms, KilnCMS.Accounts.AccountThrottle,
  # each site's share of one address, per mail window
  invitation_site_mail_budget: 5,
  # all sites together, per address, per mail window
  invitation_tenant_ceiling: 20
```

Left unset, `invitation_site_mail_budget` follows `mail_budget` (which also
sets the password-reset and magic-link mail budgets), and
`invitation_tenant_ceiling` is four times the site share. The window is
`mail_window`, one hour by default. Windows are fixed hours, not rolling, so
up to twice a budget can arrive around the turn of a window.

A refusal by either site budget is logged as a warning naming the site and
the budget (`mail:invitation:site` or `mail:invitation:tenants`), never the
address. A ceiling refusal that repeats can mean several sites are inviting
one address together. A site's first send let past a reached total is logged
at info level.

## What happens when someone registers

Registering creates an account but does not sign anyone in. The answer is the
same for every address, so the sign-up page can't be used to find out who has
an account here.

1. On `/register`, the person enters their email address and a password twice,
   and submits the form.
2. Whatever address they used, they are sent to `/sign-in` with "Check your
   email - we have sent instructions for what to do next."
3. **A new address** gets its account, a *Viewer* membership on the site it
   signed up on, and a confirmation email. The person signs in at `/sign-in` with their password (confirming first is not
   required to sign in), or waits for approval on a site that
   [holds sign-ups](#approving-registrations).
4. **An address that already has an account** gets no new account and no
   change to the existing one. Its owner is emailed "Someone tried to create a
   (site) account with your address", with links to sign in or reset their
   password. The mail is queued for that account, so it is not sent if the
   account is erased, or no longer holds the address, before it goes out.

A mistake in the form itself, such as a password shorter than 8 characters or
two passwords that don't match, is still shown on the page, the same way for
every address. If [human verification](human-verification.md) is on, the form
may ask for a check first.

None of this happens on a site that
[closed registration](#close-registration-on-a-site): there the sign-up is
refused, nothing is created and nobody is mailed.

## Approving registrations

While open registration is on (`:registration_enabled`, the default), anyone
can create an account with a password at `/register`. A site can make those
sign-ups wait for an administrator: the account is still created, but it gets
no access on the site until an admin approves it on the **Registrations** page.
Rejecting keeps the account and keeps it out, unless the site
[erases unconfirmed applicants it rejects](#erase-unconfirmed-applicants-you-reject).
A site that wants no sign-ups at all closes registration instead
([Close registration on a site](#close-registration-on-a-site)).

The site's admins are told when someone who has confirmed their address is
waiting ([Get told when someone is waiting](#get-told-when-someone-is-waiting)),
and the applicant is emailed your decision
([What the applicant is told](#what-the-applicant-is-told)).

The reasoning is in
[ADR 0024](decisions/0024-a-registration-awaiting-approval-is-a-membership-that-grants-nothing.md).

### Turn approval on

You need the admin tier on the site: a site admin, or a platform admin.

1. Open the console on the site's host, then **Registrations** under
   **Sign-in & access** in the sidebar (`/editor/registrations`).
2. Scroll to **Settings** at the foot of the page and tick
   **New registrations wait for an administrator's approval**.
3. Click **Save**. You see "Registration settings saved."

The next password sign-up on this site waits for approval. Approval is off by
default, set per site, and has no environment variable. Saving the setting is
recorded in the [security log](security-events.md) as *Site setting changed*
(`setting` `site_registration`).

This setting holds password sign-ups at `/register` on this site's host.
People who join through the site's own single sign-on have a switch of their own
([below](#hold-new-single-sign-on-accounts-too)). These are never queued:

- an accepted [invitation](#invite-someone-to-a-site), which an admin chose
  (accepting one approves a waiting registration instead:
  [Invitations and registrations](#invitations-and-registrations));
- a sign-in through the deployment's single sign-on (`OIDC_*`);
- an account that already exists (the single sign-on switch below can hold
  one that has no membership on the site), and the first admin created in
  `/setup`.

Turning approval off again approves nobody: everyone already waiting keeps
waiting until an admin decides. If the deployment has switched open
registration off, the page says "Open registration is switched off for this
deployment, so nobody can sign up and this setting has no effect. People join
through invitations."

### Hold new single sign-on accounts too

If the site has its own single sign-on provider
([Per-site providers](sso.md#per-site-providers)), the first sign-in through
it makes the person a *Viewer* on the site straight away by default, creating
their account if they had none. A second switch makes them wait for approval
like a password sign-up. It is independent of the first: either can be on
without the other.

You need the admin tier on the site: a site admin, or a platform admin.

1. Open **Registrations** (`/editor/registrations`).
2. Under **Settings**, tick **People who join through this site's single sign-on
   wait for approval too**.
3. Click **Save**. You see "Registration settings saved."

The switch can only be ticked once the site has its own provider switched
on (#2515). Without one it shows greyed out, with "This site has no single
sign-on of its own, so this switch does nothing." and a **Set up single
sign-on** link to `/editor/site-sso`. A switch stored as on stays on, and
shows ticked, while the provider is off: saving the other settings doesn't
clear it.

The next person who signs in through the site's provider and has no membership
here gets a session (and an account, if they had none), but no access on any site, and appears under
**Waiting for approval** on **Registrations**. The provider has already
verified their address, so they are approvable at once, and the site's
admins are told straight away
([Get told when someone is waiting](#get-told-when-someone-is-waiting)).
Approve or reject them as for any other registration. The security log
records *Registration awaiting approval* with `method` `site_sso`.

- **Existing accounts wait too, if they don't belong to this site.** The
  switch covers anyone the provider signs in who has no
  membership here. With it on, a person with an account from elsewhere waits;
  with it off, they become a *Viewer* here. Someone who already belongs to the
  site signs in as before, whatever the switch says. An account from before
  site memberships that is an editor on the default site, or has account-wide
  audiences, never waits.
- **Someone still waiting** who signs in through the provider again is
  signed in and is still waiting.
- **Someone invited to the site** is not held (#2450). An address with no
  account and a live invitation here gets the invited tier at its first
  sign-in through the provider, and the invitation is used up: the
  invitation is already an admin's decision to let them in.
- **Open registration off** (`:registration_enabled` false): the provider
  creates no accounts except for invited addresses, so this switch has
  nothing to act on.
- **Registration closed on this site**
  ([Close registration on a site](#close-registration-on-a-site)): the
  provider gives nobody a first membership here, so this switch has nothing
  to act on either.
- **The setting can't be read**: a sign-in through the provider by someone with
  no membership here is refused with "Single sign-on isn't available on this
  site right now. Sign in another way." and nothing is created. Members of
  the site, and invited addresses with no account, sign in without the setting
  being read.

Operators: turn this on only once every node runs the release that has it.
An older node ignores the switch and makes new single sign-on accounts
*Viewers* straight away.

### Close registration on a site

A site that wants no new sign-ups at all can close registration for itself,
without the operator rebuilding anything and without touching any other site.
Closing is stricter than approval: nobody is queued, because nobody gets as
far as an account.

You need the admin tier on the site: a site admin, or a platform admin.

1. Open the console on the site's host, then **Registrations** under
   **Sign-in & access** in the sidebar (`/editor/registrations`).
2. Scroll to **Settings** at the foot of the page and tick **Close
   registration on this site**.
3. Click **Save**. You see "Registration settings saved.", and a line under
   the switch: "Registration is closed, so the two approval switches below
   have nothing to act on."
4. Check it: open the site's `/sign-in` page signed out. The register form
   and the "Need an account?" link are gone, and `/register` sends you to
   `/sign-in` with "Registration is closed on this site."

It is off by default, set per site, and has no environment variable. Saving
it is recorded in the [security log](security-events.md) as *Site setting
changed* (`setting` `site_registration`). Untick it and save to open the site
again; the approval switches kept their values and apply again.

If you script it: a `KilnCMS.CMS.save_site_registration/2` call that leaves
`registration_closed` out keeps the stored value, so only a save that names
it opens a closed site
([Decide registrations from code](#decide-registrations-from-code)).

**What closing stops**, on this site only:

- **Password sign-ups.** A sign-up on the site's host is refused before
  anything is created: no account, no membership, no mail. An address that
  already has an account gets the same answer as one that has none, and its
  owner is not sent the "Someone tried to create an account" notice. Someone
  who still had the form open sees "registration is closed on this site" on
  it, and a sign-up posted without the page goes to `/sign-in` with
  "Registration is closed on this site."
- **A first membership through the site's own single sign-on.** The site's
  provider ([Per-site providers](sso.md#per-site-providers)) creates no
  account for an address it has not seen, and gives an existing account that
  has no membership or registration here none. Both are sent to `/sign-in`
  with "Registration is closed on this site, so its single sign-on admits
  only people who already belong to it. If you were invited, use the link in
  your invitation email." The provider has vouched for the address by then,
  and the sentence is the same whether or not the address has an account.
  The server log says: `the site has closed registration and the account
  does not belong to it`.
- **A first membership by paying.** A paid membership
  ([Paying is not a way in](#paying-is-not-a-way-in)) gives nobody their
  first access here: checkout is refused for an account that holds no tier
  on the site. An account that already has access here can still pay.
- **Going back on the waiting list.** An applicant the site's
  [expiry](#turn-away-unconfirmed-registrations-automatically) turned away
  can't use **Ask to be considered again** on **Your account**: they see
  "Registration is closed on that site, so nobody is being added to its
  waiting list." and the registration stays rejected.
- **Confirming an address that signed up here earlier**
  ([below](#accounts-that-signed-up-before-the-site-closed)).

**What it leaves alone:**

- **Invitations.** An invitation is your decision about one address, so it
  works on a closed site as on an invite-only deployment: by its link, and
  for an address with no account through the site's own single sign-on too.
  This is how you let someone in anyway
  ([Invite someone as a site admin](#invite-someone-as-a-site-admin)). An
  existing account you invited accepts with the link first: until it has a
  membership here, the site's provider turns it away like anyone else, and
  the message points it to the invitation email.
- **People who already belong.** Anyone with a membership here signs in as
  before, with a password, a link, a passkey or the site's provider. Someone
  whose registration here is waiting or was rejected also signs in through
  the provider as before, and is still waiting or rejected.
- **The queue.** Registrations already waiting stay under **Waiting for
  approval**, and you approve or reject them as usual. Closing decides nobody.
- **The deployment's own single sign-on** (`OIDC_*`). It signs in to the whole
  installation, not to this site, so it is not this site's to close. An
  account it creates has no membership here.
- **Confirmed accounts**, the first admin made in `/setup`, and every other
  site, the default site included.

### Accounts that signed up before the site closed

An account that signed up on this site and never confirmed its address is
still a registration in progress, so closing stops it from finishing. While
the site is closed, each of the ways such an account confirms itself
([Confirming an address](#confirming-an-address)) is refused:

- **The confirmation link.** After the token and the sign-up password check
  out, the person goes to `/sign-in` with "Registration is closed on the site
  this account signed up on, so its email address can't be confirmed. Ask an
  administrator of the site for an invitation." The link is not used up. A
  wrong password is still answered as on any site, so only the registrant
  learns the site is closed.
- **A magic link.** Same message. The link signs nobody in, and the account
  keeps its password.
- **A password reset.** Finishing the reset gets the same message, and the
  password is not changed.
- **A new confirmation email.** **Send a new confirmation email** on **Your
  account** sends nothing and says "Registration is closed on the site you
  signed up on, so your email address can't be confirmed. Ask an
  administrator of the site for an invitation." It does not count against
  the address's hourly budget.

A **confirmed** account is never affected: its resets and magic links work
as before.

Which site decides is the one the account signed up on, not the host the link
is opened on. A confirmation link works on any host of the installation, so
the host says nothing about where the person registered.

What counts as "signed up on" is a membership the account's own sign-up
wrote and no admin has let in since:

| The unconfirmed account | Refused while this site is closed |
|---|---|
| signed up on site A and is a *Viewer* there that no admin has touched | A |
| signed up on A and is waiting for approval there, or was rejected or turned away by the expiry | A |
| signed up on A, and an admin has since edited its tier, scopes or temporary tier there | none: the edit is that admin's decision about the person |
| holds only memberships an admin gave it | none |
| has no membership at all (for example, it signed up before sign-ups wrote one) | the default site |

So closing the default site also stops unconfirmed accounts that have no
membership anywhere from confirming, wherever they signed up.

**Known limits.** Closing does none of these to such an account:

- **It does not remove them or sign them out.** On a site that did not hold
  sign-ups for approval, the sign-up already made the account a *Viewer*, and
  signing in with a password does not need a confirmed address. The person
  can still sign in and read what a *Viewer* reads. To take that away, remove
  them on **Team**
  ([Remove someone and keep them out](#remove-someone-and-keep-them-out)).
  One who is waiting for approval stays waiting, with no access; reject them
  if you don't want them
  ([Approve or reject someone](#approve-or-reject-someone)).
- **It does not hide the prompts.** **Your account** still shows a waiting,
  unconfirmed applicant the **Send a new confirmation email** button and the
  reset link
  ([What an applicant can do while they wait](#what-an-applicant-can-do-while-they-wait)).
  Both answer with the closed message.
- **It does not decide them for good.** Open the site again and the same link confirms the
  account, if it has not expired.

To let one of them in while the site stays closed, invite their address.
Accepting the invitation sets a new password, confirms the account and
approves a registration waiting here
([Invitations and registrations](#invitations-and-registrations)).

### Closing a site and closing the deployment

| | **Close registration on this site** | `config :kiln_cms, :registration_enabled, false` |
|---|---|---|
| Who sets it | a site admin, on **Registrations** | the operator, at build time |
| Takes effect | on **Save** | after a rebuild and deploy |
| Covers | one site | every site |
| `/register` | redirects to `/sign-in` with a message | the route does not exist |
| The site's own single sign-on | no first membership for anyone uninvited | no new accounts for the uninvited; an existing account still joins the site |
| The deployment's single sign-on | unchanged | existing accounts and invited addresses only |
| Unconfirmed accounts from before | can't confirm | can confirm |
| Invitations | work | work |

The deployment's switch is the ceiling. With open registration off for the
deployment, nobody can sign up on any site and a site cannot open what the
operator closed; the page says "Open registration is switched off for this
deployment, so nobody can sign up and this setting has no effect. People join
through invitations." The site's switch then still does two things the
deployment's does not: it stops the site's provider giving an existing
account a first membership here, and it stops earlier unconfirmed sign-ups
from confirming.

### When the closed switch cannot be read

If the site's settings can't be read from the database, Kiln refuses rather
than guess the site is open:

- a sign-up is refused with "registration is unavailable for a moment — try
  again shortly", as for the approval switch ([When the setting cannot be read](#when-the-setting-cannot-be-read));
- a first sign-in through the site's provider by someone with no membership
  here gets "Single sign-on isn't available on this site right now. Sign in
  another way.";
- a confirmation by an unconfirmed account is refused, since the site it
  signed up on can't be known to be open. The link is not used
  up, so it works once the settings can be read again;
- checkout sends the member back to `/membership` with "We couldn't check
  your registration on this site just now. Please try again.";
- **Ask to be considered again** is refused, and the registration stays
  rejected.

**Send a new confirmation email** is the exception: it sends, and the
confirmation itself decides when the link is followed.

The sign-in page is the one place that does not: it hides the register form
only when the setting was read as closed, so during such a failure the form
shows and answers with the "unavailable" message.

Operators: have site admins close registration only once every node runs the
release that has the switch. An older node ignores it and keeps taking
sign-ups on the site, and rolling back to one reopens every closed site.

The reasoning is in
[ADR 0122](decisions/0122-a-site-that-closes-registration-also-refuses-to-finish-registrations-in-progress-and-the-site-signed-up-on-decides.md).

### What an applicant can do while they wait

The sign-up page looks and works as it always has, and does not say the
account is waiting. While their registration waits:

- **They can sign in.** **Your account** (`/account`) says "Waiting for
  approval on (site). Until an administrator there approves your
  registration, you can only read what's public on that site." A site's
  own address shows the registration on that site only. Registrations on every
  site are listed on a console address (`KILN_CONSOLE_HOST`), if there is one;
  without one, each is shown on its own site's address. A sign-up made on an
  open site before 1.18.0 may be waiting on the default site, and shows on the
  default site's address. A rejected registration reads "Your registration on (site)
  wasn't approved.", with no reason. One the site's
  [expiry](#turn-away-unconfirmed-registrations-automatically) turned away
  reads differently, and tells them how to be considered again
  ([When an applicant turned away confirms later](#when-an-applicant-turned-away-confirms-later)).
- **An applicant who hasn't confirmed their address is told to do that
  first.** An administrator can't approve them until they do
  ([Unconfirmed addresses cannot be approved](#unconfirmed-addresses-cannot-be-approved)),
  so under the waiting line **Your account** adds "Confirm your email address
  first: an administrator can't approve your registration until you do.",
  then a **Send a new confirmation email** button and a **Reset your password
  to confirm it.** link to the reset request page (`/reset`).
  - **Send a new confirmation email** mails a fresh link to the account's
    address and says "We've sent a new confirmation link to (address). It
    works for 3 days." The link asks for the password they signed up with, as
    the first one does. Links sent earlier keep working until they expire.
    An address gets at most 3 of these an hour
    ([Confirmation emails sent again](#confirmation-emails-sent-again)); past
    that the page says "You've asked for several emails in the last hour. Try
    again later." If the address was confirmed in the meantime, nothing is
    sent and the page says "Your email address is already confirmed." If the
    mail could not be sent, the page says "We couldn't send a new
    confirmation email. Try again later, or reset your password to confirm
    your address."; that attempt still counts against the hourly budget. If
    the registration was decided, or the account erased or held, since the
    page loaded, the button goes away and nothing is sent. The prompt and the
    button also show for a registration the site's expiry turned away, since
    confirming through the link puts it back in the queue; never for one an
    admin rejected. A reset offered beside it confirms the address without
    re-queueing that row; the applicant then asks from the same page.
  - **A password reset** is the way for someone who no longer knows the
    password they signed up with: every unconfirmed account signed up with a
    password, and finishing the reset confirms the address.

  Signing in with a magic link confirms the address too, but replaces their
  password ([Confirming an address](#confirming-an-address)). The button is
  only on `/account`, for a signed-in applicant whose registration is waiting;
  nobody can ask for a confirmation email for an address without signing in to
  its account.
- **They read only what an anonymous visitor reads**, on every surface: pages,
  JSON:API, GraphQL, MCP and media. No members-only content and no drafts,
  whatever audiences the waiting row holds.
- **They have no access on any other site either**, the default site
  included. An account that registered on site A and waits there is not a
  viewer anywhere, unless it is a member of another site too.
- **The console turns them away**, as it does any reader.
  `POST /api/auth/sign_in` succeeds and reports `"role": "none"`.
- **They cannot comment** where viewers may.
- **They cannot buy a paid membership on this site.** Checkout sends them back
  to `/account` with "Your registration on this site hasn't been approved, so
  you can't join yet." On a site that requires approval this applies to any
  account not let in there yet, not only applicants: paying is not a way past
  the queue ([Paying is not a way in](#paying-is-not-a-way-in)).
- **They are on no roster**: not in Team's member list, not offered as a
  mention, not counted in "who has this tier".

On `/editor/accounts/(id)`, their entry under **Sites** reads
**On this site:** *Pending approval* (or *Rejected*) rather than a tier.

### Approve or reject someone

You need the **standing** admin tier on the site whose registrations these
are, or to be a standing platform admin. An admin of another site is refused,
whichever host they ask from. A temporary admin role (on the site or the
platform) shows the queue, applicants' addresses included, but no **Approve**
or **Reject**: the page says "You can see who is waiting, but only a standing
admin of this site, or a standing platform admin, can approve or reject
them. A temporary admin role doesn't include deciding registrations." A
temporary admin also gets no registration notice. A standing
platform admin on a deployment whose console shares its address with the
sites (`KILN_CONSOLE_HOST` unset) sees the "Platform changes are off" notice
instead, and decides from the console host or through a site admin
membership. A decision outlasts the grant, so it is kept for
admins whose tier does too.

1. Open **Registrations** (`/editor/registrations`). The **Waiting** tab lists
   people who signed up here, oldest first, under
   **Waiting for approval (n)**: the address, the name if they gave one, and
   "Registered (date and time) UTC". With nobody waiting, you see "Nobody is
   waiting."
   Opening the page marks your registration notice for this site read.
2. To let someone in, click **Approve** on their row. You see "Approved
   (address). They can now read this site as a viewer. We'll email them."
   They leave the list and appear on Team, under **Readers**, as a *Viewer*, with
   the audiences a platform admin set on their account page while they waited,
   if any: approving grants those too. A row with such audiences says so
   under the address, for example "Approving also grants: member", and the
   confirmation reads "Approved (address). They can now read this site as a
   viewer, with these audiences: member. We'll email them." Any page they have open reconnects with the new access.
   They are emailed a sign-in link. Change their tier, custom role or
   audiences afterwards as for any member.
3. To turn someone away, click **Reject** and confirm "Reject (address)? The
   account is kept but gets no access to this site, and they can't register
   here again with this address. They'll be emailed that it wasn't
   approved." (For an applicant who hasn't confirmed their address, or whose
   account was erased, the last sentence is missing, because they get no
   email.) You see "Rejected (address)." and they move to the **Rejected**
   tab. If the site erases unconfirmed applicants it rejects, the dialog for
   an unconfirmed row says so instead
   ([Erase unconfirmed applicants you reject](#erase-unconfirmed-applicants-you-reject)).

A rejected account can still sign in, reads only what's public on every site,
and its account page says "Your registration on (site) wasn't approved." To
remove the account itself, a platform admin uses
[Removing an account](#removing-an-account), or the site
[erases unconfirmed applicants it rejects](#erase-unconfirmed-applicants-you-reject).

Approving gives exactly the *Viewer* tier on this site, plus any audiences
set on the registration while it waited, and nothing on other sites. Without
approval, a password sign-up is a *Viewer* on the site it signed up on, at
once, and nothing on other sites.

**Erased applicants.** If a platform admin erased an applicant's account
while it waited, its row shows an **Account erased** badge and has no
**Approve**: there is nobody left to let in. Reject it to clear it; no email
is sent.

### Erase unconfirmed applicants you reject

By default a rejected account is kept. On a site that gets waves of bot
sign-ups, that leaves a pile of accounts nobody ever proved they owned. A third
setting erases the account when you reject someone whose address was never
confirmed.

You need the admin tier on the site: a site admin, or a platform admin.

1. Open **Registrations** (`/editor/registrations`).
2. Under **Settings**, set **When you reject someone** to **Erase the account
   if the email address was never confirmed**. (The default is **Keep the
   account**.)
3. Click **Save**. You see "Registration settings saved."
4. Under **Email not confirmed yet**, click **Reject** on a row. The
   confirmation says what happens to that account (#2515):
   - "Reject (address)? The account is erased: its address was never
     confirmed and it's used for nothing besides this registration. Erasing
     can't be undone, and an erased address can register again."
   - "Reject (address)? The account is kept, since it's used for more than
     this registration, but gets no access to this site, and they can't
     register here again with this address."

   The page works this out for each row when it loads the list. It never
   says why an account is kept: the reason may be a membership or content on
   another site, which isn't yours to see.
5. Confirm. You see one of:
   - "Rejected (address) and erased the account." The row moves to the
     **Rejected** tab with an **Account erased** badge.
   - "Rejected (address). The account was kept, because it's more than this
     registration or it can't be erased right now." The rejection stands and
     the account is kept, as with **Keep the account**. You can see this
     after a dialog that said "erased": the check runs again when you
     confirm, and something may have changed since the list loaded (the
     applicant confirmed their address, for example).

A row the dialog said is kept is never erased, even if it has become
erasable by the time you confirm. Reload the page to see the current
answer.

No email goes out either way: an applicant who never confirmed their address
is never mailed. Rows under **Waiting for approval** have confirmed their
address, so their **Reject** dialog is the usual one and the account is kept.

**When an account is erased.** All of these must hold, checked when you
confirm; if any fails, the account is kept:

- the site's setting is **Erase the account if the email address was never
  confirmed**, and the dialog you confirmed said the account would be erased;
- you are a **standing** admin of the site, or a standing platform admin. A
  temporary admin can't reject at all
  ([Approve or reject someone](#approve-or-reject-someone));
- the address was never confirmed;
- this registration created the account (a password sign-up, or a new account
  from the site's own single sign-on), so it is not someone's existing account
  that applied;
- the account is nothing but this application: its account-wide role is
  *Viewer*, it holds no temporary role and no audiences (on the account, or
  set on this registration while it waited), it has no other
  membership on any site (waiting, rejected or active), and nothing points
  at it: no paid membership, API key (revoked ones included), content,
  version, comment, task, media item, release, invitation it sent, recorded
  consent, logged editing event, or notification it caused in someone else's
  inbox. A newsletter subscription linked to the account doesn't stop it:
  the erasure deletes it (#2991).

Erasing is the same [anonymization](#removing-an-account) a platform admin
runs, done in the rejection's own transaction: if the erasure fails, the
rejection is undone too, the row stays waiting, and you see an error. The security log records
*Registration rejected* with `outcome` `erased` and no target, or `outcome`
`kept` naming the applicant.

**Keeping is what makes a rejection stick.** A kept account still holds the
address, so the same address can't register on this site again. An erased
account frees it: whoever owns it can sign up again and wait in the queue
like anyone new. That is why a confirmed rejection is always kept, whatever
the setting: someone who proved the address is theirs and was turned away
should not be able to come straight back. An unconfirmed sign-up proves
nothing, so erasing it loses little, and clearing it means the address's real
owner is not locked out by a stranger's sign-up.

**If a confirmation races your click.** If the applicant confirms their
address, starts a paid membership, or is given a membership on another site
at the moment you reject, one of the two waits for the other. Either the
erasure goes first and the other write is refused, or the other write goes
first and the account is kept.

Operators: turn this on only once every node runs the release that has it.
An older node doesn't take the account lock that keeps those writes from
racing an erasure.

### Reject many registrations at once

A wave of bot sign-ups is cleared in one go rather than one click per row
(#2515). You need the **standing** admin tier on the site, or to be a
standing platform admin, as for a single rejection; a temporary admin sees no
checkboxes and no bulk controls.

**The rows you pick.**

1. Open **Registrations** (`/editor/registrations`), **Waiting** tab.
2. Tick the box at the start of each row to reject, under **Waiting for
   approval** or **Email not confirmed yet**. A bar shows "(n) selected".
3. Click **Reject selected** and confirm "Reject (n) selected registrations?
   Those who confirmed their address are emailed that they weren't approved."
   If the site [erases unconfirmed applicants](#erase-unconfirmed-applicants-you-reject),
   the dialog adds how many of the selected accounts are erased and how many
   kept, for example "1 account is erased and 2 kept. Erasing can't be
   undone.", or "No account is erased; every one is kept." Only the rows it
   counts as erased can be erased (#2515); the others are kept even if they
   have become erasable since the list loaded.

**Every unconfirmed row older than N days.**

1. Under **Email not confirmed yet**, enter the number of days in
   **Older than (days)** (1 to 365; 7 to start with). The field is shown
   only while that list has rows.
2. Click **Reject unconfirmed** and confirm. Only applicants who never
   confirmed their address and registered more than that many days ago are
   rejected. A confirmed applicant is never rejected this way, even one who
   confirms while the run is going: each row is checked again as it is
   rejected.

While it runs the bar says "Rejecting…". When it is done you see
"(n) rejected, (k) kept, (s) skipped." — rejected rows, of which `kept` kept
their account; when some were erased, "(n) rejected ((e) accounts erased, (k)
kept), (s) skipped." A row is skipped when someone decided it first, it
isn't waiting on this site, or (the older-than run) its applicant confirmed
meanwhile. A row whose erasure was refused or failed is skipped and stays waiting
("(r) couldn't be erased, so they're still waiting."). One run rejects at
most 100 rows, oldest first; with more left you also see "More are waiting:
at most 100 are rejected at a time." Run it again.

Each row is rejected as if you had clicked **Reject** on it: its own
transaction, its decision email when the address was confirmed, its erasure
when the site erases and the account qualifies, and its own *Registration
rejected* entry in the security log, with `bulk` `true`.

To have unconfirmed rows cleared every day without anyone clicking, set the
site's expiry ([Turn away unconfirmed registrations automatically](#turn-away-unconfirmed-registrations-automatically)).

What can go wrong:

- **"Enter a number of days from 1 to 365."** The days field was empty, not
  a whole number, or outside that range. Nothing was rejected.
- **"You don't have permission to decide registrations on this site."**
  Your tier on the site was lowered, or became a temporary one, after the
  page loaded. Nothing was rejected if it happened before the run started;
  if it happened part-way, the rows already rejected stay rejected and the
  rest are counted as skipped.
- **"The bulk rejection stopped before it finished. Rows already rejected
  stay rejected; the lists below are up to date."** The run crashed
  part-way. Each row is its own
  transaction, so nothing is half-rejected. Check the lists and run it
  again for what is left.

### Turn away unconfirmed registrations automatically

A wave of bot sign-ups leaves rows under **Email not confirmed yet** that
nobody will ever confirm. Instead of rejecting them by hand, a site can have
them rejected once a day after they have waited a number of days (#2515).
It is off until someone sets it.

You need the **standing** admin tier on the site, or to be a standing
platform admin. The rejections it makes run every day with nobody watching,
long after a temporary grant would have ended, so a temporary admin (on the
site or the platform) sees the field greyed out, with "Only a standing admin
of this site, or a standing platform admin, can change this. A temporary
admin role doesn't include it." A temporary admin can still save the other
settings; the stored number is kept.

1. Open **Registrations** (`/editor/registrations`).
2. Under **Settings**, enter a number of days in **Turn away unconfirmed
   registrations after (days)**, from 1 to 365. Leave it blank (it shows
   *Never*) to keep it off.
3. Click **Save**. You see "Registration settings saved." Under the page's
   heading, a new line reads, for 14 days, "Registrations whose email address
   is still unconfirmed after 14 days are turned away automatically. Their
   accounts are kept."

To turn it off again, clear the field and click **Save**. Rows it has
already rejected stay rejected. Like the other settings on this page, saving
it is recorded in the security log as *Site setting changed* (`setting`
`site_registration`).

**What the daily run does.** Once a day (04:20 UTC unless your host changed
it), it rejects every row on this site whose applicant has not confirmed
their address and registered more than that many days ago, oldest first:

- **Rows already waiting count too.** Turning it on rejects everyone already
  waiting longer than the number of days, at the next run.
- **The account is always kept**, whatever **When you reject someone** says.
  An erasure can't be undone, so it needs a standing admin who saw it
  announced in a dialog
  ([Erase unconfirmed applicants you reject](#erase-unconfirmed-applicants-you-reject)),
  and here there is none. Reject the row yourself if you want the account
  erased.
- **Nobody is emailed.** An applicant who never confirmed their address is
  never mailed, and the admins get no notice of the run.
- **Confirmed applicants are never touched.** **Waiting for approval** is
  left alone, and an applicant who confirms while the run is going is
  skipped: each row is checked again, under a lock, as it is rejected.
- **The row moves to the Rejected tab**, with a **Turned away
  automatically** badge. As with any kept rejection, the address can't
  register on this site again; the badge tells it from a rejection one of
  you made.
- **Confirming later puts it back in the queue.** The expiry turned the
  person away for not confirming in time, not on anyone's judgement, so once
  they confirm, the row goes back to **Waiting for approval** and you are
  told as for any newly confirmed applicant
  ([Get told when someone is waiting](#get-told-when-someone-is-waiting)).
  See [When an applicant turned away confirms later](#when-an-applicant-turned-away-confirms-later).
- **Each row is logged.** The security log gets one *Registration rejected*
  per row, with no person (the system rejected it), the applicant as the
  target, `outcome` `kept` and `expired` `true`.
- **At most 1,000 rows per site per run.** A larger wave clears over the
  next few days.

Since the job runs once a day, a row can wait up to a day longer than the
number you set.

### When an applicant turned away confirms later

A row the expiry rejected goes back to waiting in one of two ways. Neither
touches a row one of you rejected: only an admin approving it undoes that
([Undo a rejection](#undo-a-rejection)).

- **They confirm through the confirmation link.** The row goes back to
  **Waiting for approval** at once, and the site's standing admins get the
  usual notice and email. That link asks for the password they signed up
  with, so it shows the person confirming is the one who registered.
- **They confirm some other way and then ask.** A password reset, a magic
  link, a single sign-on sign-in or accepting an invitation with a password
  also confirms the address, but whoever holds the mailbox may not be the
  person who registered, so the row stays rejected. Their **Your account**
  page (`/account`) then reads "Your registration on (site) expired before
  your address was confirmed." with an **Ask to be considered again**
  button. Clicking it shows "You're back on the waiting list. An
  administrator will decide your registration.", and the admins are told as
  above. If the row can't go back (an admin approved it in the meantime,
  for one), they see "That registration can't go back on the waiting list."
  instead.

An applicant who is still unconfirmed reads "Your registration on (site)
expired because your email address wasn't confirmed. Confirm it to be
considered again.", with the **Send a new confirmation email** button
([What an applicant can do while they wait](#what-an-applicant-can-do-while-they-wait)).

Accepting an invitation to the site lets the person in over an expiry,
whenever the invitation was sent, since the expiry decided nothing about
them ([Invitations and registrations](#invitations-and-registrations)).

Each re-queue is logged as *Registration awaiting approval* with `requeued`
`true`: with no person after the link, or the applicant when they asked.
Asking also logs *Registration waiting: address confirmed*, as a
confirmation does.

For developers: the row's `expired_at` (private, on no API) is what marks
it. `Accounts.requeue_expired_registration/2` admits only the
`:registration_expiry` system actor (`Registrations.requeue_expired/1`, run
after the link confirms) and the applicant on their own row
(`Registrations.requeue_own/3`, behind the button); a platform admin is
refused. A refusal carries `RegistrationRefused` reason `:not_expired` (not
rejected by the expiry), `:unconfirmed` or `:erased`.

What can go wrong:

- **The field is greyed out**, with the standing-admin note above. You hold
  the admin tier only by a temporary grant. Ask a standing admin of the site
  or a standing platform admin.
- **"The expiry job is turned off on this server, so nobody is turned away
  automatically until your host turns it back on."** The operator has set
  `KILN_REGISTRATION_EXPIRY_CRON` to `false`
  ([environment variables](environment-variables.md)). The setting is kept,
  but nothing is rejected, and the line under the heading is not shown.
- **A number outside 1 to 365.** The browser won't send it. If one reaches
  the server anyway, the save is refused with an error and the stored number
  is kept.
- **Old unconfirmed rows are still there the day after.** Check that the
  job is on (the warning above), and that the row registered more than the
  number of days before the last run. If the server log says
  "registration expiry: org_id=(site) rejected none of the oldest 100
  waiting rows; the rows behind them are not reached", the oldest rows keep
  failing and block the rest: reject them by hand, or with
  [Reject many registrations at once](#reject-many-registrations-at-once).

Operators: the job is scheduled by default and does nothing on a site with
no number set. A node on an older release neither runs it nor shows the
field.

### Get told when someone is waiting

You hear about a registration once the applicant has confirmed their address,
because that is when it can be approved. Registering alone tells nobody.

1. The applicant confirms their address: by the confirmation link, by
   resetting their password, by signing in with a magic link or through the
   deployment's single sign-on, or by accepting an invitation with a password
   ([Confirming an address](#confirming-an-address)).
   A new account from the site's own single sign-on arrives confirmed, so on
   a site that [holds those](#hold-new-single-sign-on-accounts-too) the
   admins are told as soon as it is created.
2. Every site where they are waiting tells its admins. (Accepting an
   invitation approves the registration on the invitation's own site, so
   that site has nothing to be told.) Each admin gets a
   notice in the bell (and at `/editor/inbox`), "Registrations waiting for
   approval", titled with the site's name. Clicking it opens
   **Registrations**.
3. Each admin who gets a new notice is also emailed "Registrations are
   waiting for approval on (site)", with a **Review registrations** link to
   the queue on the site's own host and a link to switch these emails off.
4. Open **Registrations**. Your notice for this site is marked read.

**One notice per site, not per applicant.** While your notice is unread,
more applicants on that site add no notice and no email: a wave of fifty
sign-ups is one notice and one email. Once you have opened the queue, the
next applicant is news again and you get a fresh notice and email. Each
admin's notice is their own, so opening the queue reads only yours.

**No names.** Neither the notice nor the email names the applicant or gives
their address. The queue shows those, to the people allowed to see them.

**Who is told.** A standing platform admin, and anyone whose active
membership on the site has the standing admin tier. A temporary admin grant,
on the platform or on the site's membership, is not told, because it can't
decide registrations, and nor is an erased account. The page says this under
its heading: "Standing admins of this site get a notice and an email when
someone who confirmed their address is waiting. Opening this page marks yours
read."

**The bell opens the right site.** The notice's link goes to the queue on
the site's own console host, like the email's, so an admin who reads the bell
on another site's console lands on the right **Registrations** page (#2515).
That is a full page load. When you are already on that site's console, the
bell and the inbox open the queue in place, like any other notice.
Notices written before this release keep their old link, to the current
host.

**A security alert too, for webhooks.** Each confirmation, and each new
account the site's own single sign-on queues, also raises the
site's `registration_pending` [security alert](security-alerts.md), which is
sent only to webhook endpoints that tick `security.registration_pending`: you
already have the notice and the email, so the alert adds neither.

**Turn the email off.** Open **Your settings** (`/editor/settings`), and under
**Email notifications** untick **New registrations — email me when someone is
waiting for approval on a site I administer**, then click
**Save preferences**. This mutes the email only: the bell notice still
appears, so you still see the queue is waiting next time you open the
console. The switch is one for your whole account, across every site you
administer, and it shows only if you would be told on at least one site (a
temporary admin grant does not count). Under it: "Applies to every site you
administer. The notice in the bell still appears."

### What the applicant is told

The applicant is emailed after your decision is saved, through the site's
own mail relay if it has one:

- **Approved**: "Your registration on (site) was approved", with a
  **Sign in** link on the site's host. Also sent when you approve someone
  from the **Rejected** tab.
- **Rejected**: subject "About your registration on (site)", body "Your
  registration on (site) wasn't approved." There is no reason, no link and
  no name of who decided, and there is no way to add one.

No email goes to a rejected applicant who never confirmed their address,
since the address may belong to someone else, or to an erased account.

If the email can't be queued, the decision still stands; the failure is
logged. `/account` also shows the outcome on the applicant's next visit.

### Unconfirmed addresses cannot be approved

Below the waiting list, **Email not confirmed yet (n)** lists people who
haven't confirmed their address. Each row has **Reject** and no **Approve**:
"These can't be approved until they confirm their address, since anyone can
sign up with an address they don't own. You can reject them now."

Approving an address nobody has proved they own would give the site to
whoever typed it. Once the person confirms, they move up to
**Waiting for approval** the next time the page loads. The applicant's own
**Your account** page tells them how: send themselves a new confirmation
email, or reset their password
([What an applicant can do while they wait](#what-an-applicant-can-do-while-they-wait)).
The two lists are paged
separately, so a wave of unconfirmed sign-ups never pushes the people you can
approve off the first page. Rejecting does not wait
for confirmation, so a wave of bot sign-ups can be cleared straight away.

### Undo a rejection

A rejection is not final.

1. On **Registrations**, click the **Rejected** tab
   (`/editor/registrations?status=rejected`). Each row adds
   "Rejected (date and time) UTC".
2. Click **Approve** on the row. It is offered only for a confirmed address
   whose account hasn't been erased. You see "Approved (address). They can now
   read this site as a viewer. We'll email them." The approval email goes out
   as for any other approval.

A rejected registration cannot be put back to waiting or rejected again
from here; the **Rejected** tab only offers **Approve**. The one way back to
waiting is the applicant's, for a row marked **Turned away automatically**
([When an applicant turned away confirms later](#when-an-applicant-turned-away-confirms-later)).

### Long queues

**Waiting for approval**, **Email not confirmed yet** and **Rejected** each
show 50 registrations at a time, oldest first, with their own **Load more**
for the next 50. The counts in the two waiting headings are the whole queue,
up to 100: from there they read "100+". Approving or rejecting removes only
that row, so the rest of what you have loaded stays where it was.

**Team** (`/editor/team`, platform admins) shows a link above the member list
while anyone is waiting: "1 registration is waiting for approval",
"(n) registrations are waiting for approval", or "100 or more registrations
are waiting for approval" once it reaches 100 (it stops counting there).

### Invitations and registrations

An invitation is never queued. Accepting one gives the invited tier on the
site, even on a site that requires approval. An invitation is an admin's
decision to let the person in, so it also decides a registration the person
has on the same site:

- **Accepting an invitation over a waiting registration approves it** with
  the invited tier and custom role, whether the invitee accepts with one
  click (a confirmed account) or by choosing a password (an unconfirmed one,
  which accepting confirms). The row leaves **Waiting for approval**, and the
  invitee gets no decision email: they just accepted.
- **Accepting over a rejected registration approves it only if the
  invitation is newer than the rejection**: sent, or last resent, after the
  registration was rejected. An older invitation was sent before an admin
  turned the person away, so it does not overrule that. The invitation page
  then says "This invitation is no longer valid", the registration stays
  rejected, and nothing about the account changes. To let them in after all,
  **Resend** the invitation (a resend counts as newer) or approve them from
  the **Rejected** tab. A rejection by the site's
  [expiry](#turn-away-unconfirmed-registrations-automatically) is the
  exception: no admin decided it, so any invitation, older or newer,
  approves the registration.
- **Add or invite** on Team, for an address with a confirmed account and a
  registration here, approves the registration at once with the tier you
  picked. A rejected one is approved too, whenever it was rejected, because
  adding is a decision you make now; the message says the rejection was
  overridden. An address whose account is unconfirmed is invited instead,
  and accepting decides the registration as above. An erased account's
  address no longer matches it, so it is simply invited.

**Inviting an address rejected here warns you** (#2515). In **Invite
someone** on Registrations and in **Add or invite** on Team, typing an
address whose registration on this site was rejected shows "This address's
registration here was rejected. If they accept the invitation, they join
anyway." (on Team: "Adding them, or their accepting an invitation, lets them
in anyway."). After you send it, the message that confirms it was sent
repeats the warning. Its row under
**Pending invitations** carries a **Rejected here** badge, and **Resend**
asks first, with the same warning. Resending any other invitation asks too:
"Send the invitation to (address) again? The old link stops working." You
see the warning only if you may see the site's **Rejected** list.

Each of these records *Registration approved* in the security log, with
`via` `invitation` (an accepted invitation; no person, since the system
honors it) or `added` (Add or invite; the person is the platform admin).
Neither writes a separate *Role granted*.

### Which site a sign-up belongs to

A password sign-up belongs to the site it was made on, and only that site's
setting decides whether it waits:

| Site signed up on requires approval | The person is |
|---|---|
| no | a *Viewer* on that site at once, listed under **Readers** on its **Team** page |
| yes | waiting on that site, in its admins' queue |

Either way they hold nothing on any other site, the default site included. The
default site's setting does not cover the others: **turn approval on for each
site that wants it.** The site's security log records *Signed up on this site*
or *Registration awaiting approval*.

An address has one account for the whole deployment, so someone who signed up
on site B can't register again on the default site. If the default site
requires approval they can't apply there with that account: an admin
[invites them](#invite-someone-to-a-site) instead.

Two kinds of account still have no membership. One made by the deployment's
own single sign-on (`OIDC_*`) signs in to the whole installation, not to a
site. One from before the release that made this change keeps what it had. Both
are viewers on the default site until something gives them a membership.
Registrations already waiting on the default site when you upgraded stay there
until an admin decides them.

`/account` lists every site where the account waits or was rejected, on any
host. The reasoning is in
[ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md).

### Paying is not a way in

A paid membership grants its audiences through a membership on the site, and
buying one used to create a *Viewer* membership on a site where the buyer had
none. On a site that requires approval that would let anyone pay past the
queue, so there:

- checkout is refused for an account that has not been let in: one with a
  waiting or rejected registration here, or with no access here at all. It
  sees "Your registration on this site hasn't been approved, so you can't join
  yet.";
- "let in" means any access on the site: a membership an admin approved or
  made, one a sign-up got while approval was off, or, on the default site, the
  viewer access an account with no membership has there. Turning approval on
  does not stop existing readers paying;
- a paid membership reached another way (an admin's comp, one that predates
  the setting) creates no membership for such an account. Once an admin
  approves or adds it, the next billing update puts its audiences on that
  membership.

A site that [closed registration](#close-registration-on-a-site) is treated
the same way, whatever its approval switch says: only an account that already
has access there can pay, and a paid membership reached another way creates
no membership for anyone else. Checkout for an account with no access there
is refused; it goes back to `/membership` with "Couldn't reach the payment
provider. Please try again.", and nobody is charged.

On a site that neither requires approval nor is closed, nothing changes: an account waiting
on another site can pay here, and becomes a viewer member of this site only.
One with a waiting or rejected registration on this very site can't pay here
even then, until an admin approves it.

### When the setting cannot be read

If the setting of the site signed up on cannot be read from the database, the
sign-up is refused rather than let in unreviewed, even
on a site with approval off, since it can't be known to be off. The person sees
"registration is unavailable for a moment — try again shortly" on the form, and
nothing is created, so trying again is safe.

### Errors you can hit

On **Registrations**:

- **"That registration has already been decided."** Another admin, or another
  tab of yours, decided it first. The list reloads with the current state.
- **"That person hasn't confirmed their email address yet, so it can't be
  approved."** The address was unconfirmed when you clicked. Reject it, or
  wait for them to confirm.
- **"That account was erased, so it can't be approved."** The account was
  erased after the page loaded. Reject it to clear it.
- **"You don't have permission to decide registrations on this site."** You
  are not a standing admin of this site, for example because your tier was
  lowered, or became a temporary one, since the page loaded.
- **An error saying the tier "can only be granted by a standing admin".** Your
  platform admin role is temporary and the page was loaded before it was. You
  can see the queue but not decide it. Ask a standing platform admin or a
  site admin.
- **"The account couldn't be erased, so nothing was changed and the
  registration is still waiting. Try again, or set When you reject someone to
  Keep the account."** The erasure was refused at the last check, or one of
  its steps failed, and the rejection was undone with it. It shouldn't happen;
  if it repeats, keep the account. A failed step is in the server log, not on
  this page: ask the operator to look for `account erasure failed at step`
  ([When an erasure fails](data-flows.md#when-an-erasure-fails)).
- **"You don't have permission to change this site's registration."** On
  **Save**: you are not an admin of this site.

On the public site, a visitor to a site that closed registration can hit
"Registration is closed on this site." (on `/register`), or, through its
single sign-on, "Registration is closed on this site, so its single sign-on
admits only people who already belong to it. If you were invited, use the
link in your invitation email." An applicant who
signed up before it closed can hit "Registration is closed on the site this account
signed up on, so its email address can't be confirmed. Ask an administrator
of the site for an invitation.", and on **Your account** "That registration
can't go back on the waiting list."
([Close registration on a site](#close-registration-on-a-site)). The
applicant can hit "registration is unavailable for a
moment — try again shortly" (above), and at checkout "Your registration on
this site hasn't been approved, so you can't join yet." If the site's
registration settings can't be read at checkout, the applicant goes back to
`/membership` with "We couldn't check your registration on this site just
now. Please try again." Nothing is created and nobody is charged. A first sign-in
through the site's own single sign-on can hit "Single sign-on isn't available
on this site right now. Sign in another way." when the setting can't be read
([Hold new single sign-on accounts too](#hold-new-single-sign-on-accounts-too)).

### Decide registrations from code

The page calls the `OrgMembership` actions through the `Accounts` code
interface, as the signed-in admin, so the same policies apply from a release
shell (`bin/kiln_cms remote`):

```elixir
alias KilnCMS.Accounts
alias KilnCMS.Accounts.Registrations

admin = Accounts.get_user_by_email!("you@example.com", authorize?: false)
site = Accounts.default_org_id()

# Turn approval on for the site. The other approval switches go back to
# their defaults if you leave them out (see `save_site_registration/2`
# below); `registration_closed` and the expiry stay as stored.
{:ok, _row} = KilnCMS.CMS.save_site_registration(%{approval_required: true}, actor: admin, tenant: site)

# The first page of the queue: 50 rows, oldest first.
{:ok, %{entries: entries, more?: more?}} = Registrations.page(site, actor: admin)
#=> entries: [%{membership: %OrgMembership{status: :pending}, email: "new@example.com",
#              name: nil, confirmed?: true, erased?: false, erases?: false, expired?: false,
#              registered_at: ~U[...]}, ...]

[entry | _] = entries
Accounts.approve_registration(entry.membership, %{}, actor: admin)
#=> {:ok, %KilnCMS.Accounts.OrgMembership{status: :active, role: :viewer, decided_at: ~U[...]}}
```

- `Registrations.page/2` takes `:status` (`:pending`, the default, or
  `:rejected`), `:confirmed` (`true` or `false` for only confirmed or only
  unconfirmed applicants; both when omitted), `:limit` (default 50),
  `:after` (the last entry of the previous page) and `predict_erasure: true`,
  which sets each entry's `erases?` to whether rejecting it would erase the
  account now (`false` without the option). An entry's `expired?` is true for
  a registration the site's expiry rejected.
  `Registrations.queue/2` returns the first page as a list,
  and `Registrations.pending_count/2` counts waiting rows up to 100 (it takes `:confirmed` too). A caller
  who is not an admin of the site gets `{:error, %Ash.Error.Forbidden{}}`
  from `page/2`, never an empty queue.
- `Accounts.reject_registration/3` takes the same arguments as
  `approve_registration/3`, plus `erase` (boolean, default `false`): ask to
  erase the account too
  ([Erase unconfirmed applicants you reject](#erase-unconfirmed-applicants-you-reject)).
  It is only a request; the site's setting, a standing admin actor and
  `KilnCMS.Accounts.Registrations.Erasure.check/1` decide. The returned
  membership says what happened in its metadata:

  ```elixir
  {:ok, row} = Accounts.reject_registration(entry.membership, %{erase: true}, actor: admin)
  row.status                              #=> :rejected
  row.__metadata__[:registration_outcome] #=> :erased (or :kept)
  ```

  A failed erasure returns its error and nothing is rejected: a
  `KilnCMS.Accounts.Errors.ErasureFailed` names the step
  ([When an erasure fails](data-flows.md#when-an-erasure-fails)).
  `Registrations.erasure_refused?/1` is true for it and for the erasure
  guard's refusal.
- A refused decision is `{:error, %Ash.Error.Invalid{}}` carrying a
  `KilnCMS.Accounts.Errors.RegistrationRefused`. `RegistrationRefused.reason/1`
  returns `:not_pending` (already decided), `:unconfirmed` or `:erased`
  (approving an erased account), `:rejected_after_invitation` and
  `:invitation_mismatch` from `approve_registration_by_invitation` (below),
  and `:confirmed` from a bulk run's unconfirmed-only rejection when the
  applicant confirmed after the run picked the row (counted as skipped, not
  returned), and `:not_expired`, `:unconfirmed` or `:erased` from
  `requeue_expired_registration` ([a re-queue](#when-an-applicant-turned-away-confirms-later)). The same error
  carries `:settings_unavailable` on a refused sign-up and `:not_approved` on
  a refused paid-membership start. On a site that
  [closed registration](#close-registration-on-a-site) it carries `:closed`:
  on `:register_with_password` (field `email`), and for an unconfirmed
  account that signed up there on `:confirm_new_user` (field `confirm`),
  `:reset_password_with_token` (field `password`) and a magic-link sign-in.
  Those three carry `:settings_unavailable` instead when the site's settings
  could not be read. A paid-membership start by an account with no access
  on a closed site carries `:closed` too (field `user_id`), and so does
  `requeue_expired_registration` for a row on a closed site
  (`:settings_unavailable` when its setting can't be read).
  `KilnCMS.Accounts.ConfirmationResend.request/2` returns `{:error, :closed}`
  and mails nothing for an account whose sign-up site is closed. `reason/1` finds it inside the
  `AshAuthentication.Errors.AuthenticationFailed` a strategy returns.
- `save_site_registration/2` also takes `registration_closed` (boolean,
  default `false`;
  [Close registration on a site](#close-registration-on-a-site)),
  `approval_for_site_sso`, the
  [single sign-on switch](#hold-new-single-sign-on-accounts-too),
  `rejected_accounts` (`:keep`, the default, or `:erase_unconfirmed`) and
  `expire_unconfirmed_after_days` (1 to 365, or `nil`, the default, for never;
  [the expiry](#turn-away-unconfirmed-registrations-automatically)).
  Leave `approval_required`, `approval_for_site_sso` or `rejected_accounts`
  out and it goes back to its default. `registration_closed` and the expiry
  stay as they were unless you name them, so a call that leaves
  `registration_closed` out never opens a closed site; if the stored value
  cannot be read, such a save is refused. To change one setting and keep
  the rest, read the row with
  `KilnCMS.CMS.list_site_registration/1` and call
  `KilnCMS.CMS.update_site_registration/3` on it:

  ```elixir
  # Close the site and keep its other switches.
  case KilnCMS.CMS.list_site_registration(actor: admin, tenant: site) do
    {:ok, [row]} ->
      KilnCMS.CMS.update_site_registration(row, %{registration_closed: true}, actor: admin, tenant: site)

    # No row yet, so every other switch is at its default anyway.
    {:ok, []} ->
      KilnCMS.CMS.save_site_registration(%{registration_closed: true}, actor: admin, tenant: site)
  end
  ```

  The page sends the switch's current state on every **Save**, so saving
  another setting there never opens a closed site. A temporary admin can't
  change the expiry with either call ("can only be changed by a standing admin — a
  temporary admin cannot turn registrations away automatically"), and with
  `save_site_registration/2` must pass the stored number to change anything
  else.
  `KilnCMS.Accounts.RegistrationPolicy.settings/1` reads all five as
  the system, `{:ok, %{registration_closed: boolean, approval_required:
  boolean, approval_for_site_sso: boolean, rejected_accounts: :keep |
  :erase_unconfirmed, expire_unconfirmed_after_days: pos_integer | nil}}`
  (`false`, `false`, `false`, `:keep` and `nil` for a site with no row) or
  `{:error, :unavailable}`. Rejecting
  reads it too, and there an unreadable row means keep.
  `RegistrationPolicy.closed/1` answers the first alone: `{:ok, true}` for a
  closed site, `{:ok, false}` for an open one or one with no row, `{:error,
  :unavailable}` otherwise. A caller that refuses on `true` must refuse on
  the error too.
  `KilnCMS.Accounts.Changes.RefuseClosedConfirmation.verdict/1` takes an
  unconfirmed account's id and returns `:open`, `:closed` or
  `:settings_unavailable`: whether a site it signed up on is closed. A
  site counts when the account holds a membership there that is
  `self_registered`, or one with `created_account` whose `status` is not
  `:active`. An account with memberships and no such row is `:open`; one
  with no memberships at all gets the default site's answer.
- A write that would attach something to an erased account (a membership, a
  paid membership `:start` or `:comp`, an API key, or one of the five
  updates that confirm an account: `:confirm_new_user`,
  `:reset_password_with_token`, `:accept_invitation_with_password`,
  `:take_over_by_magic_link` and `:take_over_by_sso`) is refused with
  `KilnCMS.Accounts.Errors.AccountErased`, "belongs to an account that was
  erased". Each takes the account's row first
  (`KilnCMS.Accounts.AccountLock`), so it can't land on an account erased
  while it waited.
- `Accounts.queue_registration/2` is system-only: it is the sign-up's own
  write, and every person, a platform admin included, is refused it. Its
  `method` argument (`:password`, the default, or `:site_sso`) is recorded on
  the `registration_queued` event, and `new_account?` (default `false`) is
  stored on the row as `created_account`: whether this registration created
  the account. Rows written before the column existed read `false`.
- `Accounts.register_member/2` is the same write on a site that needs no
  approval, and is system-only too. It takes `organization_id`, `user_id`,
  `method` (`:password` or `:site_sso`, required) and `new_account?`, creates
  an `:active` `:viewer` row with no audiences, and records `member_registered`.
- `Accounts.keep_removed_membership/2` (`:keep_removed`), system-only, writes
  the rejected row a last removal can leave
  ([Remove someone and keep them out](#remove-someone-and-keep-them-out)).
- `Accounts.approve_registration_by_invitation/3` is how an invitation
  decides a registration ([Invitations and registrations](#invitations-and-registrations)).
  It takes `role` (default `:viewer`), `role_id` (a custom role of the row's
  own site) and `invitation_id`, the invitation being honoured. When the
  invitation was sent, and whether it was one at all, come from that
  invitation, never from the caller (#2515; the `invited_at` and `via`
  arguments are gone): it must invite the row's own applicant (address
  compared case-insensitively) to the row's site at the `role` and `role_id`
  given, or the call is refused with `RegistrationRefused` reason
  `:invitation_mismatch`. Without an `invitation_id` it is a platform admin's
  direct add (`via` `added`), which only a person may make; the
  `:invitations` system actor must name the invitation. It refuses as
  `approve_registration` does, and refuses a rejected row whose `decided_at`
  is not earlier than when the invitation was last sent. It admits the
  `:invitations` system actor (an accepted invitation) and a standing
  platform admin (Add or invite), nobody else. It sends no decision email.
- `Registrations.bulk_reject(site, mode, actor: admin)` rejects many rows
  ([Reject many registrations at once](#reject-many-registrations-at-once)):
  `mode` is `{:ids, membership_ids}` or `{:unconfirmed_older_than, days}`
  (1 to 365; any other mode raises `ArgumentError`). Options: `:context`,
  `erase?: true` to ask for the erasure of unconfirmed accounts, and
  `:erase_ids`, a list of membership ids: when given, only those rows may be
  erased, whatever `erase?` allows. It
  returns `{:ok, %{rejected: n, erased: e, kept:
  k, skipped: s, erasure_refused: r, more?: boolean}}`, or `{:error,
  %Ash.Error.Forbidden{}}` with nothing rejected for anyone but a standing
  admin of the site. `erasure_refused` counts the rows left waiting because
  the erasure was refused or one of its steps failed; they are in `skipped`
  too. `Registrations.bulk_cap/0` (100) rows at most per call.
  Each row's rejection is authorized again; a policy refusal part-way stops
  the run and returns `{:ok, result}` with the rows not reached counted in
  `skipped` (an error only when nothing was rejected yet):

  ```elixir
  Registrations.bulk_reject(site, {:unconfirmed_older_than, 30}, actor: admin)
  #=> {:ok, %{rejected: 12, erased: 0, kept: 12, skipped: 1, erasure_refused: 0, more?: false}}
  ```
- A decision from code mails the applicant exactly as the page does
  ([What the applicant is told](#what-the-applicant-is-told)), after the
  commit.
- The admin notice is written by `KilnCMS.Notifications.Registrations`, when
  any `User` update confirms an account that was unconfirmed. Code that queues
  an account that is already confirmed tells the site's admins itself with
  `KilnCMS.Notifications.Registrations.announce_org(org_id)` after its
  commit. `recipients/1` returns who that notifies. The notice is the
  `:registration_pending` notification event, with `content_type`
  `"registration_queue"` and `content_id` the site's id.

## Confirming an address

Anyone can register an account for any address, and the account stays
unconfirmed until someone proves they read that address's mail. Each way of
proving it treats the account differently, because each proves something
different (#2594):

- **The confirmation link** asks for the password chosen at sign-up as well:
  "Confirm your email address. Enter the password you chose when you signed
  up." Whoever both reads the mail and chose the password is the account's own
  registrant, so confirming keeps everything on the account: its password, its
  two-step verification, passkeys and API keys. A wrong password returns to the
  same page with "That isn't the password this account was signed up with. Try
  again, or reset the password instead.", and the link still works. Under the
  form, "Didn't sign up, or don't remember the password? Reset the password
  instead." links to the reset page.
- **A password reset** finished on an unconfirmed account confirms it and takes
  it over: the new password replaces the old one, every session is signed out,
  and every other credential on the account is removed
  ([What taking over an account removes](#what-taking-over-an-account-removes)).
  A reset on a **confirmed** account changes the password and signs out every
  session, and keeps two-step verification, passkeys and API keys, so a reset
  is never a way around a second factor.
- **A magic-link sign-in** to an unconfirmed account confirms it and takes it
  over the same way, and replaces the password with a random one nobody knows.
  The link proves the mailbox, not the password, so the password goes with
  everything else. The display name is cleared too. To sign in with a password
  afterwards, the owner resets it. A genuine registrant who signs in by magic
  link before confirming therefore loses the password they chose; the
  confirmation link is the way to confirm and keep it. A magic link to a
  **confirmed** account signs in and changes nothing.
- **A single sign-on sign-in** through the deployment's provider (`OIDC_*`)
  takes an unconfirmed account over as a magic link does: the provider vouches
  for the address, not for whoever registered it. A site's own provider
  refuses the account instead
  ([Per-site providers](sso.md#per-site-providers)).
- **Accepting an invitation** with a password over an unconfirmed account
  takes it over as well ([Invite someone to a site](#invite-someone-to-a-site)).

Every takeover is recorded in the security log, with `via` saying which of
these it was ([The security log](security-events.md)).

The first three are refused while a site the account signed up on has
[closed registration](#accounts-that-signed-up-before-the-site-closed). The
deployment's single sign-on and an invitation still confirm it.

### Confirmation emails sent again

The confirmation email goes out once, when the account is registered, and its
link lasts 3 days. A signed-in applicant whose registration is waiting, or was
turned away by the site's
[expiry](#turn-away-unconfirmed-registrations-automatically), can ask for
another from **Your account**
([What an applicant can do while they wait](#what-an-applicant-can-do-while-they-wait)).
The new mail is the same as the first, branded for the site the page was
opened on, and ends "If you didn't create this account, you can ignore this
email." Its link asks for the sign-up password like the first one.

- **At most 3 an hour per address**, counted however the address is
  capitalised. Anyone can register an account for an address they don't own,
  so the address's owner may be the one receiving these; the budget bounds what
  they get. A refusal is logged as `Suppressed a confirmation_resend mail:
  per-address budget spent`.
- **The budget is its own.** Spending it does not touch the address's
  password-reset budget, so the owner can still take the account over by
  resetting the password.
- **Nothing is sent, and nothing is counted,** when the account was confirmed
  since the page loaded, its registration was decided since, it was erased, or
  it is [held after a restore](#approve-accounts-held-after-a-restore).
- **Earlier links keep working** until they expire.

Change the budget with `confirmation_resend_mail_budget` (default `3`):

```elixir
config :kiln_cms, KilnCMS.Accounts.AccountThrottle,
  confirmation_resend_mail_budget: 3
```

The window is the hour every per-address mail budget shares (`mail_window`).
The confirmation sent at registration, and the one an OIDC sign-in sends to
link a provider to an existing account, are not counted against it.

## Password resets

`KilnCMS.Accounts.send_user_password_reset/2` mails a reset link to a named
account and reports whether it went. The anonymous form
(`:request_password_reset_token`) cannot: it is built to be indistinguishable —
it takes an address rather than an account, answers `:ok` whether or not that
address exists, and its sender drops the mail silently when the per-address
budget is spent. All correct for a public endpoint that must not become an
account oracle, all wrong for a button in the console.

The admin path **still charges the per-address mail budget** — once, before a
token is minted — and a spent budget is refused *by name* ("too many reset links
in the last hour") instead of being dropped silently. The budget bounds mail to an
address whoever asks, a temporary admin included, and it is shared with the
owner's own requests rather than being a second, independent allowance. "Sent"
means the mail reached the queue; an enqueue failure is reported, not crashed on.
Erased accounts are refused: their password hash has no matching plaintext and
their address is a `@deleted.invalid` tombstone.

An account [held after a restore](#approve-accounts-held-after-a-restore) is
refused too, with "is held after a restore: an administrator must approve the
account first", and **Send password reset** is turned off on its page. A
reset link would let it set a password nobody approved; the approval sends
the link instead. The anonymous form sends a held account nothing, as for an
address with no account.

## Approve accounts held after a restore

A database restore brings every account back as it stood when the backup was
taken: the editor you removed since, the admin whose password leaked since.
So a restore made with `scripts/restore.sh` holds every staff account except
the one admin you name when you restore, and you let the others back in one by
one. Who counts as staff, and how to name the admin you keep, is in the
restore runbook
([What a database restore ends, and what it does not](backups.md#what-a-database-restore-ends-and-what-it-does-not)).

### What a held account can and can't do

A held account has lost its password and its passkeys. Until a platform admin
approves it, it can't sign in by any route: password, passkey, magic link,
the instance's single sign-on, a site's own single sign-on, a remember-me
cookie or an API key. Most of these fail exactly as they do for an address
with no account, so the sign-in page doesn't tell a stranger that an account
is held. Two places say why, because only the account's owner reaches them:

- A site's own single sign-on, once the provider has vouched for the address:
  "This account can't sign in until an administrator approves it."
- An invitation's accept page: "Your account is on hold after this site was
  restored from a backup. Ask an administrator to approve it, then open this
  invitation again."

Nothing else about the account changes. Its role, its sites and memberships,
its temporary roles, its audiences and its authenticator app are as the
backup had them. The hold doesn't reopen `/setup` either: the first-run wizard
opens only when no admin row exists, and a held admin is still a row.

An erased account is never held for approval: it never signs in again, so it
isn't listed and can't be approved.

### Approve a held account

You need the platform admin role as your **standing** role. A temporary
platform admin is refused, for the same reason it can't grant a role
([Temporary roles](#temporary-roles)): approving an account gives it access.
On an install with several sites and `KILN_CONSOLE_HOST` unset, approval is
turned off ([While the console shares an origin](#while-the-console-shares-an-origin)).

1. Open **Accounts** (`/editor/accounts`). While any account is held, a notice
   above the filters says, for example, "3 accounts are held after a database
   restore and can't sign in until you approve them."
2. Click **Review them** in the notice, or pick **Held after a restore** in
   **Status**. The list shows only held accounts, each with a **Held after
   restore** badge.
3. Click an account's email. A **Held after a restore** panel at the top of
   its page says when it was held ("Held since …") and what the hold took.
4. Decide whether the account should have its old access back. If not, narrow
   it first with the panels below: change its role under **Platform access**,
   remove it from sites under **Sites**, end a **Temporary role**, or
   **Delete account…**. The hold stays on through all of these.
5. Click **Approve and email a password link**, and confirm. The page says
   "Approved. sam@example.com was emailed a link to set a new password." The
   panel goes away, and the account is no longer in the held list.

The person gets an email titled "Set a new password for your *site* account".
It explains the restore, carries a password-reset link, and says the
authenticator app still works and passkeys need adding again. The link is an
ordinary reset link: it expires like one, and setting a password with it lets
the person sign in. If they had two-step sign-in, it is still asked.

Approving sets a password nobody knows and revokes any token the account
still has. It changes no role, membership, grant or second factor. Each
approval is recorded in the [instance security log](security-events.md#the-instance-log)
as **Account approved after a restore** (`restore_hold_approved`), naming you,
the account, and when it was held.

### If the email doesn't go out

The approval stands whether or not the email goes out. The page says which:

- "Approved, but sam@example.com has been sent too many password links in the
  last hour. Send a password reset later." The address had used its
  per-address reset-mail budget.
- "Approved, but the password link could not be emailed. Send a password
  reset once the mail settings work." The mail couldn't be queued.

In either case, use **Send password reset** on the account's page later. It
works now, because the account is no longer held.

### Errors you can hit

| The page says | What it means |
|---|---|
| "…is not held after a restore, so there is nothing to approve" | Someone approved it already, perhaps in another tab, or it was never held. Nothing changed. |
| "…can only be granted by a standing admin — a temporary admin cannot grant or extend a tier" | Your admin role is temporary. Ask an admin whose standing role is admin. The panel shows "Only a standing platform admin can approve a held account." in place of the button for the same reason. |
| The console-origin notice, and the button is greyed out | The console shares an origin with your sites. Set `KILN_CONSOLE_HOST`. |
| "…would leave this instance with no admin who can sign in. Promote someone else to admin, or approve a held one, first." | You tried to demote or delete yourself while every other admin is held. Approve another admin first ([The last admin](#the-last-admin)). |

## Lift a sign-in pause by email

After 20 password attempts on one email address in 15 minutes, Kiln pauses
password sign-in for that address until the window ends. Anyone can cause
the pause by typing someone's address, so the person who is paused is often
the owner, after mistyping a password. They can wait, reset their password
(which lifts the pause too), or have a link emailed that lifts only the pause.
No admin is involved and there is nothing to turn on. A person who can't
reach their mailbox can ask a platform admin instead
([Lift a sign-in pause for someone](#lift-a-sign-in-pause-for-someone)), and
an app with its own sign-in screen can ask for the link through the API
([`POST /api/auth/recovery`](api.md#start-an-account-recovery-from-your-app)).

Anyone can follow these steps; they need access to the account's mailbox.

1. On the sign-in page (`/sign-in`), under the sign-in options, click **Email
   me an unlock link** (after "Paused after too many attempts?"). The page
   **Lift a sign-in pause** opens (`/sign-in/unlock`).
2. Enter the address you sign in with in **Email** and click **Email me an
   unlock link**. Do this on the site you sign in to; the page says so under
   the form: "Ask on the site you sign in to; the link only works there." The
   page then reads: "If an account with that address is paused
   after too many sign-in attempts, we've emailed it a link to lift the pause.
   The link works once, within 15 minutes."
3. Open the mail **Lift the sign-in pause on your (site) account** and click
   **Lift the pause**. The page **Lift the sign-in pause** opens, with a
   **Lift the pause** button. Opening the link has not used it yet.
4. Click **Lift the pause**. You are back on the sign-in page with: "The
   sign-in pause on your account is lifted. You may be asked to complete a
   check, or to wait a minute if your network is busy."
5. Sign in as usual, with your password and, if you have one, your second
   factor.

The "Unusual sign-in activity on your (site) account" mail that Kiln sends
the owner when the pause starts also links to the page in step 1. It never
carries an unlock link itself: that mail goes out on a pause anyone can
cause, so it would be a link minted whenever an attacker liked. A pause that
sign-ins blocked for a breached password helped fill gets a different mail,
which links to `/reset` instead
([If a sign-in check goes wrong](#if-a-sign-in-check-goes-wrong)).

### Why the sign-in page never says an account is paused

A paused account answers exactly as a wrong password does: "Email or password
was incorrect". The unlock link on the sign-in page is shown to everyone,
paused or not, and the request page answers every address with the same
sentence. If any of these changed when an account was paused, a stranger could
type an address and learn that it has an account, and that someone is
guessing at it. The account owner is told by mail instead. The one place
that shows a pause is an account's page in `/editor/accounts`, which only
platform admins can open
([Lift a sign-in pause for someone](#lift-a-sign-in-pause-for-someone)).

### It adds no new trust

The link goes only to the account's own address. Whoever can read that mailbox
can already ask for a password reset, which lifts the pause and changes the
password as well. The unlock link does less: it clears the pause and nothing
else. It does not sign anyone in.

### What it lifts and what it does not

It clears the account's sign-in counter, so the account gets its 20 attempts
back. It does not clear:

- the per-network limits: the sign-in pages allow 40 requests a minute from
  one IP address, and the human-verification check counts failed sign-ins per
  IP address too;
- the [human-verification](human-verification.md) budget: the free attempts
  before a check are not given back, so if the operator turned the check on,
  the next sign-in is likely to ask for one;
- the two-factor code budget (5 codes in 15 minutes). If the person also ran
  that out, their code is still refused until its window ends, or until they
  reset their password.

### Who gets a link

A link is mailed only when all of these are true:

- the address belongs to a confirmed account that has not been erased, and
  is not the demo's shared account;
- sign-in for that account is paused right now;
- the account is a member of the site the request was made on (or is a
  legacy account with no membership, on the default site). Ask on the site
  you sign in to: the mail is in that site's name and the link works only on
  that site's host;
- fewer than 3 unlock links have gone to that address this hour.

Otherwise nothing is sent, and the page says the same sentence anyway.

The link works once and for 15 minutes. It stops working when the account's
password is changed or reset, or its email address changes. A newer link does
not cancel an older one.

### Errors you can hit

- "Enter the email address you sign in with." The **Email** field was empty.
- No mail arrives. One of the conditions above was not met: the pause may
  already have ended, the request was made on another site, or 3 links were
  already sent this hour. Wait for the pause to end, or reset your password.
- "This link has already been used or is no longer valid. If you still can't
  sign in, request a new one." The link was used, is older than 15 minutes,
  was opened on another site's host, or was canceled by a password or email
  change. Some mail security scanners click links as well as open them; if
  yours does, the scanner may have used it. The page adds "If you opened the
  link on a different site's address, open it again from the email.": a link
  opened on the wrong site is not used up, and still works from the email.
  Otherwise click **Request a new link**.
- "We couldn't lift the pause just now. Your link still works: try again in a
  minute." Shown above the **Lift the pause** button again. The link is good,
  but Kiln could not reach the store that counts sign-in attempts, so the
  pause is still on. The link is not used up: click **Lift the pause** again
  after a minute. (The page answers with HTTP `503` and `Retry-After: 60`.)
- "Too many requests" after submitting. Your IP address made more than 40
  requests to the sign-in pages in a minute. Wait for the time it shows.
- The sign-in still fails after the pause is lifted. Check the password. If
  attempts continue, someone else may be guessing it and has paused the
  account again: reset the password and turn on two-factor authentication or
  a passkey.

Admins see each link sent, used or refused in the site's
[security log](security-events.md#what-is-recorded).

For developers: the two actions behind these pages,
`KilnCMS.Accounts.request_sign_in_unlock/2` and
`KilnCMS.Accounts.redeem_sign_in_unlock/2`, are system-only.
`KilnCMSWeb.SignInUnlockController` calls both, and
`KilnCMS.Accounts.RecoveryRequest` (behind `POST /api/auth/recovery`) calls
the request, each with `authorize?: false` and the request's site in
`context:` (`KilnCMS.Security.AuthEvents.context/2`); a call that carries an
actor is refused, an admin's included. A redeem lifts the pause first and
then spends the link, so a lift that fails leaves the link usable
(`KilnCMS.Accounts.Errors.SignInUnlockRefused` with reason `:unavailable`). The link's
lifetime is `config :kiln_cms, KilnCMS.Accounts.SignInUnlock, ttl: {15,
:minutes}`, and the hourly mail budget is `config :kiln_cms,
KilnCMS.Accounts.AccountThrottle, unlock_mail_budget: 3`. The reasoning is in
[ADR 0023](decisions/0023-an-unlock-link-lifts-only-the-account-pause-and-the-pause-stays-undisclosed.md).

## Lift a sign-in pause for someone

The emailed link above is the owner's own way out. When they can't use it,
because they can't reach the mailbox right now or a mail scanner keeps using
the link up, they can ask you instead. The button does exactly what the link
does: it clears the account's sign-in counter, and nothing else
([What it lifts and what it does not](#what-it-lifts-and-what-it-does-not)).

You need the platform admin role as your **standing** role; a temporary
platform admin is refused. The account must be a member of the site whose
console you are on (or a legacy account with no membership, when you are on
the default site), and must not be erased. On an install with several sites
and `KILN_CONSOLE_HOST` unset, the button is turned off
([While the console shares an origin](#while-the-console-shares-an-origin)).

Before you start, make sure it is the owner asking, by a channel you already
trust. If someone else has been guessing the password, lifting the pause gives
them 20 more attempts: send a password reset instead.

1. Open **Accounts** (`/editor/accounts`) and click the account's email.
   A paused account shows a **Sign-in paused** badge next to its status.
2. Find **Credentials and removal**. The line under its buttons says "Sign-in
   is paused after too many attempts. Lifting it does what the emailed unlock
   link does: it resets the attempts and nothing else, and is recorded in this
   site's security log."
3. Click **Lift sign-in pause**. A dialog asks "Lift the sign-in pause on
   sam@example.com? Anyone who knows the password can then try it again right
   away." Click **Lift sign-in pause** in the dialog.
4. The page says "Sign-in pause lifted." and the **Sign-in paused** badge goes
   away. If the pause had already ended, it says "This account's sign-in
   wasn't paused. Its sign-in attempts were reset anyway."
5. Tell the person they can sign in again. They still pass any
   human-verification check, the per-network limits and their second factor
   as usual.

Each lift is recorded in that site's [security log](security-events.md#what-is-recorded)
as **Sign-in pause lifted by an admin** (`sign_in_pause_lifted`), naming you
and the account, also when the account wasn't paused. That is why the
account has to belong to the site: the site's own admins see who lifted
their member's pause, and when.

The badge is the only place Kiln shows that an account is paused. It is on
this page because only platform admins can open it; the sign-in pages still
never say ([Why the sign-in page never says an account is paused](#why-the-sign-in-page-never-says-an-account-is-paused)).

### If the pause won't lift

| The page says | What it means |
|---|---|
| The button is greyed out, with "This account isn't a member of this site. Lift its sign-in pause from the console of a site it belongs to, where it is recorded in that site's security log." | The account has no membership on this site. Open the console of a site it belongs to and lift it there. |
| The button is greyed out, with "This account has been erased, so it has no sign-in pause to lift." | An erased account never signs in again, so there is no pause to lift. |
| The button is greyed out, with "Only a standing platform admin can lift a sign-in pause." | Your platform admin role is temporary. Ask an admin whose standing role is admin. |
| The console-origin notice, and the button is greyed out | The console shares an origin with your sites. Set `KILN_CONSOLE_HOST`. |
| "…only a standing admin can lift a sign-in pause — a temporary admin cannot" | Your admin role is temporary. Ask an admin whose standing role is admin. A pause bounds password guessing on one account, so a temporary grant can't take it off. |
| "…the sign-in counters couldn't be reached, so the pause is still on — try again" | Kiln could not reach the database table that counts sign-in attempts. The pause is still on, and nothing was recorded. Try again in a minute. |
| "…this account is not a member of this site — lift its pause from its own site" | The account left this site after the page loaded. Reload the page. |

### From code

`KilnCMS.Accounts.lift_user_sign_in_pause/2` takes the account's id. Pass a
standing platform admin as `actor:` and the site in `context:`; the event goes
to that site's log:

```elixir
KilnCMS.Accounts.lift_user_sign_in_pause(user.id,
  actor: admin,
  context: %{KilnCMS.Security.Recorder.tenant_key() => org_id}
)
#=> {:ok, :lifted}       # it was paused
#=> {:ok, :not_paused}   # it wasn't; the counter was cleared anyway
#=> {:error, %Ash.Error.Invalid{}}    # see the table above
#=> {:error, %Ash.Error.Forbidden{}}  # not a platform admin
```

`KilnCMS.Accounts.can_lift_user_sign_in_pause?/2` answers the policy half.
The run is `KilnCMS.Accounts.AdminSignInUnlock`.

## Reset two-step sign-in for someone else

Someone who loses their authenticator app **and** every recovery code, and has
no passkey left, can't get past the second step of signing in. Once a site
requires two-step sign-in
([two-factor-auth.md](two-factor-auth.md#require-two-step-sign-in-on-your-site)),
they have no way back on their own. **Reset two-step sign-in** is that way
back. In one step it:

- turns their authenticator app off and deletes its recovery codes;
- deletes every passkey on the account;
- signs them out of every browser, app and held sign-in, and closes their
  open pages;
- records it in this site's security log and in the instance log;
- emails them that an administrator reset it.

It doesn't touch their password, role, memberships, API keys or push
devices.

On their next sign-in they use their password or an emailed sign-in link. If
a site they belong to requires two-step sign-in, they set up a new
authenticator app or passkey before they get any further, under the same
rules as a first enrolment (for a password sign-in past the site's deadline,
that includes proving their email).

### Who can reset, and on whom

- **You:** your **standing** role must be platform admin. A temporary
  platform admin, a site's admin, an editor and a viewer are refused. You
  also need a second factor of your own (you confirm with it below).
- **The account:** a member of the site whose console you are on (or a
  legacy account with no membership, on the default site), not erased, and
  holding at least one factor.
- **Not a platform admin's account.** An account whose standing role is
  platform admin, or that holds a temporary platform admin grant, has no
  **Reset two-step sign-in** button. Its reset is done on the server
  ([Reset a platform admin's two-step sign-in on the server](#reset-a-platform-admins-two-step-sign-in-on-the-server)).
- **Not your own account.** Reset your own in **Settings**, where turning the
  authenticator app off asks for a code from it.
- On an install with several sites and `KILN_CONSOLE_HOST` unset, the button
  is turned off
  ([While the console shares an origin](#while-the-console-shares-an-origin)).

### Reset it

Before you start, make sure it is the person asking, by a channel you
already trust: a video call, in person, or a message from an address you
already know. Anyone who knows their password can sign in without a second
factor until they set up a new one, wherever no site requires one.

1. Open **Accounts** (`/editor/accounts`) and click the account's email.
2. Find **Credentials and removal**. The line under its buttons says "For
   someone who lost their authenticator app and every recovery code. Removes
   their authenticator app, recovery codes and passkeys, signs them out
   everywhere and emails them; recorded in this site's security log. You
   confirm with your own second factor."
3. Click **Reset two-step sign-in**. A dialog asks "Reset two-step
   sign-in for sam@example.com? Their authenticator app, recovery codes and
   passkeys are removed and every session ends. Until they set up a new
   factor, their password alone signs in wherever no site requires one."
   Click **Reset two-step sign-in** in the dialog.
4. If you verified your own second factor in the last 15 minutes, the reset
   happens now. Otherwise a box asks "Confirm it's you to reset this
   account's two-step sign-in": type the code from your authenticator app
   and click **Reset two-step sign-in**. With no authenticator app, sign out,
   sign in again with your passkey, and come back within 15 minutes.
5. The page says "Two-step sign-in reset for sam@example.com. They were
   signed out everywhere and emailed." The button turns off, since there is
   nothing left to reset.
6. Tell the person to sign in and set up a new factor. Ask them to save the
   new recovery codes somewhere other than the phone.

Each reset is recorded as **Two-step sign-in reset by an admin**
(`second_factor_reset`), naming you and the account, with how many of each
factor went ([security-events.md](security-events.md#what-is-recorded)). It is in
this site's log, where the site's admins see it and get a **A second factor
was removed** alert, and in the instance log
([security-events.md](security-events.md#the-instance-log)). A code you type
counts against your own five attempts per 15 minutes, shared with your
sign-in.

### What the person is told

One email, subject "Two-step sign-in was reset on your *site* account". It
names you by your display name ("an administrator" when you have none, never
your address), says their authenticator app, recovery codes and passkeys were
removed and every session signed out, and what their next sign-in asks for.
If they didn't ask for it, it tells them to reset their password, which signs
out every session, and then ask a site admin why. No email
goes to an erased account.

### If the reset won't go through

| The page says | What it means |
|---|---|
| The button is greyed out, with "This is your own account. Reset your own two-step sign-in in Settings, where turning it off asks for a code." | You opened your own account. Use **Settings** instead. |
| The button is greyed out, with "Only a standing platform admin can reset someone's two-step sign-in." | Your admin role is temporary. Ask an admin whose standing role is admin. |
| The button is greyed out, with "This account isn't a member of this site. …" | Open the console of a site the account belongs to and reset it there, where it is recorded in that site's log. |
| The button is greyed out, with "This account has no second factor to reset." | Nothing to remove. If they still can't sign in, check for a [sign-in pause](#lift-a-sign-in-pause-for-someone) or send a password reset. |
| The button is greyed out on an erased account | An erased account never signs in again. |
| "Set up two-step sign-in on your own account first." | You hold no second factor, so you can't confirm it's you. Set one up in **Settings**. |
| "That code isn't valid. Check your authenticator app." | Type the current code. |
| "…too many attempts…" | You used your five code attempts. Wait the time it gives, or sign in again with a passkey. |
| "…this account isn't a member of this site — reset its two-step sign-in from the console of a site it belongs to" | The account left this site after the page loaded. Reload. |
| No **Reset two-step sign-in** button, and "This account is a platform admin, so its two-step sign-in isn't reset here. …" | The account is a platform admin (standing or temporary). Whoever runs the server resets it ([on the server](#reset-a-platform-admins-two-step-sign-in-on-the-server)). |
| "This account is a platform admin. Its two-step sign-in is reset on the server, not here." | The account was made a platform admin after the page loaded. The page reloads without the button. |
| The console-origin notice, and the button is greyed out | Set `KILN_CONSOLE_HOST`. |

### From code

`KilnCMS.Accounts.reset_second_factor/3` takes the account. Pass a standing
platform admin as `actor:`, the site in `context:`, and the admin's own proof:
`second_factor_verified_at` (a `DateTime` under 15 minutes old) in
`context:`, or a current code as `%{code: "123456"}`:

```elixir
KilnCMS.Accounts.reset_second_factor(person, %{code: "123456"},
  actor: admin,
  context: %{KilnCMS.Security.Recorder.tenant_key() => org_id}
)
#=> {:ok, %KilnCMS.Accounts.User{}}
#=> {:error, %Ash.Error.Invalid{}}    # see the table above; nothing to
#                                      # reset is KilnCMS.Accounts.Errors.NothingToReset,
#                                      # a platform admin's account is
#                                      # KilnCMS.Accounts.Errors.PlatformAdminTarget
#=> {:error, %Ash.Error.Forbidden{}}  # not a platform admin, or a shared origin
```

`KilnCMS.Accounts.can_reset_second_factor?/2` answers the policy half. The
body is `KilnCMS.Accounts.Changes.ResetSecondFactor`.

### Reset a platform admins two-step sign-in on the server

The console won't reset a platform admin's two-step sign-in, whether their
admin role is standing or temporary. Otherwise one admin session, stolen or
left open, could open another admin account to whoever knows its password.
Whoever runs the server does it instead, from a shell on the host. It is
also the way back in when your install's **only** platform admin has lost
every factor.

Check first that it is really the person asking, by a channel you already
trust, as for any reset. Then run, with the account's email address or id:

```bash
bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor("ops@example.com")'
```

It prints `Reset the two-step sign-in of ops@example.com.` and returns
`{:ok, %{"totp" => 1, "recovery_codes" => 10, "passkeys" => 2}}`, the number
of each factor it removed. It does what the console's reset does: removes the
authenticator app, its recovery codes and every passkey, and signs the
account out everywhere. Then:

- it is recorded as **Two-step sign-in reset by an admin**
  (`second_factor_reset`) with `via: release` and no actor, in the security
  log of every site the account belongs to (a legacy account with no
  membership: the default site) and in the instance log. Each of those sites'
  admins get the **A second factor was removed** alert, which says "Someone's
  two-step sign-in was reset on the server";
- the owner gets the reset email, which says it was reset on the server and
  that every platform administrator was told;
- **every platform admin** is told by email ("A two-step sign-in was reset on
  the server", naming the account) and in the bell, which links to the
  instance security log. The owner hears of it this way too when they are a
  platform admin. If that notice can't be written, nothing is reset.

Use `rpc`, not `eval`: ending the sessions and sending the mail need the
running server. `rpc` exits 0 whatever happens, so a script that must stop on
an error matches the result:

```bash
bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.reset_second_factor("ops@example.com")'
```

| It prints | What it means |
|---|---|
| "No account with the email address or id …" | Check the address. |
| "…this account has been erased" | An erased account never signs in again. |
| "…this account has no second factor to reset" | Nothing to remove. Nothing was recorded or sent. |
| "…the platform admins could not be told, so nothing was reset" | The notice to the platform admins could not be written. The server log has the reason. |
| "This needs the running application …" | You ran it through `eval`. Use `rpc`. |

It works for any account, not only a platform admin's. It runs
`User.:reset_second_factor_from_server` as a system actor that may run that
action and nothing else, and that no person, an admin included, can run.

## Breached passwords

Whenever someone sets a password on your site (registers, changes it, resets
it, or you create the first admin in `/setup`) Kiln checks whether it appears in
a public data breach. The check sends only a short fragment of a hash of the
password to the [Have I Been Pwned](https://haveibeenpwned.com/Passwords) range
API; the password never leaves your server. Signing in is checked only if you
ask for it, and only for administrators
([Check administrator passwords at sign-in](#check-administrator-passwords-at-sign-in)).

### Choose what happens

Requires the admin role.

1. Open **Password policy** under **Sign-in & access** in the console sidebar (or go to
   `/editor/password-policy`).
2. In **When a new password is in a known breach**, pick one of the three options:
   - **Off - don't warn.** Passwords set on this site are not checked, and
     nothing about them is sent to Have I Been Pwned. The description under
     the menu adds the two limits: if the saved policy can't be read, Warn
     applies instead, and only the operator's `BREACHED_PASSWORD_CHECK=false`
     stops the check for every site
     ([When the check does nothing](#when-the-check-does-nothing)).
   - **Warn - allow it, with a warning.** The default. The password is
     accepted; the person sees a notice asking them to consider another.
   - **Block - refuse it for administrators.** An administrator's new password
     that is in a breach is refused with "This password has appeared in a known
     data breach. Choose a different one." Editors and viewers are only warned.
     Someone with a temporary administrator grant counts as an administrator
     while the grant lasts.
3. Click **Save**. You see "Password policy saved." and the new choice applies to the next
   password set; nothing is re-checked retroactively.

**Use the default** (shown once the site has its own choice; it asks to confirm) removes the site's choice, so the
operator's default (`BREACHED_PASSWORD_POLICY`, `warn` if unset) applies again.

"Administrator" means the stricter of the account's role (a temporary role
counts) and its membership tier on this site.

### Someone who administers several sites

A person who administers more than one site is held to the **strictest**
policy among those sites, whichever site they set their password on (#2408).
If site A blocks breached passwords and site B only warns, or is **Off**, an
admin of both who changes or resets their password on B's address is still
refused a breached one. A site they administer that has saved no policy counts
with the operator's default. A platform admin administers every site, so the
strictest policy anywhere on the server applies to them.

This applies to an account that exists already: changing a password,
resetting it, and an existing account accepting an invitation with a password.
A new registration or the first-run setup has no sites yet and is judged by
the site's own policy. Being an editor or viewer of a blocking site changes
nothing: Block only ever applies to that site's administrators.

So **Off** on your site does not promise that nothing is sent for someone who
also administers a site that checks; the page says so under **Off**. Why:
[ADR 0085](decisions/0085-an-administrators-password-answers-to-the-strictest-policy-of-every-site-they-administer-and-is-checked-at-sign-in-only-where-a-site-asks.md).

### Check administrator passwords at sign-in

The check above runs when a password is set, so a breached password that an
administrator set before the check existed, or kept under **Warn**, is never
looked at again. You can have it looked up each time one of your site's
administrators signs in with it (#2407). It is off by default.

Requires the admin role on the site.

1. Open **Password policy** under **Sign-in & access** (`/editor/password-policy`).
2. Choose the outcome in **When a new password is in a known breach**. At
   sign-in it means:
   - **Block** - the administrator is not signed in. They are sent to choose a
     new password, and a reset link is emailed to them.
   - **Warn** - they are signed in, with a warning to change their password.
   - **Off** - nothing is looked up at sign-in either, even with the box below
     ticked.
3. Tick **Also check administrators' passwords when they sign in**.
4. Click **Save**. You see "Password policy saved.", and the box stays ticked
   when the page reloads. It applies from the next sign-in.

To turn it off again, untick the box and click **Save**. **Use the default**
removes the site's choice and unticks the box with it.

Who is checked, and by which policy:

- Only people who **administer** this site, signing in with a password, on any
  site's address and from any client: the sign-in page and
  `POST /api/auth/sign_in`. Editors, viewers and other members are never
  checked at sign-in, and nor are magic links, single sign-on, passkeys and
  API keys, which carry no password.
- Someone who administers several sites that tick the box gets the strictest
  of those sites' policies. A site they administer without the box ticked
  plays no part, so your box never changes what another site's policy does at
  sign-in.
- The check runs after the password is accepted and before the second-factor
  code, if they have one. A blocked administrator never reaches the code
  prompt.

### What an administrator sees at sign-in

- **Blocked.** The password reset page (`/reset`) opens with: "Your password
  appears in a known data breach, so it can't be used to sign in as an
  administrator. We've emailed you a link to choose a new one. If it doesn't
  arrive, request one below." The mail is **Choose a new password for your
  (site) account**, where (site) is a site whose policy blocked them: the
  site whose address they used, when it is one of those, and otherwise
  another of those sites, the same one each time. For a platform admin it is
  always the site whose address they used. It says someone signed in with
  their current password, that it appears in a breach, and that if it wasn't
  them, someone else knows it. The link works like any reset link. Once they choose a new password they
  sign in with it as usual.
- **Warned.** They are signed in, and see "Your password appears in a public
  data breach. Change it soon from your account page." (after the
  second-factor code, if they have one). They can change it at
  `/editor/settings` under **Change password**. The warning appears at every
  sign-in until they do.
- **The breach service is slow or unreachable.** They are signed in as
  usual. The lookup gives up after 1.5 seconds.

### If a sign-in check goes wrong

- **The reset mail doesn't arrive.** Each address gets at most five reset
  mails an hour, the ones this check sends and the ones anyone can ask for
  on `/reset` included. Someone who tried to sign in several times, or anyone
  else holding the breached password, may have used them up. Until the account is paused (below), that
  leaves the owner with no mail about those sign-ins at all. Request one on `/reset` once the hour is over. **Send password
  reset** on the account's page under **Accounts** (`/editor/accounts`) shares
  the same budget, but says so by name when it is spent.
- **"Paused after too many attempts".** A blocked sign-in counts toward the
  account's sign-in pause like a failed one, so retrying the old password
  pauses the account after 20 attempts in 15 minutes. The owner then gets
  **Sign-in paused on your (site) account: choose a new password** instead
  of the usual "Unusual sign-in activity" mail. It says the attempts used
  their current password, which appears in a known data breach, or, when
  only some did, that the others did not complete a sign-in. It links to
  `/reset` and has no unlock link, because lifting the pause would not help:
  the old password is still refused. This mail does not count against the
  five reset mails, so it arrives even when those are used up. At most one
  goes out every six hours, counted separately from the usual pause mail, so
  a pause of wrong guesses in the last six hours doesn't hold it back. Choosing a new
  password, through the reset link or `/reset`, lifts the pause
  ([Lift a sign-in pause by email](#lift-a-sign-in-pause-by-email)).
- **"I signed in from an app and saw no warning."** An app that signs in with
  `POST /api/auth/sign_in` gets the warning as a `password_breach` field on
  the response that signs it in: that one, or for an account with a second
  factor, the response to the code
  ([API](api.md#administrators-whose-password-is-in-a-known-breach)). Whether
  the app shows it is up to the app.
- **The box is ticked but nobody is checked.** The policy is **Off**, the
  operator set `BREACHED_PASSWORD_CHECK=false`, or the person is not an
  administrator of a site with the box ticked.

Your security log records each blocked sign-in as **Failed sign-in** with
reason `breached_password`
([security events](security-events.md#what-is-recorded)). The failed
sign-ins alert does not count it. For a platform admin, if the sites that
blocked them can't be read at that moment, the sign-in is still refused and
the event goes to the log of the site whose address they used instead.

### What people see

- **Before they choose:** a one-line hint under the new-password box says a
  password found in a public breach may be flagged. On `/register`, and when
  a new account accepts an invitation to edit or view, it says "may be
  flagged", because those passwords are never refused. On the reset link's
  form, on an invitation to administer, and when an invitation takes over an
  unconfirmed account, it says "may be flagged or refused". So do the
  change-password form in account settings and first-run setup. The reset and
  change-password forms show that wording to everyone, so it doesn't reveal
  which accounts are administrators. The hint never reflects a lookup. It is hidden while the
  operator has switched the check off.
- **Blocked:** an error under the password field; they pick another.
- **After changing a password, or first-run setup:** the notice appears
  with the redirect to sign-in.
- **After registering or resetting:** the notice appears after their next
  password sign-in. It is a one-time, best-effort note kept for ten minutes, and
  it can be missed on a multi-node deployment without session affinity
  ([deploy](deploy.md#several-nodes-and-the-breached-password-warning)).

### When the check does nothing

- The operator set `BREACHED_PASSWORD_CHECK=false`. The page says so, and its
  menu, checkbox, **Save** and **Use the default** are disabled. The policy
  can't be changed until the check is back on, not even to **Off**. Set it
  after the operator turns the check back on. A save or reset that reaches
  the server anyway (from a page loaded before the switch) is refused with
  "The breached-password check is switched off for this server, so nothing
  was saved." or "…so the policy was not reset."
- The site's policy is **Off**: nothing is sent, except for someone who also
  administers a site that checks
  ([Someone who administers several sites](#someone-who-administers-several-sites)).
  (If the saved policy can't be read, the site is treated as **Warn**; only
  the operator's `BREACHED_PASSWORD_CHECK=false` guarantees no request.)
- The lookup service is slow or unreachable: the password is accepted. Operators
  can watch for this in [observability](observability.md#breached-password-checks).
- Passwords an admin does not type: the admin-sent reset *mail* is checked when
  the owner uses the link, but magic links, SSO and passkeys set no password,
  and seeds and operator scripts are not checked.

See the [threat model](threat-model.md#breached-passwords) for the limits and
[environment variables](environment-variables.md#breached-password-check-2240)
for the two operator settings. Why the check is on by default and accepts the
password when the lookup fails is in
[ADR 0031](decisions/0031-the-breached-password-check-calls-a-third-party-by-default-and-fails-open.md).

## Signing an account out

"Sign out everywhere" does both halves:

- `Accounts.log_out_user_everywhere/2` (AshAuthentication's `log_out_everywhere`
  add-on) revokes every stored token, so each browser session fails on its next
  request;
- `KilnCMS.Accounts.SessionEviction.evict/2` drops the sockets that are
  connected right now, which no token revocation reaches.

Either alone leaves the account signed in somewhere.

Signing out one session is narrower and reaches its sockets too: the
**Sign out** button beside a browser under **Active sessions** on **Your
settings**, **Sign out of all other sessions** there, the browser's own
**Sign out**, the site's idle timeout and [Sign everyone out](#sign-everyone-out)
each close that session's open collaborative-editing rooms (`/ws/collab`) and
any GraphQL socket opened with its token (`/ws/gql`), at once. The account's
other sessions stay connected. The browser's own **Sign out** leaves that
browser's other open tabs as they are until they next load a page or
reconnect, which finds the session gone and goes to sign-in.

**Right after upgrading to 1.14.** A content editor page opened before the
upgrade holds a collaborative-editing token that names no session (#2490). It
is still accepted for this release, with the old per-account behavior: a
one-session sign-out does not close that room, only a per-account sign-out
or the page's next reconnect does. The server logs "Collab socket connect
with a legacy collab token (no session)" at `info` for each such connect.
The tokens last 24 hours, so none is left a day after the last node on the
previous release stops. The next release is planned to refuse them, so
upgrade through 1.14 rather than past it.

The pages say so where you click. Under **Active sessions**, when another
session is listed: "Signing other sessions out, one at a time or all at once,
also closes the collaborative-editing rooms open on those devices." On an
account's page in `/editor/accounts`, under **Credentials and removal**:
"“Sign out everywhere” also closes the collaborative-editing rooms this
account has open on any device." A platform admin also reads there "If more
than this account may be compromised, you can sign out everyone on every site
from the Sessions page.", with an **Open Sessions** link to
[that section](#sign-everyone-out-on-every-site).

That is one account, on every site. A site admin can also act on one site:
sign browsers out after a stretch of inactivity
([Sign people out when idle](#sign-people-out-when-idle)), or end every browser
session there at once ([Sign everyone out](#sign-everyone-out)). Those reach
only the site because a browser session belongs to the site it signed in on,
and a session cookie presented on another site's host is signed out there; why:
[ADR 0090](decisions/0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md).

For an incident that may reach every account, a platform admin can end every
session of every account on every site in one step:
[Sign everyone out on every site](#sign-everyone-out-on-every-site).

## Sign people out when idle

Requires the admin role on the site (an org admin, or a platform admin). The
setting is per site and off by default: until you set it, a browser stays
signed in until it signs out, and "remember me" keeps it signed in for 30 days.

1. Open **Sessions** under **Configure → Sign-in & access** in the console sidebar
   (or go to `/editor/sessions`). Under **Sign out when idle**, the page reads
   "No idle timeout is set: browsers stay signed in until they sign out."
2. In **Everyone**, pick how long a browser may sit unused: from **15
   minutes** to **24 hours**. **Never** turns the timeout off.
3. Optionally, in **Administrators**, pick a shorter time for the site's
   admins. **Same as everyone** holds them to the time above. You can set only
   this one, which leaves editors and viewers without a timeout.
4. Click **Save**. You see "Session settings saved." and the line under the
   form reads "This site signs idle browsers out."

The clock starts at the save: turning the timeout on, or shortening it, signs
nobody out for time they spent idle before. Pages already open pick the change
up within a few seconds.

"Administrator" means the account's tier on this site, worked out again at
every check, so a temporary admin grant counts while it lasts. A person who is
an admin here and an editor on another site gets this site's admin time here
only. Each person can see the time that applies to them under **Active
sessions** on **Your settings**: "This site signs a browser out after 30
minutes without activity."

### What counts as activity

| Counts | Does not count |
|---|---|
| Loading any page of this site while signed in, public pages included | A tab left open with nobody using it |
| Clicking, typing or submitting on a console page, including inside a part of the page that handles its own clicks (the notification bell, and the content editor's reference pickers and reference fields) | A page reconnecting after a network drop or a deploy (but see below) |
| Moving within a console page (a LiveView patch, such as a tab or filter change) | Replies a page sends on its own (`body_flushed`, `push_state`, `push_unsupported`), and the content editor sending unsaved text again after a reconnect |
| | Requests with an API key or a bearer token, and image transforms (`/media/:id/t/…`) |
| | Activity on another site |

Activity is written down at most once per tenth of the timeout, clamped to
between 30 seconds and 5 minutes, so a browser is signed out after between 90% and 100% of the timeout without
activity. An open page checks a few seconds after its deadline; a closed one is
checked at its next request.

One gap: when a page reconnects, the browser re-sends the contents of its open
forms, and that counts as activity. A tab left idle that reconnects after a
deploy just before its deadline can therefore stay signed in for another full
timeout. This is tracked in
[#3474](https://github.com/The-Verscienta/kiln_cms/issues/3474). The content
editor's own form is the exception: re-sending it does not count.

The timeout wins over "remember me". A browser that goes idle loses its
remember-me cookie with its session, and a remember-me cookie that sat unused
longer than the timeout no longer signs the browser in: the cookie is deleted
and the person signs in again.

### What people see

- **An open console page** goes to `/sign-in` with "You were signed out after a
  period of inactivity."
- **The next click on a sign-in or console page** shows the same message on
  the sign-in page.
- **A public page** is served as to a signed-out visitor, with no message:
  public pages may be stored by a shared cache, so they never change cookies.
- **The site's security log** records **Signed out after inactivity**
  (`session_idle_expired`) for each one; see
  [Security events](security-events.md#what-is-recorded).

### When the timeout does nothing

- **The setting cannot be read** (a database fault): the timeout is off for
  that minute and a warning is logged. It fails open rather than signing every
  account out during an outage. There is no operator ceiling and no
  environment variable: the site decides
  ([ADR 0090](decisions/0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md) says why).
- **API keys, bearer tokens and headless app tokens** are not browser sessions
  and never expire for idleness.

### Errors you can hit

- "The time for administrators can't be longer than the time for everyone."
  The **Administrators** time must be the same or shorter.
- "Choose one of the listed times." The form sent a value that is not a number.
- "You don't have permission to change this site's session settings." Your
  admin role on the site ended after you opened the page.
- Editors and viewers who open `/editor/sessions` are sent to the access-denied
  page.

## Sign everyone out

For a suspected breach on one site. Requires the admin role on the site.

1. Open **Sessions** under **Configure → Sign-in & access** (`/editor/sessions`)
   and scroll to **Sign out everyone**.
2. Leave **Keep me signed in on this browser** ticked to stay signed in here,
   or untick it to sign yourself out too. If the box is cleared and greyed out,
   with "This page can't tell which session is yours, so it can't keep you
   signed in: you are signed out too.", the page has no browser session of
   yours to keep, and you are signed out with everyone.
3. Click **Sign out everyone** and confirm "Sign out everyone on this site
   now?". You see "Signed out 12 sessions on this site."

The section says, above the button: "Sessions from before this was available
are signed out the next time they're used here. Collaborative-editing rooms
open on the signed-out devices close too."

What it ends, on this site only:

- every browser session, including platform admins' sessions on this site;
- every "remember me" cookie issued on this site;
- every sign-in waiting at the two-factor prompt. A person who enters the code
  afterwards is signed out again on their next page.

Every open page of those sessions goes to `/sign-in` with "An administrator
signed everyone out of this site. Sign in again to continue." Their open
collaborative-editing rooms close too, and so does a GraphQL subscription
socket opened with one of those browser sessions' own tokens. Sessions on other
sites, including the same people's, are not affected. **Keep me signed in on
this browser** spares only the browser you clicked from (and its remember-me
cookie), not your sessions on other devices.

The count covers sessions known to belong to this site. Sessions signed in
before the upgrade that added this page record no site yet; they are not
counted, and each is signed out the first time it is used on this site again,
so right after the upgrade the page can say "Signed out 0 sessions on this
site." and still sign people out. That holds for as long as such a session
could still be alive: the longest sign-in lifetime, 30 days today (the
"remember me" cookie). Why a session belongs to one site: [ADR 0090](decisions/0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md).

What it does **not** end:

- **API keys.** Revoke them on the **API keys** page.
- **Headless app tokens** (`POST /api/auth/sign_in`), including any minted
  with a stolen password. Reset the account's password, or have a platform
  admin use **Sign out everywhere** on the account in `/editor/accounts`
  ([Signing an account out](#signing-an-account-out)), or
  [Sign everyone out on every site](#sign-everyone-out-on-every-site) when you
  can't tell which accounts are affected.

The site's security log records **Everyone signed out**
(`all_sessions_revoked`) with the number of sessions and whether you kept your
own. If the log entry cannot be written, nothing is signed out and the page says
"Nobody was signed out: this site's security log could not record it. Try
again." Any other failure says "Nobody was signed out. Try again."

On a large site the sign-out can take a while: it waits for any session that is
being used at that moment rather than failing. If it runs for more than two
minutes it is undone, nobody is signed out, and the page says "Nobody was
signed out: it took too long and was undone. Try again." Try again at a
quieter moment.

### From code

`KilnCMS.CMS.sign_out_all_sessions/2` is the same action. It needs the site as
the tenant and an admin of that site as the actor, and returns the number of
browser sessions it ended:

```elixir
{:ok, count} =
  KilnCMS.CMS.sign_out_all_sessions(%{},
    actor: admin,
    tenant: org
  )
```

Pass `except_session_jti:` to keep one session. It must be one of the actor's
own sessions on this site; anything else is refused with "is not one of your
sessions on this site" and nothing is signed out. Without a tenant the call is
refused. The idle timeouts are saved with
`KilnCMS.CMS.save_site_session_policy/2`
(`%{idle_timeout_minutes: 60, admin_idle_timeout_minutes: 15}`, each `nil` or
10 to 1440); `KilnCMS.Accounts.IdleTimeout` enforces them.

## Sign everyone out on every site

For an incident that may reach every account on the server, when you can't
tell which sessions were taken: one step ends every session on every site at
once. Requires the platform admin role, a standing one or a temporary
grant that has not expired. Site admins who are not platform admins never see
the section, and the action refuses them.

1. Open **Sessions** under **Configure → Sign-in & access** (`/editor/sessions`)
   on any site and scroll past **Sign out everyone** to **Sign out everyone on
   every site**.
2. Read the field's label, **Type `cms.example.com` to confirm**: the name in it
   is this server's host name (`PHX_HOST`). Type it into the field. Case and
   spaces around it don't matter. The **Sign out everyone on every site**
   button stays disabled until what you typed matches.
3. Leave **Keep this session signed in** ticked to stay signed in in this
   browser, or untick it to be signed out too. As in
   [Sign everyone out](#sign-everyone-out), the box is cleared and disabled,
   and says you are signed out too, when the page can't tell which session is
   yours.
4. Click **Sign out everyone on every site**. There is no second prompt: the
   typed name is the confirmation. You see "Signed out 240 sessions on every
   site. Every platform admin will be sent a notice."
5. Within about a minute, every platform admin, you included, gets a notice
   (see [Who is told](#who-is-told)).

The phrase is the host name, not a fixed word, so that typing it on a staging
server cannot sign out production. It is not translated. Two installations that
share a `PHX_HOST` value share the phrase too: one left unset is `example.com`
(or a one-click platform's own hostname), and in development it is
`localhost`.

What it ends, for every account on every site, and for sessions bound to no
site (signed in before sessions recorded one):

- every browser session, platform admins' included;
- every "remember me" cookie;
- every sign-in waiting at the two-factor prompt;
- every headless app token (`POST /api/auth/sign_in`).

The count is the browser sessions and app tokens; "remember me" cookies and
two-factor holds are ended but not counted. Expired sessions are left as they
are.

What it does **not** end:

- **API keys.** Revoke them on the **API keys** page.
- **Password-reset, confirmation and magic-link sign-in links** already sent.
  They still work.

Every open page of a signed-out session goes to `/sign-in` with "An
administrator signed everyone out. Sign in again to continue." The next click
on a sign-in or console page shows the same message. Its open
collaborative-editing rooms close, and so does any GraphQL socket (`/ws/gql`)
opened with its token. Pages and sockets are closed in the background once the
sign-out has finished, so your own page answers without waiting for them.

**Keep this session signed in** keeps only the browser you clicked from, on
this host, and its "remember me" cookie. Cookies belong to one host, so your
sessions on other sites' hosts end too, as do your other devices.

### Who is told

The section's description, above the form, ends: "It is recorded in the instance security
log, every platform admin is sent a notice, you included, and each site's own
security log notes that everyone was signed out, without naming you."

- **The instance security log.** The
  [instance security log](security-events.md#the-instance-log) records
  **Everyone signed out on every site** (`all_sessions_revoked_everywhere`)
  with the number of sessions and whether you kept your own. If that entry
  cannot be written, nothing is signed out. It is the full record: who, from
  which address, and when.
- **Every platform admin, by bell and email.** Every platform admin as they
  are when the notice is delivered gets a
  [platform notice](security-alerts.md#platform-notices): the one who ran
  it, those holding a live temporary platform grant, and those who muted the
  **Security alerts** email all included. You are told too because a session
  taken over can run this, and the real owner of the account then gets the
  email; on an installation with one platform admin it would otherwise reach
  nobody. The bell row is in the default site's console, headed "Everyone was
  signed out on every site", and links to the instance security log; another
  site's console counts it in its "unread platform alerts" entry. The email's
  subject is "Everyone was signed out on every site", and it says "Signed out
  240 sessions on every site." No setting or mute turns it off. It is written
  with the sign-out: if it cannot be written, nobody is signed out.
- **Each site's own security log.** Each site the sign-out reached gets
  **Everyone signed out on every site** (`all_sessions_revoked_by_platform`)
  with that site's count of sessions and app tokens, and nothing else: no
  person, no IP address, no user agent, so a site admin who is not a platform
  admin learns that it happened, not who did it. A site is reached when
  anything signed out was bound to it, so a site where only a "remember me"
  cookie or a two-factor hold ended reads `0`; sessions bound to no site are
  counted only in the instance log. These entries are written once the
  sign-out has finished, in the background, and are best effort: one that
  can't be written is logged, and a server that stops at that moment loses
  them. The instance log entry is the one to trust.

Nothing raises a security alert or goes to a webhook. Why it is recorded
this way: [ADR 0097](decisions/0097-an-instance-wide-sign-out-tells-every-platform-admin-or-does-not-happen-and-tells-each-site-afterwards-naming-no-one.md).

### When nobody is signed out

The page says why, and in each case nothing has changed:

- "Nobody was signed out: type the server's host name exactly to confirm."
  What you sent doesn't match the host name.
- "Nobody was signed out: this browser's session has already ended. Reload the
  page and try again." **Keep this session signed in** was ticked, but the
  session it names is no longer one of yours.
- "Nobody was signed out: the instance security log could not record it. Try
  again." The audit entry was not written, so the sign-out was rolled back.
- "Nobody was signed out: the platform admins could not be sent a notice. Try
  again." The notice to every platform admin was not written, so the sign-out
  was rolled back and nothing was recorded. The application log says "Sign out
  everyone on every site rolled back: the platform notice could not be
  written: …" with the cause.
- "Nobody was signed out: it took too long and was undone. Try again." The
  sign-out locks every live session row and then rewrites them. It waits for
  sessions being used at that moment rather than failing, and each of those
  two steps may take up to two minutes; past that the whole sign-out is undone.
- "You don't have permission to sign everyone out on every site." Your platform
  admin role ended just as you confirmed. Normally the page closes by itself
  when the role ends.
- "Nobody was signed out. Try again." Anything else.

### From code

`KilnCMS.Accounts.sign_out_everyone_on_every_site/2` is the same action. It
needs a platform admin as the actor (an API key's owner, a site admin and a
system actor are refused), takes no tenant, and returns the number of browser
sessions and app tokens it ended:

```elixir
{:ok, count} =
  KilnCMS.Accounts.sign_out_everyone_on_every_site(
    %{confirmation: KilnCMS.Accounts.SignOutEveryone.phrase()},
    actor: platform_admin
  )
```

`confirmation` is required and is compared with
`KilnCMS.Accounts.SignOutEveryone.phrase/0` after the permission check, so a
caller who is refused is refused whatever they typed; a mismatch is an
`Ash.Error.Invalid` on `confirmation` ("does not match the instance's host
name"). Pass `except_session_jti:` to keep one browser session and its
"remember me" cookie. It must be one of the actor's own live sessions, on any
site; anything else is refused with "is not one of your sessions" and nothing
is signed out. A run past the time limit returns `{:error, %Ash.Error.Invalid{}}`
holding an `Ash.Error.Invalid.Timeout`. A notice that could not be written
returns an error holding `KilnCMS.Accounts.Errors.SignOutNotAnnounced`, and an
instance event that could not be written one holding
`KilnCMS.Accounts.Errors.SignOutNotRecorded`; in both cases nothing was signed
out. The call writes the platform notice and the site entries as the page does.
It is not on JSON:API, GraphQL or MCP.

## Restrict sign-in to your networks

A site admin can limit the console and every sign-in page on the site to a
list of IP addresses and ranges, such as an office or a VPN, at **Configure →
Sign-in & access → Admin allowlist** (`/editor/admin-allowlist`). Members and
apps that sign people in are restricted too while the list is on, unless the
admin turns **Also restrict sign-in** off. A change that turns the list on or
narrows it applies only once an admin confirms it from an address on the new
list. The full guide, including how an operator gets admins back in after a
lock-out, is
[Restricting sign-in to your networks](admin-allowlist.md).

## Human verification at sign-in

The operator can have password sign-in and registration ask for a
human-verification check (Cloudflare Turnstile, Google reCAPTCHA v2 or a
plugin's provider) once an email address or an IP address has had too many
attempts. It is set for the whole installation with environment variables, not
per site, so there is no console page for it. Passkeys, sign-in links,
password reset, two-factor codes, single sign-on and invitations never ask for
one. See [Human verification](human-verification.md).

## Give an app or service an API key

An app, a build or a monitor signs in with an API key instead of a person's
password. A key acts as the account you pick and never asks for a second
factor, so keep it to what the app needs, including where it may be used from
(#2494).

You need the platform admin role. While the
[console shares an origin](#while-the-console-shares-an-origin), creating keys
is off.

1. Open **API keys** under **Operations** in the sidebar (`/editor/api-keys`).
2. Under **Create a key**, enter a **Name** you will recognize later, such as
   `marketing-site`.
3. In **Acts as**, pick the account whose access the key gets. It starts on
   you; for an app that only reads public content, pick a viewer account.
4. Pick **Expires in** (30 days, 90 days or 1 year) and **Access**:
   *Read-only (delivery)*, *Read + write (MCP authoring)* or *Drafts only
   (headless service)*. What each may do is in
   [API keys](api.md#api-keys-third-party-access).
5. In **Allowed networks (optional)**, enter the addresses the app calls from,
   one IPv4 or IPv6 address or range per line, for example `203.0.113.7` or
   `198.51.100.0/24`. If the server has both IPv4 and IPv6, list both. Leave
   the box empty and the key works from anywhere.
6. Click **Create key** and copy the key from the box at the top: "Copy this
   key now — it won't be shown again."

The key is in the table under **Keys**. One bound to networks shows how many,
for example "1 network"; hover over it to read them. **Last used** says
*Never* until the app calls, then the date, recorded at most once an hour.

**The networks can't be changed later.** If the app moves, create a new key
with the new networks, give it to the app, and click **Revoke** on the old
one. A drafts-only key that rotates itself keeps its networks. If the *old*
key is sent for rotation again later, Kiln revokes the whole chain and alerts
the platform admins, even when it was sent from outside those networks
([self-rotation](headless-consumer-guide.md#keeping-the-key-alive-self-rotation)).

**Behind a proxy, check the address first.** Kiln compares the networks with
the address it resolves for the request. List every proxy in front of Kiln in
`TRUSTED_PROXIES`, private addresses included. A bound key is refused when a
listed proxy doesn't say who the caller is, and when a request with a forwarding
header comes from an address that isn't listed. If neither `TRUSTED_PROXIES` nor
`CLIENT_IP_HEADER` is set, every request seems to come from the proxy, and a
bound key is refused everywhere, or accepted from anywhere if its networks
include the proxy's own address
([Client addresses and rate limiting](deploy-platforms.md#client-addresses-and-rate-limiting)).
When you enter networks and Kiln notices this, the form says "Kiln may not see
the caller's real address." You can still create the key. The form judges your
own connection to the page, so API calls that take another path may differ. No warning doesn't
prove the setting is right. If your host supports neither setting, as on
Render, leave the networks empty.

**What a refused caller sees.** From any other address the key gets the answer
a made-up key gets, so nobody who stole it learns why it fails:

```console
$ curl -i https://cms.example.com/api/locales \
    -H "accept: application/json" -H "authorization: Bearer $KILN_API_KEY"
HTTP/1.1 401 Unauthorized
content-type: application/json; charset=utf-8

{"error":"Unauthorized"}
```

A client that doesn't ask for JSON gets the plain text `Unauthorized`.

If a key that should work gets this, look for **API key refused outside its
networks** in the [security log](security-events.md) of the one site the key's
owner is a member of, or of the default site if they belong to none or
several. It names the key and gives the address the request came from, at most
once per key in 15 minutes. No such entry in that time means the key is wrong,
revoked or expired instead.

What can go wrong when you create one:

| Message | Meaning |
|---|---|
| "`<entry>` is not an IP address or range." | A typo, or a host name. Only addresses and ranges work. |
| "`<entry>` is too broad: use at least /8 for IPv4 or /16 for IPv6." | The range takes in a large part of the internet. |
| "`<entry>` includes loopback (127.0.0.0/8 or ::1), which can't be listed." | Behind an undeclared proxy on the same machine every request comes from loopback, so it would let everyone in. |
| "A key can be limited to at most 100 networks." | Use ranges. |
| "Couldn't create that key. A drafts-only key needs a name and an owner who is not an editor or admin." | Pick a viewer account in **Acts as**. |

**Operators, before rolling back** to a release without this feature: that
release ignores the networks, and a bound key works from anywhere again.
Revoke such keys first if the limit matters.

## Get push notifications on your devices

Kiln can notify a phone or computer when content is submitted for review, and
when something you wrote is published or sent back to you. The notification comes
through the browser, so it arrives when Kiln isn't open.

### Turn push on for a site

A site needs a key before anyone can turn notifications on. The operator can set
one for every site
([Web Push](environment-variables.md#web-push-notifications-628)), or an admin of
the site can make one:

1. Open **Push notifications** under **Configure → Integrations**
   (`/editor/site-push`). The page says whether the site has a key, uses the
   deployment's, or has none.
2. Select **Generate key**. You see "Key generated. New devices on this site use
   it." There is nothing to copy.

**Rotate key** on the same page removes every device that uses the current key.
Each has to turn notifications on again.

### Turn notifications on for a device

Editors and admins do this on each device they want notified.

1. On an iPhone or iPad, add Kiln to the home screen and open it from there. It
   needs iOS 16.4 or later.
2. Open **Your settings** (`/editor/settings`) and go to **Push notifications**.
   If the section is missing, the site has no key yet.
3. Select **Turn on for this device**, and allow notifications when the browser
   asks. You see "Notifications are on for this device.", and the device is
   listed under **Devices receiving notifications**.

To stop, select **Turn off on this device**, or **Remove** beside a device you no
longer have. Which events you hear about follows the **Review requested**,
**Published** and **Changes requested** boxes under **Email notifications**:
clearing one stops the email, the push and the inbox entry for it.

### Choose how much a notification says

The operator decides this for the whole installation, with `KILN_PUSH_PAYLOAD`:

| Value | What the device shows | What a tap opens |
|---|---|---|
| `full` | What happened and the content type, such as "Review requested" and "Waiting for review: one page." | The content list |
| `minimal` | "New notification" and "Open Kiln to see it.", for every event and site | The inbox |

Neither shows a title or any text from the document. With the variable unset, it
is `minimal` under `KILN_CRYPTO_PROFILE=pq_required` and `full` otherwise. The
**Push notifications** section in **Your settings** says which one applies. The
same profile makes workflow and task mail say as little
([What workflow and task mail says](environment-variables.md#what-workflow-and-task-mail-says)),
so tell your team before you switch: mail filters that match "Review requested"
stop working.

### When you work on several sites

A notification reaches all your devices, whichever site it is about. With
`minimal` it opens the inbox of the site the device was set up on, and that inbox
lists only its own site's items. So the inbox (`/editor/inbox`) also shows where
else you have something unread, for example "3 unread on Clinic B", with a link to
that site's inbox. It counts the sites where you are a member and an editor or
admin now.

If the installation has several sites and no `KILN_CONSOLE_HOST`, it says only
"You have unread notifications on another of your sites. Open that site's inbox to
read them."

### When a notification does not work

| You see | Meaning |
|---|---|
| "This browser can't receive push notifications. …" | The browser has no support for it, or on an iPhone or iPad Kiln wasn't opened from the home screen. |
| "Your browser is blocking notifications for this site. …" | Allow them in the browser's settings for the site, then try again. |
| "This site's notification key has changed. Turn notifications on again." | An admin made or rotated the key while your page was open. |
| Tapping a notification only brings Kiln to the front | Kiln was already open, and it doesn't leave a page you may be working on. Open the inbox yourself. |
| "The saved private key can't be read. Rotate it." on the admin page | `SECRET_KEY_BASE` changed. The site's notifications are held until the key can be read again ([secrets-rotation.md](secrets-rotation.md#secret_key_base)) or an admin rotates it. |

## Removing an account

`KilnCMS.Accounts.AccountRemoval.remove/3` is two decisions in one step: what
happens to the content, then the account itself.

### Content disposition

| Disposition | What it does | Reversible by |
|---|---|---|
| `:keep` | nothing — published work keeps its place in delivery, and its byline stops naming a person | n/a |
| `:archive` | the `:archive` workflow transition per document: torn out of delivery exactly as unpublishing would, artifacts purged, `unpublished` webhook fired | an editor, via `:unarchive` |
| `:trash` | soft-delete (AshArchival), the same `:destroy` the editor's delete button runs | an admin, from `/editor/trash` |

Nothing here hard-deletes content. `:purge` exists and is deliberately not
offered — "delete the account" must not be a way to silently destroy a site's
published archive.

The disposition spans **every content type on every site** the account authored
on, in cursor-paged batches, one document at a time (both writes carry
`after_action` hooks, so neither is a bulk atomic write). Failures are counted,
not raised: one document with a stale lock must not abandon the other four
hundred.

### Why deletion is erasure

There is no hard delete of a user row in Kiln. Twenty tables reference
`users` as of this writing. Half of them, such as content bylines, task
assignees and creators, comment authors, release creators and media uploaders,
have no `ON DELETE` clause, so a row delete is a foreign-key error rather than a clean
removal, and the cascades that would make it succeed are exactly the audit trail
[retention](data-flows.md) keeps on purpose.

So removal is `User.:anonymize`, the GDPR Art. 17 path: the email becomes a
non-routable tombstone, the name is blanked, the password hash is destroyed,
the role drops to `:viewer`, audiences are cleared (even when a stale copy of
the account was loaded with none), passkeys and IdP links are deleted, every
token is revoked, paid memberships are canceled locally, and live sockets are
dropped. It also deletes what reaches only that person: their Web Push
subscriptions (the device endpoints review notifications go to), their private
saved views (shared views are the team's and stay), the notifications
addressed to them, and the newsletter subscriptions linked to the account on
every site, so the address stops receiving newsletters (a subscription at the
same address that was never linked to the account stays; see
[Newsletter](newsletter.md#when-a-member-account-is-erased)). It takes the
account's address off the mail suppression lists too, the instance list on
`/editor/mail` and every site's on `/editor/site-mail`, whatever its case
(#3036); an account erased by an earlier release keeps its rows there, which
you remove by hand. Nothing personal remains and nothing can sign in
again. What remains is a referenced id, and the console says so rather than
claiming a delete it did not do.

**Preflight, then content, then account.** Refusals that are knowable up front —
the last-admin guard, a policy the actor fails — are checked before any document
is touched, so a refused removal changes nothing. After that the content goes
first, so a failure part-way through leaves an account that is still an account,
with its content in a state the admin is told about.

**If the deletion fails** at a step of the erasure, `/editor/accounts/<id>`
says so, for example "The account wasn't erased: step cancel_memberships
failed (rolled back (Ash.Error.Unknown.UnknownError)). The server log shows
where. You can run the deletion again." (#4018). Nothing about the account was
changed. The content is not put back, so after **Delete, archive content** the
message adds "Any of its content already archived stays archived.", and after
**Delete, trash content** "Any of its content already moved to the trash stays
there."

1. Click **Delete account…** and run the deletion again. A passing cause, such
   as a deadlock, may be gone by then.
2. If it fails at the same step, look up the step in
   [When an erasure fails](data-flows.md#when-an-erasure-fails), and have the operator find
   `account erasure failed at step` in the server log. Neither the page nor
   that log line quotes the account's data.

A refusal, such as the last-admin guard's, is shown in its own words instead,
and running the deletion again won't change it.

A content type whose documents **could not be read** is reported by name — on the
confirmation screen ("could not be counted") and in the result — never folded into
a success count. Erasure also clears the account's temporary grant, demotes
every site membership it holds, and **revokes its API keys**: a surviving key
would sign the tombstone straight back in. An erased account's key is refused
at sign-in even if it was never revoked, with the same answer as a revoked
key. An account erased by an older release can hold such keys; **API keys**
(`/editor/api-keys`) lists each as *Expired*, and the boot-time erasure
backfill revokes them
([Newsletter](newsletter.md#accounts-erased-before-this-release) has its
result map and how to run it by hand).

**Site memberships are kept, and grant nothing** (#2774). Each membership row
stays on its site's Team page as the record that the person belonged there,
but its tier drops to *Viewer* and its temporary tier and audiences are
cleared. Its status, type scopes, field grants and custom role are left as
they were: they only narrow what a tier allows, so clearing them would widen
the row. No role-change event is written to the security log for the
demotion. An erased account then has no tier and no audiences on any site,
whatever a membership row says, and is on no roster: it can't be assigned a
task, picked in a `:user` custom field or sent a review request, and it gets
no workflow mail, in-app notification, task-assigned notice or task digest,
including workflow and task mail that was queued before the erasure (#3019).
Account mail still waiting to be sent, such as a sign-in alert or a password
reset, is withheld and never goes out (#3035): it completes unsent and is
not listed as a delivery failure on `/editor/mail`. A mail already being
sent as the erasure commits can still arrive, and an invitation to the
person's address is not account mail and is kept
([What erasure does not reach](data-flows.md#what-erasure-does-not-reach)).

### Remove an erased member from a site

An erased account's membership stays on each site's **Team** page until you
remove it. You need the platform admin role.

1. On the site, open **Team** (`/editor/team`).
2. Find the member's row, under **Readers** unless it still has a custom role
   (searching for `anonymized` finds them). Its address is the tombstone
   (`anonymized-<id>@deleted.invalid`), it reads **On this site:** *No access*,
   and under that an **Erased** badge and the note "This account was erased.
   It holds no tier here and cannot be given one; the row is kept as a record
   until you remove it." The row has no **Edit** button.
   Erasure keeps and demotes the row on purpose; the reasons are in
   [ADR 0076](decisions/0076-an-erased-accounts-site-memberships-are-kept-and-demoted-in-place-not-deleted.md).
3. Click the trash icon on the row (its label is "Remove" and the address),
   and confirm **Remove this member from the site?**. You see "Member
   removed." and the row is gone.

Keep the row instead if you want the site's member list to show that the
person once belonged; it grants nothing either way.

**What is refused for an erased account.** Every write that could give it
access back fails with `KilnCMS.Accounts.Errors.AccountErased`, whose message
is "belongs to an account that was erased":

- any edit of its membership (`Accounts.update_org_membership/3`: tier,
  custom role, scopes or audiences), which is why the Team page offers no
  **Edit** for it;
- granting its membership a temporary tier
  (`Accounts.grant_membership_temporary_role/3`);
- setting its audiences on a site (`Accounts.SiteAudiences.change/5`);
- changing its platform role (`Accounts.manage_user_access/3`, role or
  audiences), or granting or ending a temporary platform role
  (`Accounts.grant_user_temporary_role/3`,
  `Accounts.revoke_user_temporary_role/2`), #3010.
  Demoting an admin takes the bootstrap lock and then the account's row, the
  order erasing an admin takes them in, so a demotion racing that admin's
  erasure waits rather than deadlocking;
- adding it to a site, as before.

Its `/editor/accounts/:id` page has no **Platform access**, **Audiences** or
**Temporary role** panel, only a note that says so (#3023, #3034).

Removing the membership is not refused.

**A `:user` custom field that names an erased person.** The field must name
someone on the site's roster, and an erased account is on none. So a document
whose `:user` field names them keeps the stored value, but its next save that
changes its custom fields is refused with "must be a person on this site (they
may have been removed from it, or their account erased)". A member removed from
the site gets the same message: it never says which happened. Pick someone else
in the field, or clear it, and save again. A field that holds several people is
not refused: the person stays in the list as *Unavailable* until an editor
removes them.

## The last admin

`KilnCMS.Accounts.Validations.NotLastAdmin` refuses the demotion or erasure that
would leave the instance with no platform admin. There is no recovery path for
that through the UI: `/setup` is gated on "no admin exists", and an account with
`role: :viewer` still exists, so the first-run wizard does not come back — the
fix is a release console.

A temporary admin does not count as the other one. A grant expires, so an
instance whose only admin holds one is the same lockout, merely deferred.

Nor does an admin [held after a restore](#approve-accounts-held-after-a-restore),
or an erased one: neither can sign in. So the admin a restore kept can't
demote or delete themselves while every other admin is held, and is told the
change "would leave this instance with no admin who can sign in. Promote
someone else to admin, or approve a held one, first." Approving one other
admin is enough. Demoting or deleting a held admin is allowed, since it
leaves the kept admin standing. `/setup` still asks only whether an admin row
exists, held or not, so a restore that holds every admin doesn't reopen the
first-run wizard.

The guard applies to system calls too — `KilnCMS.Beta.Round` seats testers through
`:manage_access` with no actor, and demoting the sole admin there would also flip
`Bootstrap.bootstrapped?/0` and re-open the anonymous first-run wizard. The one
exemption is by name: `KilnCMS.Staging.Scrub`, which erases every account on a
clone of production on purpose, passes `context: NotLastAdmin.exempt()`.
