# Multi-tenancy

One Kiln deployment can serve many sites. Each site is an **organization**
(`KilnCMS.Accounts.Organization`), and an org's content, media, taxonomy,
forms, analytics, newsletter and history are isolated from every other org's.
A single-site install is just a deployment with one org — the **default org** —
and never has to think about any of this.

This page is the isolation model in one place. The configuration table is in
[environment-variables.md](environment-variables.md#multi-tenancy-336);
who can do what *within* an org is in [granular-rbac.md](granular-rbac.md).

## The model: one database, rows tagged by org

Kiln uses Ash **attribute multitenancy**: every per-site table carries an
`org_id` column, and every read and write on it is filtered by the request's
org. It is not schema-per-tenant — one set of tables, one set of indexes, one
migration run — because schema-per-tenant would multiply the pgvector and
trigram search indexes by the number of sites.

The data layer **fails closed**. `config :kiln_cms, :strict_tenancy` (on by
default, compile-time) makes every org-scoped resource *require* a tenant
(`global?: false`), so an action that forgets to pass one is an error rather
than a read across every org. The few reads that are deliberately org-spanning
— resolving a newsletter confirm/unsubscribe token and billing webhooks, which
arrive knowing a token or a payment id rather than a host — are marked
`multitenancy :bypass` action by action, and then scope themselves to the org
of the row they found.

### Fail-open builds are single-site only

A build compiled with `config :kiln_cms, :strict_tenancy, false` fails open: a
read or write that forgets its tenant is not refused, and a read then answers
with every org's rows. The admin check (`KilnCMS.CMS.Checks.OrgAdmin`) does not
make up for it. It judges the site the request is on (the default org when
there is no tenant), not the rows that come back, so an admin of the default
org would be handed other orgs' settings, webhook endpoints and logs by such a
read (#3807).

**Run a fail-open build with one organization only.** With one org there are no
other rows to return. Every release Kiln publishes is compiled strict, and so
is your own build unless you changed the setting; before you add a second org,
make sure it is not set to `false`, and recompile if it was. The setting is
read when Kiln is compiled, so it cannot be changed at run time: a release
started with a different value from the one it was compiled with refuses to
boot. Webhook
endpoint writes refuse another site's endpoint in such a build too
([webhooks.md](webhooks.md#calling-the-endpoint-actions-from-code)); reads are
not filtered.

## How a request finds its org

`KilnCMSWeb.Tenant.fetch_org/1` resolves the org from the request's **host**,
in this order:

1. a subdomain of `TENANT_BASE_HOST` (default: `PHX_HOST`) —
   `acme.example.com` → the org whose slug is `acme`;
2. an exact `custom_domain` on an org — `www.acme.com`;
3. otherwise the **default org**.

`KilnCMSWeb.Plugs.SetTenant` runs this in the endpoint, before the router, and
sets the result as the Ash tenant — so the JSON:API and GraphQL surfaces are
scoped with no per-resolver code. LiveView mounts and all three sockets
(`/ws/gql`, `/ws/bridge`, `/ws/collab`) resolve the same way from the URI they
**connected** on, never from anything the client sends in its payload.

Lookups are cached (`KilnCMS.Cache.Hosts`), so resolution is not a query per
request.

## The default-org fallback, and `TENANT_STRICT_HOST`

Step 3 is right for a single-host install — a bare hostname, an IP literal or
`localhost` should reach the only site there is. On a multi-tenant deployment
it is wrong: any request with an unrecognized `Host`, including an
attacker-supplied one, would be served the default org's content, branding and
analytics.

**Strict host matching turns itself on once a second organization exists**
(#1547). With `TENANT_STRICT_HOST` unset — the default — a single-org install
keeps the fallback, and the create that makes a deployment multi-tenant removes
it: an unmatched host then gets a `404` (or a `503` with `retry-after` if the
lookup could not run because the database is down) instead of the default org.
No restart, and every node follows — the creating node tells the others over
`Phoenix.PubSub`, and a node that missed the message recounts within 30
seconds (#1654). The apex (`PHX_HOST`) is never refused; health probes and the payment
webhook are exempt. The full behaviour, including what static files do, is under
[`TENANT_STRICT_HOST`](environment-variables.md#multi-tenancy-336).

`TENANT_STRICT_HOST=true` refuses unknown hosts even with one org.
`TENANT_STRICT_HOST=false` keeps the fallback **only while there is one org**
(#1662). Until 0.12 it kept it with many too, which served an unrecognized — and
possibly attacker-chosen — `Host` another tenant's site; Kiln no longer honours
`false` on a multi-org deployment. Once a second organization exists, unknown
hosts are refused whatever the setting says, and Kiln logs an error saying the
setting is being ignored: at boot, when the second org is created, and on
`/editor/system` for as long as `false` stays set. Remove it.

There is deliberately no switch to get the old behaviour back. Anything that
relied on the fallback can be given a real home instead: a host that should
reach a site belongs to an organization — a subdomain of `TENANT_BASE_HOST`, or
its `custom_domain` (the default org can have one too) — and anything else, a
second alias or a bare IP, is redirected to one of those at your proxy. The `PHX_HOST` apex and
`KILN_CONSOLE_HOST` are never refused, and the health probes and the payment
webhook are exempt. Organizations cannot be deleted, so a single-org install
that creates a second one — even by accident — stays strict; check your hosts
before you create it.

If the organizations cannot be counted — a node that booted while Postgres was
unreachable — an unset setting behaves as multi-org and refuses unknown hosts
until the count succeeds. Serving an unrecognized host another tenant's site
cannot be undone; a retryable refusal on a single-org install for the length of
an outage can. See `KilnCMSWeb.Tenant.OrgCount`.

## What is per-org and what is deployment-wide

**Per org** (carries `org_id`): every content type and its versions, published
artifacts and their reference graph, media, categories and tags, dynamic
content types and custom fields, forms and submissions, webhooks and their
deliveries, analytics, funnels and experiments, newsletter subscribers and
sends, automation rules, document history, custom roles, and the org's
settings (branding, public theme, editorial settings,
[registration](account-administration.md#close-registration-on-a-site), its own
[human-verification keys](human-verification.md#a-sites-own-keys) and so on). Cache keys for these
include the org id, and search results are filtered to the request's org.

**Deployment-wide** (no `org_id`): user accounts and their sign-in methods
(passwords, passkeys, SSO identities, tokens), API keys, outbound mail
settings (sender and DKIM key — one per deployment), billing settings, the
instance mail suppression list (a site on its own relay also keeps a
suppression list of its own, per org), the
[keys that sign published content](provenance.md#key-rotation), and federation
replay protection.

So one person has **one account** across sites and belongs to orgs through
`KilnCMS.Accounts.OrgMembership`, which carries their tier (`:admin` /
`:editor` / `:viewer`) and editorial scope *for that org*. An account that
holds any membership has **no** access to an org it isn't a member of — the
org comes from the host, which the client controls, so falling back to the
account's global role there would let a scoped editor escape by switching
hosts. A platform admin (`User.role == :admin`) is the exception and keeps
admin everywhere. Details: [granular-rbac.md](granular-rbac.md), "Per-org
capability tiers".

An account with **no membership at all** keeps its global role on the default
org only, and has no tier on any other org. Two kinds of account are in this
state: one from before memberships, or from a release that didn't give sign-ups
one, and one created by the deployment's own single sign-on (`OIDC_*`).
Everyone who signs up with a password gets a membership on the site they
signed up on
([Which site a sign-up belongs to](account-administration.md#which-site-a-sign-up-belongs-to)).
Removing someone from the only site they belonged to deletes their membership,
so it leaves them as a viewer in this state too, unless the default site
requires approval: then a rejected membership stays and they hold nothing
anywhere
([Remove someone and keep them out](account-administration.md#remove-someone-and-keep-them-out)).
The mention roster follows the same rule (#3047): on any org but the default
one, such an account is not suggested by `@`, not resolved from an `@name`
and not mailed by a mention. A platform admin with no membership stays
mentionable on every org.

A second factor follows the account too: an authenticator app or a passkey
added once counts on every site. Whether one is **required** is per org
([Requiring two-step sign-in on a site](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)),
so an account that belongs to two sites is held only by the one that
requires it of its role there. Second factors are added and removed only on
the main host (`PHX_HOST`) and console hosts, never on an org's own host
([Where second factors are managed](two-factor-auth.md#where-second-factors-are-managed)),
so once any org requires one, every member of it has to be able to reach the
main host.

A membership has a `status`. Every membership is `:active` unless it came from
a password sign-up on a site that [requires approval](account-administration.md#approving-registrations),
from the site's own single sign-on where
[that waits too](account-administration.md#hold-new-single-sign-on-accounts-too),
or is what a last removal left (`:rejected`, above). A sign-up's
row is `:pending` until a site admin approves it (it becomes `:active`) or
rejects it (`:rejected`, kept). A row that is not active grants nothing on its
site (no tier, no audiences, no scope) but still makes the account
affiliated, so it has no access on any other site either. The `for_org` read
and every roster list active rows only.

API keys belong to a user, not an org. A headless request is scoped to the org
its host resolves to, and the key's user is authorized there like any other
actor.

## Creating an org

Creating and updating orgs is a **platform-admin** action
(`KilnCMS.Accounts.create_organization/2` with an admin actor); there is no
screen for it yet. An org has a `name`, a `slug` (its subdomain) and an
optional `custom_domain`. The slug also names its console host when
`KILN_CONSOLE_HOST` is set (`<slug>.<console host>`, below). Members are then managed per org at
`/editor/team`.

The slug is a hostname label, because it becomes one (#1710). It is trimmed
and downcased on save (`Acme` is stored as `acme`), and then refused unless it
is 1 to 63 of `a-z`, `0-9` and `-`, not starting or ending with `-`.
`www`, `console`, `api` and `mail` are reserved, and so is the first label of
`KILN_CONSOLE_HOST` when that host sits directly under `PHX_HOST`. A slug saved
by an earlier release had no such rule. `mix kiln.org_slugs` lists the orgs whose slug
can't be a hostname, and `--fix` downcases the ones where that alone is
enough. In a release, run `bin/kiln_cms eval 'KilnCMS.Release.org_slugs()'`.
Kiln also warns at boot while any are left.

A custom domain is stored in lower case, without a trailing dot (#3281):
`WWW.Acme.com` is saved as `www.acme.com`, the host a browser sends. A domain
saved by an earlier release kept its capitals and never resolved.
`mix kiln.org_domains` lists those, and `--fix` stores them in lower case
unless another org already has that domain. In a release, run
`bin/kiln_cms eval 'KilnCMS.Release.org_domains()'`. Kiln warns at boot while
any are left.

Creating the **second** org turns strict host matching on unless
`TENANT_STRICT_HOST` is already `true` — and since 0.12 an explicit `false` does
not stop it (see above) — so before you create it, make sure every host the
deployment answers on is either `PHX_HOST` or belongs to an org.

With `KILN_CONSOLE_HOST` unset, it is also the create that puts one org admin's
code injection on the same origin as every other tenant's editors (#1661) — see
[Serving the console from its own host](#serving-the-console-from-its-own-host).
Kiln warns at boot, on that create, and on `/editor/system`.

**Set `KILN_CONSOLE_HOST` before you create the second org.** From that create
on, with it unset, a platform admin's role stops authorizing platform writes
(creating or changing orgs, inviting and adding members, role grants, API
keys, mail, billing, backups) and reads of other accounts' personal data,
except a short list of writes that only take power away
([code-injection.md](code-injection.md#what-a-platform-admin-cannot-do-while-the-console-shares-an-origin),
[ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)).
So the second org's members can't be invited from the console until the
console has its own host.

It also caps form embedding at `EMBED_ORIGINS` unless `EMBED_ORIGINS_LOCKED`
is set (#1618): from then on an org admin's per-form or per-site embed
allowlist may only narrow the operator's list, and a saved list naming a site
outside it stops being served to that site. **With `EMBED_ORIGINS` unset, that
means no other site can frame any form** — so before you create the second
org, put every site any org embeds forms on into `EMBED_ORIGINS`, or set
`EMBED_ORIGINS_LOCKED=false` to keep each org's own list uncapped. Kiln warns at
boot, on that create, and on `/editor/system` while saved lists are being cut
down. Details: [forms.md](forms.md#embedding-on-another-site).

Orgs cannot be deleted: paper-trail version rows outlive the content they
describe, and deleting an org would strand them. A single-tenant install that
wants a hard guarantee can set `config :kiln_cms, :multitenancy_enabled, false`,
which refuses any org beyond the default one.

### Change the slug or custom domain

Updating an org is a platform-admin action too
(`KilnCMS.Accounts.update_organization/3`), and `mix kiln.org_slugs --fix`
goes through it. A new `slug` or `custom_domain` moves every absolute URL the
site renders: canonical, hreflang and Open Graph URLs, the sitemap, feeds and
`llms.txt`. Once the save commits, Kiln (#3194):

- drops the org's cached host lookups on every node, under its old and its
  new hosts. A lookup that ran just before the save answers its one request
  with what it read and is not stored (#2972), so the new host resolves, and
  the old one stops resolving, from the next request on. A node that misses
  the message keeps its entries until they expire: one minute for a host that
  did not resolve, five for one that did;
- moves the `ETag` of every page on the site, so a browser or CDN revalidating
  a page gets a `200` with the new URLs, never a `304` for the old ones;
- drops the site's cached sitemaps, feeds and `llms.txt` on every node;
- queues a purge of the site's CDN key when `KILN_CDN_PURGE_URL` is set;
- queues a re-fire of every published document of the site (#3282), so the
  absolute URLs fired artifacts carry (`GET /api/content/:type/:slug`, a
  byline that links to another record) name the new host. The fires run
  through the `:firing` queue as `mix kiln.refire_all` does, one site only,
  and silently: no webhook or change-feed event. Until a document's fire
  runs, its artifact keeps the old host; `KilnCMS.Firing.Sweep.pending/0`
  reaches `0` when they all have.

A save that changes neither field (a rename, say) does none of this.

## Serving the console from its own host

By default each org's editor console answers on that org's own host, so a
page's custom scripts are same-origin with the console. `KILN_CONSOLE_HOST`
moves every console onto hosts that serve no tenant content:

| Org | Site (code injection runs here) | Console |
|---|---|---|
| default | `example.com` | `console.example.com` |
| `acme` | `acme.example.com` (or its `custom_domain`) | `acme.console.example.com` |
| `beta` | `beta.example.com` | `beta.console.example.com` |

Each org's console host is derived from its slug (#1688), so there is nothing
to configure per org. An editor who opens `/editor` on an org's site is
redirected to that org's console host. Every console host is its own origin
with its own session cookie, so no site's script can reach any console, and no
org's console shares an origin with another org's. Signing in on one console
host does not sign you in on another; each is a separate sign-in.

Setting it up:

1. **Pick a host under `PHX_HOST`**, e.g. `console.example.com` for
   `PHX_HOST=example.com`. Passkeys' relying-party ID is the `PHX_HOST` host,
   and a browser accepts it only on hosts under it. A console host outside
   `PHX_HOST` still works, but without passkey sign-in or adding a passkey
   there, and Kiln warns about that at boot. Existing passkeys keep working;
   nobody re-enrolls.
2. **DNS and TLS for the host and its wildcard**: `console.example.com` and
   `*.console.example.com`. A certificate for `*.example.com` does not cover
   `acme.console.example.com`.
3. Set `KILN_CONSOLE_HOST=console.example.com` and restart. Kiln adds the
   console hosts to the socket origin check itself; `CHECK_ORIGINS` needs no
   change.

On a single-org deployment only the bare console host is ever used, so the
wildcard is optional there.

With a console host, each org's editors manage their passkeys and
authenticator app under **Settings** on their console host. Without one, the
console is served on each org's own host, where `/editor/settings` shows no
**Two-factor authentication** or **Passkeys** sections and links to
`/account/two-factor` on the main host instead. There an editor of another
org can add a factor and remove passkeys, but cannot turn the authenticator
app off or regenerate recovery codes, which only `/editor/settings` does
([Where second factors are managed](two-factor-auth.md#where-second-factors-are-managed)).

Links in workflow and task mail go to the console of the site they are about:
its console host when `KILN_CONSOLE_HOST` is set, otherwise the site's own host.
Links for the default site use the installation's main address. Someone who is
signed in only there has to sign in on the other site's host too. What the inbox
says about someone's other sites depends on the console host as well
([When you work on several sites](account-administration.md#when-you-work-on-several-sites)).

On a **multi-org** deployment without it, an org admin's code injection can act
with the session of any editor who opens that org's site signed in, a platform
admin included. Kiln warns about exactly that combination (more than one org
and `KILN_CONSOLE_HOST` unset) at boot, when the second org is created, and on
`/editor/system` (#1661, threat model residual risk 16), and withholds a
platform admin's power from the console until it is set (see
[Creating an org](#creating-an-org)). The alternative is to grant org admin
only to people you would trust with the console. Why one
console host per org rather than one shared, org-switching console host is
[decision record 0011](decisions/0011-each-organization-gets-its-own-console-origin-under-the-console-host.md).
See [environment-variables.md](environment-variables.md) and
[code-injection.md](code-injection.md#read-this-before-granting-the-role).
