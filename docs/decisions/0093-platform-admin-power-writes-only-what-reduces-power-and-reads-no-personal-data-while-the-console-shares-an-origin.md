# 0093. Platform-admin power writes only what reduces power, and reads no personal data, while the console shares an origin

- **Status** — accepted (2026-11-27).
- **References** — [#1661](https://github.com/The-Verscienta/kiln_cms/issues/1661)
  (code injection is same-origin with the console until `KILN_CONSOLE_HOST` is
  set; [threat model](../threat-model.md), residual risk 16);
  [ADR 0011](0011-each-organization-gets-its-own-console-origin-under-the-console-host.md)
  (each organization's console origin under the console host);
  [ADR 0089](0089-a-platform-admin-downloads-a-local-backup-file-through-a-one-minute-link-and-never-while-the-console-shares-an-origin.md)
  and [ADR 0092](0092-a-backup-runs-log-is-shown-and-downloaded-redacted-refused-while-the-console-shares-an-origin-without-an-audit-event.md)
  (the backup refusals this generalizes). The operator guide is
  [code-injection.md](../code-injection.md#what-a-platform-admin-cannot-do-while-the-console-shares-an-origin).

## The problem

With `KILN_CONSOLE_HOST` unset and more than one organization, one
organization's admin can put script on that organization's pages
(`head_html` / `footer_html`), and the console answers on the same host. A
platform admin who opens that site while signed in lends the script their
session. ADRs 0089 and 0092 refused the backup paths that would carry a dump
away, but the same script could still, with that session:

- give any account the platform `admin` role (`/editor/accounts`), which is
  the whole instance;
- mint an API key and read it off the page (`/editor/api-keys`);
- repoint the instance's mail (`/editor/mail`), so every organization's
  password-reset and magic-link mail goes where the script says;
- change billing credentials, platform alerts, provenance settings,
  organizations, memberships and invitations, and read every account's
  personal data.

Gating those one at a time leaves every platform-admin write added later open
by default.

## The decision

### One gate, where platform power comes from

While `KilnCMSWeb.Tenant.console_origin_refusal/0` is non-nil, a person's
platform-admin power stops authorizing:

- **every write**, except a closed list of power-reducing ones;
- **reads of personal data**: `User`, `OrgMembership`, `Invitation`,
  `ApiKey`, `PushSubscription`, `Passkey`, `Mail.SuppressedRecipient`,
  `Billing.WebhookEvent` and `Security.InstanceEvent`, except the
  `OrgMembership` and `Invitation` rows of the request's own organization
  (below).

The rule lives in `KilnCMS.Accounts.ConsoleOrigin` and is asked from the two
places platform power comes from:

- `KilnCMS.Accounts.Checks.PlatformAdmin`, the platform resources' check
  (21 resources, in `authorize_if` and `bypass` alike). A `bypass` that no longer
  matches falls through to the resource's own policies, which is how a
  platform admin still edits their own profile and reads their own record.
- the `:platform` branch of `KilnCMS.Accounts.Scoping.tier_source/2`, where
  a check decides on an organization a row or an argument names rather than
  the request's: `KilnCMS.Accounts.Checks.AdminOfMembershipOrg`, the
  registration queue and its decisions. There the platform branch stops
  counting, and only an active admin membership on that organization does
  (`Scoping.membership_tier/2`).

An action is classified from the policy context (`context.action.type`). A
generic action counts as a write, unless it is one of the named operational
reads (`PluginHealthReport :cached`, `Run :check_download`) or the
power-neutral trigger below. A context with no action counts as a write.

### One power-neutral trigger (added 2026-12-24, #3863)

`ConsoleOrigin.power_neutral/0` holds one pair, `PluginHealthReport :check`:
the action behind `POST /api/security/plugin-health/check`. It neither gives
power nor takes it, and it stays allowed under a shared origin. It was
refused at first as "any generic action that isn't a read", which left a
monitor unable to fill a cold cache on exactly the installations that hadn't
set `KILN_CONSOLE_HOST`, while `GET /api/security/posture` started the same
round there anyway.

What this record guards against is a script riding an operator's session. The
endpoint takes a bearer credential only, so there is no session to ride; and
the action itself hands a script nothing: no input of the caller's reaches
the request, the answer says only that a check started, and a node makes at
most one forced round a minute. System's **Check plugins now** runs on the
session and stays refused, with that page's other buttons.

The list is closed and pinned by a test, like the power-reducing one. An
action that sends or stores anything its caller says does not belong in it.

### The power-reducing list is data, and closed

`ConsoleOrigin.power_reducing/0` holds `{resource, action}` pairs: cancel a
backup, a resume or a re-send; revoke an API key; end a temporary role early
(new `:revoke_temporary_role` actions on `User` and `OrgMembership`, which
only clear) or clear a lapsed one; sign everyone out; remove a member; revoke
an invitation; delete or reorder a backup destination. Each one only takes
power away, so a script that runs it gains nothing, and an operator under
attack can still stop a backup or take a grant back. A test pins the list:
adding to it is a reviewed change, and a new action is refused until then.

Revoking a grant used to be `:grant_temporary_role` with both fields blank.
It is now its own action so that the list stays pairs: the clearing form of
the grant action can't be told from a grant by name.

### The request's own organization's memberships and invitations

`KilnCMS.Accounts.Checks.PlatformAdminOnRequestOrg` lets a platform admin read
`OrgMembership` and `Invitation` rows whose organization is the query's
tenant: the organization the request's host resolved, never an argument or a
row. That organization's admin is the party the refusal guards against, and
already manages those people, so a script on its pages learns nothing new.
It is what keeps three carve-outs usable from the console: the Team page
lists this site's rows and can remove a member, revoke an invitation and end
a temporary tier. The accounts behind the memberships stay hidden (the page
shows "Hidden account"), and so do API keys and other accounts on
`/editor/accounts`: revoking another account's key or ending its platform
role waits for `KILN_CONSOLE_HOST`, or a release console.

Removing a membership can also raise a tier: an account with no membership
left gets its `User.role` on the default organization
(`Scoping`'s legacy branch). So under the refusal a removal is refused when
the row isn't `:active` or is the account's last
(`Validations.RemovalReducesPower`). Since
[ADR 0118](0118-a-self-registration-belongs-to-the-site-it-was-made-on.md) a
last `:active` row may go when that role is a plain viewer's, as it is for
everyone who only signed up.

### Reads stay, except personal data

Operational reads (backup history, schedules, the backup lock, mail and
billing settings, the System page, plugin health) stay open. They carry no
account's data, and the operator needs them to see what is wrong and why the
controls are off. `platform_admin?/1` stays true, so the navigation and the
pages still open.

### Writes outside Ash are gated where they run

The policy covers every channel that reaches an Ash action. A few console
writes aren't Ash actions: the System page's cache flush and update checks,
the Mail page's DNS check, port-25 preflight and test send, and the image
backend's re-check. Each platform-admin page asks the refusal itself
(`KilnCMSWeb.ConsoleOriginComponents.gate_events/2`): a `handle_event` hook
that answers the page's write events with one flash, asking again at each
event, and a shared notice naming `KILN_CONSOLE_HOST`, with the write
controls disabled. A policy refusal is a generic "forbidden", which is why the
pages say it themselves.

### What it costs

The refusal is asked only after the platform role matched and only for an
action it covers, and it is lazy: a console host set answers with no query, a
tracked verdict other than `:single` refuses with no query, and only a
`:single` verdict counts organizations. An allow is never cached.

### No break-glass

Under a shared origin an operator can't invite anyone, onboard a site, grant
a role or mint a key from the console. That is the point: those are exactly
what a script would do. The fix is `KILN_CONSOLE_HOST`. Release commands that
do these from the server are a follow-up.

## What it does not cover

- **Content on the request's own organization.** `KilnCMS.CMS.Checks.OrgAdmin`
  still makes a platform admin an admin of the site they're on. A script on
  site B's pages already has B's admin behind it, so a platform admin's
  session adds nothing there, and the audit log names the operator whose
  session made the write.
- **Every site admin's session.** Residual 16 still covers what a same-origin
  script can do with an ordinary admin's session on their own sites.
- **Membership tiers.** Membership tiers on sale
  (`Billing.MembershipTier`) are the request's site's, authorized as its
  admin, and stay writable.

## Considered and rejected

- **Gating named actions one by one.** Whack-a-mole: every new
  platform-admin write would be open until someone remembered it.
- **Hiding the buttons.** A script posts the event or calls the action
  directly; only the policy sits on every channel.
- **Making `platform_admin?/1` false.** It would lock the operator out of
  every page, reads included, and hide why.
- **Refusing only browser sessions.** A key-authenticated actor can be told
  apart (`AshAuthentication.Checks.UsingApiKey`), so this was possible, but
  it buys nothing: the platform resources have no JSON:API, GraphQL or MCP
  surface, and the endpoints a key does reach here read operational data,
  which stays open. One rule for every person is the one that can be checked.
