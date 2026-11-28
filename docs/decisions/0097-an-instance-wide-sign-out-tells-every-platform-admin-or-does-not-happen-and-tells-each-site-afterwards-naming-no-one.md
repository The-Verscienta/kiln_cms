# 0097. An instance-wide sign-out tells every platform admin or does not happen, and tells each site afterwards, naming no one

- **Status** — accepted (2026-11-28).
- **References** — [#3487](https://github.com/The-Verscienta/kiln_cms/issues/3487)
  (the decision to include the actor is its last comment, 2026-11-28);
  [#2491](https://github.com/The-Verscienta/kiln_cms/issues/2491) (Sign out
  everyone on every site); [#2811](https://github.com/The-Verscienta/kiln_cms/issues/2811)
  (platform notices);
  [ADR 0027](0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md),
  amended by the same change, for what a platform notice guarantees;
  [ADR 0090](0090-a-browser-session-is-bound-to-the-site-it-signed-in-on-and-is-signed-out-on-another-sites-host.md)
  for why a session belongs to one site.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added ([long form](../changelog/unreleased.md#sign-out-everyone-every-site-trace)).

## The problem

**Sign out everyone on every site** (`KilnCMS.Accounts.SignOutEveryone`,
#2491) ends every session of every account on the server. It was recorded
once, as `all_sessions_revoked_everywhere` in the instance security log, and
nobody was told. Two readers were left out:

- **The other platform admins.** The instance log is where an incident is
  read, not where one is noticed. A platform admin session taken over can
  run the sign-out with **Keep this session signed in** ticked: every real
  admin is signed out, the intruder is not, and the only trace is in a log
  the real admins now have to sign in again to read.
- **Each site's admins.** Their people were signed out, and their own
  security log said nothing. A site admin who is not a platform admin cannot
  read the instance log.

## Decision

### Every platform admin gets a platform notice, written with the sign-out

`SignOutEveryone` writes a platform notice
(`change` `all_sessions_revoked_everywhere`, with the `count`) through
`KilnCMS.Security.AlertGate.insert_platform_notice!/1`, in the sign-out's
transaction, after the instance event.

- **Fails closed.** A notice that cannot be written rolls the whole
  sign-out back, the instance event included
  (`KilnCMS.Accounts.Errors.SignOutNotAnnounced`), and the page says
  "Nobody was signed out: the platform admins could not be sent a notice.
  Try again." A sign-out the platform admins are not told of does not
  happen. An unknown change name raises instead: that is a bug in the
  module, not a failed write.
- **The actor is included.** The issue asked for the *other* platform
  admins. The owner decided otherwise (#3487, 2026-11-28): the threat is a
  hijacked session, and including the actor means the account's real owner
  gets the email; on an installation with one platform admin, leaving the
  actor out would send nothing at all; and it matches the alert-settings
  notice of #2811, which includes the actor too.
- **No mute, no setting, no webhook, no summary**, as for every platform
  notice (ADR 0027). Muted admins and live temporary platform grants are
  included. It is sent even when nobody else was signed in: the act is the
  news, not the count.

### Each site it reached gets an entry in its own log, after commit, naming no one

Each site the sign-out reached gets `all_sessions_revoked_by_platform` in its
own security log, with `count` (that site's sessions and app tokens) and the
site as target.

- **No actor, no IP address, no user agent.** The site's admins need not be
  platform admins. Which platform admin ran it, and from where, is in the
  instance log, which only platform admins read; the site's entry says only
  that it happened and how many of its people it reached.
- **A site is reached when any revoked row was bound to it**
  (`tokens.org_id`, read by the lock pass). A site where only a remember-me
  cookie or a two-factor hold ended gets `count` `0`: its people were still
  signed out. Rows bound to no site are counted only in the instance event.
- **After commit, best effort.** The entries are written by
  `Recorder.record_after_commit/2`, one per site, in the task that closes the
  signed-out pages, after it. Eviction goes first because it is what ends
  the open pages now. A raise in eviction does not skip the entries, and a
  task that cannot be started writes them inline, because the pages have a
  second chance (the revoked rows refuse them on their next request) and the
  entries have none. One site's failed write costs only that site's entry.
- **The instance event is the record.** A node that stops between the commit
  and the task loses every site entry. That is accepted: the instance event
  and the platform notice are both in the transaction.

## Rejected

- **Telling only the other platform admins.** See above: it is silent on a
  single-admin installation and to the one account whose owner most needs
  to know.
- **A best-effort notice after commit.** The notice is the control against a
  hijacked session; one lost when its write fails tells nobody, which is the
  failure ADR 0027 rejects for every silencing notice.
- **Reusing the site's `all_sessions_revoked`.** That event names the site
  admin who acted and carries `except_self`, is written in the site's own
  sign-out transaction, and means "an admin of this site signed everyone
  out". None of that is true here.
- **Writing the site entries in the transaction.** Every site reached would
  add a write that can fail, and roll back, an incident response. The
  instance event already makes the act auditable; the site entries are a
  courtesy to the sites.
- **Putting the actor, or the address, in the site entry.** It would show a
  platform admin's identity and network to every site's admins, who cannot
  read the instance log for good reason.
- **A security alert or webhook for the site entry.** The site's admins
  cannot act on it: the sign-out has happened and was not theirs. The
  platform admins, who can, get the notice.

## Consequences

- An install that runs the sign-out sends one email per platform admin, once.
- A site admin sees **Everyone signed out on every site** in their log with a
  count and a `-` for the person.
- A fault that stops the notice being written (in
  `security_alert_dispatches`) blocks the instance-wide sign-out. The per-site
  **Sign out everyone** and **Sign out everywhere** on an account are not
  affected.
- Site entries can be missing after a node crash at the wrong moment; the
  instance log never is.

## When to revisit

- If a platform admin needs the sign-out while the notice cannot be
  written, a break-glass path that records the missed notice
  elsewhere would be the place to start, not a best-effort notice.
- If a second kind of platform act needs a notice, check that it needs all
  of the guarantees above before joining `platform_notice_changes/0`.
