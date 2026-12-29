# Paid memberships

Sell reader access to gated content. This is the second phase of the
"publishing → newsletter → membership" work (issue #337); the first phase is
[Newsletter](newsletter.md).

> **Status.** #337 Phase 2 is complete: provider credentials, the tiers on sale,
> the membership lifecycle (webhook receiver, automatic audience grants, audit
> trail), the member-facing checkout, `/account` and join pages, the paywall, and
> member-only newsletters.

## The idea

A paid member is not a new kind of account. It is an ordinary self-registered
user whose active subscription grants them one of the **gated audiences** —
the consumer read axis that already exists (`KilnCMS.CMS.Audiences`, see
[Granular RBAC](granular-rbac.md) for how it differs from editorial roles).

- Content carries one `audience`. `:public` is world-readable; anything else is gated.
- A reader carries a set of `audiences`, and may read a published record whose
  audience is `:public` or is in their set.
- Self-registration lands a user as `:viewer` with **no** audiences, on the site
  they signed up on only — i.e. exactly a not-yet-paying member. (On a site that holds sign-ups for approval, the
  account holds nothing there until an admin approves it.)

So a membership tier is a product that grants an audience, and billing is the
loop that grants and revokes it. Nothing about the access model changes.

## Two scopes, deliberately

| | Scope | Who may change it |
|---|---|---|
| `KilnCMS.Billing.Settings` — provider credentials | **Instance-wide** singleton | Platform admin (global `User.role`) |
| `KilnCMS.Billing.MembershipTier` — the tiers on sale | **Per organization** | Org admin of that site |

One payment-provider account serves the whole instance; each site sells its own
tiers. That asymmetry is load-bearing, and mirrors
`KilnCMS.Mail.Settings` (instance-wide DKIM) versus `KilnCMS.CMS.SiteBranding`
(per-site tokens). A tenant-less resource must **not** gate on an org-admin
check: it would resolve every actor against the *default* org and let one site's
admin rewrite payment credentials for every other site.

> **Known limit.** Because credentials are instance-wide, a multi-org instance
> bills every site into the same provider account. The `KilnCMS.Keys` seam keeps
> per-org credentials (e.g. Stripe Connect) possible later without a data
> migration.
>
> *Access* is not shared, though: entitlements resolve per organization, so a
> membership bought on one site never unlocks another's gated content — see
> [Reading gated content](#reading-gated-content).

## Setting up

Everything lives at **`/editor/billing`** (platform admin only). Until both
secrets resolve, `KilnCMS.Billing.configured?/0` is false and **no payment
surface exists at all** — no tier is offered and no provider call is made. A
fresh install is inert.

### 1. Credentials

Two secrets, configured independently because they rotate on different cadences:

| Secret | What it is |
|---|---|
| **API secret key** | The account-wide bearer credential used to open checkout and billing-portal sessions. Starts with `sk_` or `rk_`. |
| **Webhook signing secret** | Verifies inbound webhooks. Copy it from the webhook endpoint you create in the provider's dashboard. Starts with `whsec_`. |

There is deliberately **no publishable-key field**: hosted checkout means Kiln
redirects to a provider-hosted page and never mounts the provider's JavaScript,
so the publishable key has no use here.

Each secret follows the key-provider model ([`KilnCMS.Keys`](https://github.com/The-Verscienta/kiln_cms/blob/main/lib/kiln_cms/keys.ex)),
the same one the DKIM key uses:

- **Environment variable** — recommended for production. You choose the variable
  name; there is no default, and a blank pointer is refused rather than silently
  falling back.
- **File** — recommended for production; the natural fit for Docker/Kubernetes
  mounted secrets. Trailing newlines are trimmed.
- **Database (encrypted)** — the zero-ops default: paste the secret and it is
  stored AES-256-GCM encrypted. The encryption key is derived from
  `SECRET_KEY_BASE`, so **rotating that secret orphans the stored value** unless
  you follow the [rotation procedure](secrets-rotation.md#secret_key_base),
  which re-encrypts it under the new secret (`mix kiln.vault.reencrypt`).
  Otherwise you will need to paste it again.

"Test connection" performs a live credential check and records which account the
keys belong to, so a mistyped key fails at setup rather than at a member's first
checkout. "Disconnect" clears both secrets and returns the instance to inert. It
is offered whenever a secret is set up, also when only one of the two is, or
when Kiln can't read it. It deletes the stored secrets for good, so it is not the
fix after a `SECRET_KEY_BASE` change: the
[rotation procedure](secrets-rotation.md#secret_key_base) can still recover them
until you disconnect.

### 2. Tiers

Create one tier per thing you sell. Configure the **price in your provider's
dashboard** and paste its price ID into the tier, so there is exactly one source
of truth for money — Kiln stores a pointer, never an amount. `price_config` holds
display copy for the join page and is never used to charge.

Each tier grants exactly one gated audience. Several tiers may grant the same
audience (a monthly and an annual plan, say); a reader keeps the audience while
*any* of their memberships is active.

**A tier's audience cannot be changed after creation.** The entitlement logic
derives "which audiences billing owns" from this table, so changing an audience
would stop the old one being owned while live grants for it remained — stranding
an entitlement nothing would ever revoke. Retire the tier (`active: false`) and
create a new one instead, which also keeps the audit trail honest.

Retiring a tier stops new sign-ups; it does not revoke existing members.

Deleting a tier (**Delete** on its row at `/editor/billing`) also deletes the
newsletter segment that follows it. A newsletter campaign queued to that
segment that hasn't gone out yet is then not sent, rather than going to every
subscriber (see [Delete a segment](newsletter.md#delete-a-segment)).

### 3. Gating content

Set a post or page's **audience** to a gated value in the content editor. The
audience selector only appears when more than one audience is configured.

## Configuring audiences

The audience list is **compile-time**:

```elixir
# config/config.exs
config :kiln_cms, :audiences, [:public, :member]
```

Adding a paid audience therefore needs a config change, a recompile, **and**
`mix ash.codegen` + `mix ash.migrate` — the tier table carries a database CHECK
constraint mirroring the list, so that no tier can be sold for an audience that
isn't configured.

### Remove an audience

Move everything off an audience before you take it out of the list. Whatever
still holds it keeps loading, and so do the pages that list it, but it fails
closed:

- **A document or a file** is read by staff only, and a document has no paywall
  teaser.
- **A tier** grants nothing and isn't sold: the join page leaves it out and
  checkout refuses it. Someone who already pays for it keeps paying, and a
  checkout already open can still be paid, so retire the tier and sort these out
  first. `/editor/billing` lists the tier and says "Some tiers grant an audience
  that is no longer configured."
- **A newsletter segment** gets public posts only.
- **A person who has it** can open nothing with it. If they paid for it and their
  membership ends meanwhile, it is taken off their account for good.

1. **Find what holds it.** The database is the quickest place to look. For an
   audience called `premium`, on an installation with only the built-in types
   and types made in the console:

   ```sql
   SELECT 'page' AS kind, org_id, id, title AS name FROM pages WHERE audience = 'premium'
   UNION ALL SELECT 'post', org_id, id, title FROM posts WHERE audience = 'premium'
   UNION ALL SELECT 'entry', org_id, id, title FROM entries WHERE audience = 'premium'
   UNION ALL SELECT 'file', org_id, id, filename FROM media_items WHERE audience = 'premium'
   UNION ALL SELECT 'segment', org_id, id, name FROM newsletter_segments WHERE audience = 'premium'
   UNION ALL SELECT 'tier', org_id, id, name FROM billing_membership_tiers WHERE audience = 'premium';
   ```

   Add a line for each content type your project defines in code. The list
   includes what is in the trash.
2. **Choose another audience** for each document in the content editor. A file's
   audience has no field in the console: your project's own code
   changes it, with `KilnCMS.CMS.update_media_item/3`.
3. **Deal with the tiers.** The table's `CHECK` constraint lists the audiences, so
   a migration that narrows it fails while any tier, retired ones included,
   still holds the old one, and a tier's audience can't be changed. Delete the
   tier on `/editor/billing`, which deletes its newsletter segment too. A tier
   that has members, past ones included, can't be deleted: retire it and keep the
   audience in the list.
4. **Take it out of the list**, recompile, run `mix ash.codegen` and
   `mix ash.migrate`, and deploy.

If you removed an audience too early, put it back in the list and rebuild. Until
then the editor's **Audience** select still shows the stored value, and saving
other changes keeps it. Duplicating, translating or importing such a document,
or restoring one of its versions, is refused until you choose an audience from
the list. An audience a person holds is dropped the next time their audiences are
changed or their paid membership starts or ends, and the
[security log](security-events.md#what-is-recorded) names it.

**If an audience was removed on 1.18 or earlier,** check the audience of the
documents edited since, and set it again where it's wrong. The upgrade doesn't
change it for you.

## The provider seam

`KilnCMS.Billing.Provider` is a behaviour with five callbacks — open a checkout
session, open a billing-portal session, retrieve a subscription, retrieve a
checkout session, and verify a webhook signature. One implementation ships,
`KilnCMS.Billing.Providers.Stripe`, selected via:

```elixir
config :kiln_cms, KilnCMS.Billing, provider: KilnCMS.Billing.Providers.Stripe
```

It is a thin `Req` client rather than a third-party dependency. The surface is
five endpoints against a stable API; a client library would add a permanent
advisory surface to the dependency-audit gate and could not be stubbed with
`Req.Test`, which is how every other outbound integration here is tested. The
provider's API version is pinned so a provider-side default bump cannot silently
reshape the subscription object the entitlement logic reads.

Deliberately **not** on the behaviour: creating customers (hosted checkout does
it), creating prices or products (an operator does that in the dashboard), and
canceling subscriptions (the hosted portal owns cancellation — a local cancel
primitive would create a second, divergent cancellation path).

### Webhook signature verification

Inbound webhooks are authorized by an HMAC-SHA256 signature over the **raw**
request bytes, not by a session — the caller is the payment provider, not a
browser. Verification happens before JSON decoding, so unauthenticated bytes
never reach the decoder, and it enforces a ±300s timestamp tolerance to bound
replay of a captured request. Multiple signatures per request are accepted so a
signing-secret rotation does not drop events.

## How a membership grants access

### The entitlement rule

Audiences are recomputed **from scratch** on every membership transition, never
incrementally:

```
granted   = audiences of every entitling membership (active | past_due | comped)
managed   = audiences claimed by ANY tier, in ANY org, active or retired
preserved = current -- managed          # admin-owned, untouched
new       = preserved ++ granted
```

Recomputing rather than adding and removing is what makes replayed or
out-of-order webhooks safe: the result is a pure function of current state, so
applying it twice changes nothing.

**Division of authority.** For any audience some tier claims, billing is the sole
authority. Audiences no tier claims stay exactly as an admin left them. The
consequence worth knowing: once an audience has *ever* been claimed by a tier,
granting it by hand is transient — the next recompute drops it. **Comping is the
supported lever** (a membership with status `comped`, no provider subscription);
`manage_access` is the wrong tool for a tier-managed audience. A comp is refused
while the provider may still bill the membership: cancel the subscription first
([Comp a member](#comp-a-member)).

Retiring a tier does **not** un-manage its audience, deliberately. If it did,
retiring a tier would freeze every existing grant of that audience permanently,
with nothing left to revoke it.

### Statuses

| Status | Grants? | Meaning |
|---|---|---|
| `incomplete` | no | created before checkout, so the provider session can carry a stable id |
| `active` | **yes** | paid and current |
| `past_due` | **yes** | a payment failed and the provider is retrying. Access survives dunning — locking a member out for an expiring card would be wrong, and the provider keeps the subscription alive through its retry schedule |
| `canceled` | no | terminal |
| `comped` | **yes** | granted by an admin, no provider subscription. Refused over a row the provider may still bill ([Comp a member](#comp-a-member)) |

### Revocation timing

There is **no local timer**. The audience follows the mapped status and the status
follows the provider, which gives the right behavior for free: with
"cancel at period end", the provider keeps reporting `active` for the whole paid
period and sends the deletion event when it lapses. Immediate cancellation
revokes immediately for the same reason. `current_period_end` is stored only so
the member UI can say "renews on…".

### Comp a member

A comp gives a member a tier's access for free: the membership becomes
`comped` and no longer follows the provider. A `comped` row ignores every
provider event, so Kiln refuses to comp a membership the provider may still be
billing. If it didn't, the provider would go on charging the member, and their
later cancellation or failed payment would never reach the row (#3156).

There is no console screen for comping yet. You call
`KilnCMS.Billing.comp_membership/2` from a release shell
(`bin/kiln_cms remote`), as an admin of the site; an editor, a viewer or the
member themselves gets `Ash.Error.Forbidden`.

1. Look up the member, the tier and yourself, and try the comp:

   ```elixir
   alias KilnCMS.{Accounts, Billing}

   site = Accounts.default_org_id()
   admin = Accounts.get_user_by_email!("you@example.com", authorize?: false)
   member = Accounts.get_user_by_email!("member@example.com", authorize?: false)
   tier = Billing.get_tier_by_slug!("supporter", actor: admin, tenant: site)

   Billing.comp_membership(
     %{user_id: member.id, tier_id: tier.id, note: "Press pass"},
     actor: admin,
     tenant: site
   )
   ```

   A member with no membership of that tier, or one that is `canceled`,
   `comped`, or `incomplete` with no subscription, is comped:
   `{:ok, %KilnCMS.Billing.Membership{status: :comped}}`. Their access is
   granted at once, and a subscribed webhook endpoint gets
   `membership.activated` ([Webhook events](#webhook-events)). You are done.

   Comping a member who is already `comped` only replaces the note: their
   access does not change, so no webhook is sent and no transition is
   recorded. A comp that collides with the same membership being created at
   that moment (a second admin, or the member starting a checkout) fails
   rather than guess the status it replaced; submit it again.

   A membership that is `active`, `past_due` or `incomplete` and holds a
   provider subscription id is refused, and nothing about it changes:

   ```elixir
   {:error, %Ash.Error.Invalid{errors: [%KilnCMS.Billing.Errors.StillBilled{field: :status}]}}
   ```

   The message reads "is still billed by the payment provider; cancel the
   subscription at the provider (immediately, not at period end) and wait for
   the cancellation to arrive, then comp". An `incomplete` row counts because
   a checkout in the middle of a payment challenge can still be paid.

2. In the provider's dashboard, cancel the member's subscription
   **immediately**, not at the end of the period. A cancellation at period
   end keeps the subscription `active` until the period lapses, so the comp
   stays refused until then.

3. Wait for the cancellation to arrive. The provider sends
   `customer.subscription.deleted`, and the membership becomes `canceled`.
   Check it:

   ```elixir
   Billing.memberships_for_user!(member.id, actor: admin, tenant: site)
   |> Enum.map(&{&1.tier.slug, &1.status})
   #=> [{"supporter", :canceled}]
   ```

   From now until step 4 the member has no access to the tier's audience,
   and a subscribed endpoint gets `membership.canceled`.

4. Run the comp from step 1 again. It returns
   `{:ok, %KilnCMS.Billing.Membership{status: :comped}}`, the member's access
   is back, and a subscribed endpoint gets `membership.activated`.

A comp clears the old subscription's id, period end and "cancel at period end"
flag, so the account page shows no stale renewal date. It keeps the provider
customer id: a later checkout reuses it, so the member is not duplicated at the
provider.

What can go wrong:

- **The comp is still refused after you canceled.** The cancellation has not
  reached Kiln. Look the `customer.subscription.deleted` event up in
  `billing_webhook_events` ([Find out why a billing event was ignored](#find-out-why-a-billing-event-was-ignored)):
  no row means the provider has not delivered it, or Kiln answered without
  recording it (the provider's dashboard shows each delivery's response
  code); a `received`, `failed` or `processing` row has not been applied yet
  ([Webhook delivery and recovery](#webhook-delivery-and-recovery)). Resend
  the event from the provider's dashboard if it is stuck.
- **`Ash.Error.Forbidden`.** You are not an admin of the site you passed as
  `tenant:`.
- **`KilnCMS.Accounts.Errors.AccountErased`.** The member's account was
  erased; there is nothing to comp.
- **An `incomplete` membership with no subscription id is not refused**, but
  the member may already have paid: a checkout whose
  `checkout.session.completed` event is delayed looks the same to Kiln.
  Before comping an `incomplete` member, check the provider's dashboard for a
  subscription of theirs.
- **Memberships comped before this check** (1.12.0 and earlier) may still be
  billed. Kiln ignores their provider events
  (`comped_not_provider_managed`), so find them in the provider's dashboard
  and cancel the subscriptions there.

### Webhook setup

Point a webhook endpoint at `POST /billing/webhooks/stripe` and enable exactly
four events:

- `checkout.session.completed`
- `customer.subscription.updated`
- `customer.subscription.deleted`
- `invoice.payment_failed`

Anything else is acknowledged and ignored. Paste the endpoint's signing secret
into `/editor/billing`.

Processing is asynchronous: the receiver verifies the signature, records the
event, and enqueues it on the `billing` queue. The provider times out in about 20
seconds and treats a timeout as failure, so handling inline would be a latency bet
against an external API on a path whose failure mode is "the provider disables
your endpoint".

### Webhook delivery and recovery

Recording an event and enqueueing its job are **one transaction**. If the
enqueue fails, nothing is recorded: the receiver answers `500` and the
provider's retry starts clean. A `received` event therefore always has a job.

An event row moves through these statuses:

| Event status | Meaning | If the provider redelivers it |
|---|---|---|
| `received` | recorded, job enqueued | acked after re-enqueueing its job (a job already waiting is not doubled) |
| `processing` | a worker has claimed it | acked only, unless the claim is more than 10 minutes old, then re-enqueued |
| `failed` | the last attempt errored | acked after re-enqueueing its job |
| `processed`, `ignored` | settled | acked only |

How the worker recovers on its own:

- A run is limited to 3 minutes. An exception, exit or throw inside it is caught,
  the event is settled as `failed`, and Oban retries (up to 8 attempts).
- A claim older than 10 minutes can be taken over by a new job. The takeover is
  one atomic update, so two jobs cannot both win it.
- The job is unique on the event id while it is available, scheduled or
  retryable, but not while executing. A node killed mid-run leaves its job
  `executing` until `Oban.Lifeline` rescues it (180 minutes by default), so a
  redelivery in the meantime can enqueue a fresh job.

A crash **after** the `200` is never redelivered by the provider. Recovery there
is the rescue above, Oban's retry, the 10-minute takeover and
[the webhook sweeper](#the-webhook-sweeper).

A taken-over event is applied again from the start. If the first run had already
committed its membership change before dying, a second `MembershipEvent` row
(audit trail) is appended for an unchanged status. Access is not granted twice,
because entitlements are recomputed from current state. Ordering between events
is a separate concern (#2749).

**Diagnosing "the member paid but has no access"** starts with the recorded
events: each one carries its status and, when it was ignored or failed, the
reason ([Find out why a billing event was ignored](#find-out-why-a-billing-event-was-ignored)).
Every entitlement change also appears in the governance trail with the audience
delta and the provider event that caused it.

### The webhook sweeper

Some events are acknowledged and then left with no job, and the provider does
not redeliver an event it saw acknowledged. A sweeper finds them (#3159). Every
10 minutes it looks for an unsettled event that nothing will process:

| The event is | and | Why it has no job |
|---|---|---|
| `received` | was recorded more than 10 minutes ago and has no job waiting or running | its job was lost, or it was recorded before enqueueing became atomic |
| `failed` | has no job waiting or running | its job used all 8 attempts |
| `processing` | was claimed more than 10 minutes ago and has no job waiting | its `processed` stamp did not save, or the worker died |

A job counts as waiting when it is `available`, `scheduled`, `retryable` or
`suspended`, and as running when it is `executing`. For a `processing` event a
running job does not count: a node killed mid-run leaves its job `executing`
until `Oban.Lifeline` rescues it, 180 minutes later.

The sweeper does one of two things with each such event:

- **Re-enqueue it**, if it was received less than 3 days ago (the provider's
  own retry window) and has been re-enqueued fewer than 3 times. The count is
  kept in the row's `redrive_count`. A `processing` event is set back to
  `failed` first, so the new job's claim does not wait out another 10 minutes.
  The server logs a warning,
  `billing webhook evt_… (customer.subscription.updated) had no job to process it; re-enqueued (1 of 3)`.
  The new job is an ordinary one: 8 attempts, and the event goes through the
  same ordering checks as any other ([Late, repeated and foreign events](#late-repeated-and-foreign-events)).
- **Give up on it**, once it has been re-enqueued 3 times, was received 3 or
  more days ago, or was recorded before the sweeper existed (its
  `redrive_count` is empty). The row's `gave_up_at` is set, a `processing`
  event is set to `failed`, and the server logs at error:
  `billing webhook evt_… (customer.subscription.updated) was never processed and will not be retried (re-enqueued 3 times). Fix the cause, then resend the event from the provider's dashboard.`
  It also emits the telemetry event
  `[:kiln_cms, :billing, :webhook_event, :gave_up]`
  ([observability.md](observability.md#billing-webhooks)). The sweeper does
  not pick the event up again unless a resend re-arms it (below).

Old events are given up on, not replayed, because applying one now could undo
what later events did. For example, a stale "subscription active" event would
give a canceled member access again if the membership has no ordering stamp
to compare it with. An event recorded before the upgrade is given up on for
the same reason, however recent it is. After the upgrade, expect one such
error line for each event an earlier release left unsettled with no job.

The 3 days bound when the sweeper re-enqueues, not when an event can be
applied. A job enqueued just inside the window still has its 8 attempts,
about 15 hours of backoff, so an event can be applied up to about 3.6 days
after it was received. And a job left `executing` by a dead node is rescued
by `Oban.Lifeline` whatever the row's `gave_up_at`, so it can still claim and
apply an event the sweeper has given up on.

To find the events the sweeper gave up on:

```sql
SELECT provider_event_id, type, status, redrive_count, error, inserted_at, gave_up_at
FROM billing_webhook_events
WHERE gave_up_at IS NOT NULL
ORDER BY gave_up_at DESC;
```

`error` holds the last attempt's error, when there was one. Fix the cause, then
resend the event from the provider's dashboard. The resend re-enqueues the
event, and the job's claim clears `gave_up_at`. It does not reset
`redrive_count`: if that job fails all 8 attempts too, an event given up on
after its 3 re-enqueues, for its age or as recorded before the upgrade is
given up on again at the next sweep, without another redrive. Before you
resend an old event, check in the provider's dashboard that it is still the latest one for
that subscription. A resent event goes through the ordering checks like any
other, and on a membership with no ordering stamp nothing stops an old one
from undoing a later change.

Not covered by the sweeper:

- An event whose `status` or `provider` a newer release of Kiln wrote, met after
  a rollback (#3508). It isn't applied, re-enqueued or given up on, so
  `gave_up_at` stays empty. The server logs
  `billing webhook evt_…: not applied, …is not known to this release` for each
  attempt of its job, and a redelivery of an event in an unknown status gets a
  `500`. Go back to the newer release. Its sweeper picks up an event that is still
  `received` or `failed`; resend one in any other status from the provider's
  dashboard if its job has used its attempts.
- A membership with no ordering stamp (`last_provider_event_at`, set by every
  event applied since 1.12) has nothing to order a redriven event against.
  Within the 3 days, a redriven event older than a change made since can
  still undo it.
- A checkout completion applies the state Kiln retrieves from the provider,
  and is not ordered. A replayed one older than the membership's stamp no
  longer moves the stamp back, but one for a different subscription than the
  stored one still sets the stamp to its own `created`, even an older one.
- The console does not show recorded provider events. A given-up event shows
  only in the SQL above, the server log and the telemetry event.

Upgrading adds two columns to `billing_webhook_events` (`redrive_count` and
`gave_up_at`, both nullable) and a partial index, in two additive migrations,
and a new Oban queue, `billing_sweeper`
([deploy.md](deploy.md#upgrading-a-deployment)). A rolling deploy is safe: an old node enqueues a non-unique job, which the claim
then catches, and an event an old node records has no `redrive_count`, so if
its job fails for good the sweeper gives up on it rather than replaying it.
Rolling back is safe; the previous release reads neither column.

### Reconciling memberships with the provider

Webhooks can be lost: the endpoint was disabled, the sweeper gave up on an
event, or the event is past the provider's retry window. A membership then
keeps its last state, for example `active` long after its period ended
because the renewal or cancellation never arrived, or `incomplete` although
the member paid. An hourly sweep repairs that from the provider (#3304,
#3878, `KilnCMS.Billing.ReconcileWorker`):

- **Which memberships:** those that hold a provider subscription id and are
  one of:
  - `active` or `past_due`, with a current period that ended more than a day
    ago;
  - `active` or `past_due` with no stored period end, or `incomplete`, when
    nothing has happened to the row for a day. That is counted from the last
    provider event or reconcile applied or, when there was none, from the
    row's last write.
- **What it does:** asks the provider for the subscription
  (`retrieve_subscription`) and applies its status through the same path as a
  `customer.subscription.updated` event: the same status mapping, the same
  ordering checks, the same entitlement recompute and trail row. So an
  `incomplete` membership whose subscription is paid becomes `active` and
  grants its audience, and one whose checkout expired becomes `canceled`. The
  trail row has no provider event id; its `metadata` says
  `{"source": "reconcile"}`. When the provider reports exactly what the row
  holds, the membership is left as it is and the trail gets no row.
- **What it never does:** invent a state. A period that ended does not cancel
  anything by itself; only what the provider reports does
  ([Revocation timing](#revocation-timing)).
- **How often a row is checked:** an answer stands for about 6 hours, and a
  failed check (a provider error, or a write that lost a race with a webhook)
  for about 1. A row a provider event or a reconcile updated within the last
  hour is left for a later run.
- **In what order:** at most 100 rows per site per run, never-checked ones
  first, then the one checked longest ago. Every row that was asked about goes
  to the back of its site's queue, whatever the answer, so rows the provider
  can't help with don't keep the others waiting. Sites are taken in a new
  random order each run.
- **When the provider can't help with a row:** a subscription it does not know
  (`404`, for example after switching from test to live keys) or a status Kiln
  does not map is logged at warning, and the row is left as it is. The warning
  comes when the answer changes, then at most every 7 days while it stays the
  same.
- **When the provider does not answer at all:** the sweep stops early instead
  of spending the run on timeouts ([below](#when-a-reconcile-run-stops-early)).
- **When:** at minute 25 of every hour, `KILN_BILLING_RECONCILE_CRON`;
  `false` turns it off. It does nothing, and logs nothing, until billing is
  configured. While a credential that is set up can't be read it checks
  nothing either, and logs a warning that says so
  ([below](#when-the-reconcile-cannot-read-its-credentials)). Runs never
  overlap. Each run that checked a row logs one summary line, and every
  run with billing configured emits `[:kiln_cms, :billing, :reconcile]`
  ([observability.md](observability.md#billing-webhooks)).

It reads as the billing system actor and fails closed: if that actor lost
its grant on memberships, the job fails, naming the sites it could not
sweep, instead of reporting that it found nothing. It also fails when it could
not save that a row was checked, since that row would be taken first again.
The other sites are still swept. The error gives the sites' ids:
`billing reconcile incomplete for orgs ["…"]`.

**The stamp is the retrieval time.** The state is ordered like an event
created at the moment Kiln asked the provider (its own clock, to the second,
read just before the call), and the row's ordering stamp
(`last_provider_event_at`) is set to it. Events created before that and
delivered late are then ignored as out of order, which is right: the
retrieved state already includes them. An event the webhook worker applies
while the call is in flight is newer, so the reconcile's write is ignored and
does not undo it (a cancellation stays a cancellation).

The tension is with the clock: provider events carry the provider's
`created`, and the stamp is Kiln's clock. If Kiln's clock runs ahead of the
provider's by a few seconds, an event the provider creates in those seconds
after the retrieval looks older than the stamp and is ignored. If that event
was a cancellation, the member keeps access until the reconcile catches it, a
day after the new period ends. If Kiln's clock runs behind, the reconcile
looks older than an event applied just before it and is ignored until the
row is checked again, about 6 hours later. Keep the server's clock
synchronized (NTP).

Not covered:

- **An `incomplete` membership with no subscription id.** There is nothing to
  ask the provider about. It is usually an abandoned checkout, but it is also
  what a paid one looks like when its `checkout.session.completed` was lost:
  [find and resend that event](#recover-a-paid-checkout-whose-event-was-lost).
- **The subscription of an erased member.** Erasure drops the subscription id,
  so the sweep no longer sees the row, and Kiln does not cancel at the
  provider ([When the member was erased](#when-the-member-was-erased)).

> **Upgrading.** The sweep now also checks paying memberships with no stored
> period end and `incomplete` ones that hold a subscription id (#3878). The
> first runs after the upgrade can grant access to members who paid but whose
> event was lost, and cancel checkouts that expired; each change adds a trail
> row with `{"source": "reconcile"}`. The upgrade adds three nullable columns
> to `billing_memberships` (`reconcile_checked_at`, `reconcile_outcome` and
> `reconcile_warned_at`). Rolling back is safe: the previous release does not
> read them. It does not undo changes already applied.

### When a reconcile run stops early

| What happened | What stops |
|---|---|
| The provider refused the credentials (`401`), or they became unreadable during the run | the run, at once |
| 3 outages in a row, all from one site's rows | that site's turn; the run goes on with the next site |
| 3 or more outages in a row, from more than one site | the run |
| The run has spent 20 minutes | the run |

An outage is a timeout, a connection error, or a `403`, `408`, `429` or `5xx`
answer. Any other answer in between starts the count again.

A run that stops logs one warning with the reason and how many sites it did
not reach:

```text
billing reconcile: stopped early, with 4 more organization(s) not reached. No membership can be checked until this is fixed: The payment provider rejected these credentials (401). Check the secret key.
```

When only one site's turn ends there is no such line, only the warnings about
its rows. So on a single-site install an outage shows as `failed 3` in the
summary line, not as a stopped run. Rows that were not reached stay due, and
come first when their site's turn comes.

### When the reconcile cannot read its credentials

```text
billing reconcile: skipped, no membership is checked until this is fixed: billing is set up, but the API key can't be read (environment variable STRIPE_SECRET_KEY is not set)
```

Billing is set up, but Kiln can't read the API key, the webhook signing
secret, or both; the line names which, and never shows the key. Until it is
fixed, memberships whose events were lost are not checked. The rest of billing
is off too: no tiers are offered, checkout and the webhook route answer `404`,
so new provider events are refused. The webhook route logs that in its own line,
for the same reasons, when a delivery is refused:

```text
billing webhook: refused with 404, provider events are not received until this is fixed: billing is set up, but the API key can't be read (environment variable STRIPE_SECRET_KEY is not set)
```

| Reason in the line | What to do |
|---|---|
| `stored key cannot be decrypted …` | `SECRET_KEY_BASE` changed without the re-encryption step. Follow the [rotation procedure](secrets-rotation.md#secret_key_base) with the old value, or paste the secret again in `/editor/billing`. |
| `environment variable … is not set` | Set the variable again and restart Kiln, or choose another source in `/editor/billing`. |
| `cannot read … (enoent)` or another file error | Put the file back, or fix its mount or permissions. |
| `the configured source exists but is empty` | The variable or file holds only whitespace. Put the secret in it. |

Each of the two warnings comes when its reason changes, then about once a day
while it stays the same, on each node (that runs the sweep, or that a delivery
reaches), and again after a restart. They are counted apart, so neither silences
the other. The sweep's job itself succeeds, and emits no telemetry event. Neither
line is logged when billing
was never set up, was disconnected, or has one secret stored and the other
never entered.

Once the credentials can be read, the next run sweeps as usual. Afterwards,
look in the provider's dashboard for events it could not deliver meanwhile, and
resend them.

### See what the reconcile found

Each checked row keeps the time and the answer of its last check, in columns
that are not in the API. To list the memberships it could not bring up to
date, on a database you can read:

```sql
SELECT id, org_id, status, provider_subscription_id, reconcile_outcome, reconcile_checked_at
FROM billing_memberships
WHERE reconcile_outcome NOT IN ('changed', 'unchanged', 'out_of_order')
ORDER BY reconcile_checked_at DESC;
```

The columns hold the last check, which a webhook applied since may have
overtaken.

| `reconcile_outcome` | Meaning | What to do |
|---|---|---|
| `changed`, `unchanged` | The provider's state was applied, or was already what the row holds. | Nothing. |
| `subscription_not_found` | The provider answered `404`. | Look the subscription up in the provider's dashboard. Check that the key is for the account, and the mode (test or live), it was sold in. |
| `unknown_status` | The provider reports a status Kiln does not map. The warning names it. | Check the subscription in the provider's dashboard. |
| `erased_account` | The member's account was erased, so the state was not applied. | Make sure the subscription is canceled in the provider's dashboard ([When the member was erased](#when-the-member-was-erased)). |
| `out_of_order` | A newer event was already applied. | Nothing. |
| `other_subscription`, `comped_not_provider_managed` | The row changed while the provider was being asked: it holds another subscription now, or was comped. | Check in the provider's dashboard that the old subscription is not still billing. |
| `failed` | A provider error, or a write that failed. | Nothing if it clears within a few hours; otherwise read the warning in the server log. |

### Recover a paid checkout whose event was lost

You need read access to the database and access to the provider's dashboard.

1. List the checkout events the webhook sweeper gave up on:

   ```sql
   SELECT provider_event_id, status, error, inserted_at, gave_up_at
   FROM billing_webhook_events
   WHERE type = 'checkout.session.completed' AND gave_up_at IS NOT NULL
   ORDER BY gave_up_at DESC;
   ```

   You see one row per checkout Kiln recorded and never applied. A checkout
   whose event never reached Kiln (the endpoint was disabled, say) has no row:
   look for it among the failed deliveries in the provider's dashboard.
2. Fix the cause the `error` column names, if there is one.
3. Open the event (`evt_…`) in the provider's dashboard and resend it. Kiln
   then asks the provider for the subscription's current state and applies
   that, so a member who paid becomes `active` and one who has canceled since
   does not.
4. Run the query again. The event is no longer listed, because the new job
   clears `gave_up_at`. If it comes back, `error` says what failed
   ([The webhook sweeper](#the-webhook-sweeper)).

### Retention of recorded events

Every recorded event keeps the provider's payload, which carries the
customer's email, name and amounts. A daily job deletes the settled ones
once they are older than the retention period (#3303):

- **What is deleted:** events whose status is `processed` or `ignored` and
  that were received more than `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`
  days ago (30 by default, at least 7).
- **What is kept:** an event that is still `received`, `processing` or
  `failed`, one the sweeper gave up on, and one in a status this release
  doesn't know, whatever its age. Each is the
  record of an event that was never applied, so it stays until an operator
  resolves it ([The webhook sweeper](#the-webhook-sweeper)). Once a resend
  settles it, it is deleted with the rest when it is past the period.
- **When:** at 03:50 by default, `KILN_BILLING_WEBHOOK_PURGE_CRON`; `false`
  turns it off and events are then kept forever. It runs whether or not
  billing is configured, since events recorded before the credentials were
  cleared still hold customer data. The server logs
  `billing: purged N webhook events past retention` when it deletes any.

The period counts from when Kiln received the event. The floor of 7 days is
there because the recorded event is also what makes a provider's
redelivery a no-op: Stripe retries an event for up to 3 days, and a
redelivery that found no row would be processed again. An event resent from
the provider's dashboard after its row is gone is recorded and processed
again like a new one, and goes through the same ordering checks
([Late, repeated and foreign events](#late-repeated-and-foreign-events)), so
an older event does not undo a later change on a membership with an ordering
stamp.

The purge runs as the billing system actor and fails closed: if that actor
lost its grant on recorded events, the job fails with a `Forbidden` error
rather than deleting nothing and reporting success. Its delete action
(`:purge`) is closed to every person, platform admins included, and only
removes settled events.

> **Upgrading.** The first run after the upgrade deletes every settled event
> older than 30 days, which on a long-running instance can be most of the
> table. To keep them longer, set `KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS`
> (or `KILN_BILLING_WEBHOOK_PURGE_CRON=false`) before you upgrade. The job
> runs on a new Oban queue, `billing_maintenance`, which a node of the
> previous release does not poll.

### Organizations

The webhook's organization is resolved from the **event**, never from the request
host — a webhook arrives at whatever host the provider was configured with, and
trusting that would write memberships into the wrong site. Resolution goes:
event metadata (verified against the stored membership), then the subscription id,
then the customer id disambiguated by price. Nothing resolvable is acknowledged
and ignored rather than guessed.

What each outcome does to the event's row (its `status` and `error` columns in
`billing_webhook_events`):

| Outcome | Event status (`error`) | What happens next |
|---|---|---|
| Resolved | `processed` | Membership written. |
| Nothing we hold matches, or the customer's tiers can't be told apart | `ignored` (`unresolvable`) | Acknowledged, nothing written. A customer whose tiers can't be told apart also logs a warning ("… memberships match this customer and the event does not single one out; ignoring."). |
| Metadata names a `membership_id` whose stored row belongs to a different user than the metadata `user_id` | `ignored` (`metadata_mismatch`) | Nothing written, and the ladder **stops**: it does not fall through to the subscription or customer lookups, which could name a different row. Logged at warning. |
| A malformed identifier in the payload (a `membership_id` or `org_id` that is not a UUID) | `ignored` (`unresolvable`, unless the subscription or customer id still finds the row) | A retry cannot change it, so it is not retried. |
| A lookup that failed for a reason that is not the event's fault: a database fault, a timeout, a refused read | `failed` (the error, as Elixir prints it) | Oban retries (8 attempts, with backoff). A later attempt that succeeds settles the event as `processed`. |

Before this, a database fault during resolution was recorded as `ignored`,
which is final, so a payment event could be dropped by a blip.
A `metadata_mismatch` is a signature-verified event that contradicts our own
record, so treat a burst of them as worth investigating. An event that names a
different organization than the row it found cannot occur: the lookup is
filtered by that organization.

Because credentials are instance-wide, checkout stamps the organization onto both
the checkout session **and** the subscription it creates: session metadata does
not propagate to the subscription, and the subscription is what carries every
later event.

### Late, repeated and foreign events

Finding the membership row is not the same as knowing the event belongs to the
subscription that row holds. The provider delivers late and retries, and one row
can see two subscriptions over its life (a checkout abandoned, then retried and
paid). So once an event resolves, Kiln checks it before applying it. An event
that fails the check is acknowledged, nothing is written, and the event's row
is `ignored` with the reason in its `error` column:

| Reason | When | Notes |
|---|---|---|
| `other_subscription` | The membership is entitling (`active` or `past_due`) and holds a subscription id, and the event is about a different subscription. Also a row that does not entitle, in the cases under the list below, and a cancellation (`customer.subscription.deleted`) for a subscription other than the stored one, on any row. | Logged at warning. It can mean the provider is still billing a subscription this membership no longer holds: check the provider's dashboard. A cancellation for a different subscription never overwrites the stored subscription id. |
| `out_of_order` | The event is older than the last one applied to the **same** subscription. | Compared with the provider's `created` stamp, kept on the row. |
| `comped_not_provider_managed` | The membership is `comped`. | Every provider event for a comped row is ignored. A comp is therefore refused while the provider may still bill the row ([Comp a member](#comp-a-member)), but a membership comped before that check (1.12.0 and earlier) may still hold a live subscription: cancel it in the provider's dashboard, or the person stays billed. |

Details worth knowing:

- A row that does not entitle (`incomplete`, `canceled`) accepts a different
  subscription only in three cases: the row is `incomplete` (an abandoned
  checkout replaced by a paid one), the state was retrieved live at checkout (a
  canceled member resubscribing), or the event is strictly newer than the last
  one applied. A late, non-cancelling event for the old subscription of a
  `canceled` row is ignored (`other_subscription`), so it cannot revive access
  on a dead subscription. Ordering restarts with an admitted new subscription: a
  delayed event for it is not judged against the old one's stamp.
- An event with no subscription id, or an entitling row with no stored
  subscription id, is applied: there is nothing to compare, so the check fails
  open.
- A member who rejoins after a cancellation restarts the same row
  ([Choosing a tier you already hold](#choosing-a-tier-you-already-hold)),
  which drops the old subscription's id and keeps the stamp. The old
  subscription's late events still resolve to the row, by the membership id in
  their metadata, but a cancellation for it is ignored (`other_subscription`)
  and an event older than the stamp is `out_of_order`, so neither can cancel
  or revive the new checkout. Two gaps remain. A non-cancelling event for the
  old subscription created in the same second as the stamp is applied: the
  restarted row is `incomplete`, and the equal-stamp rule below protects only a
  `canceled` row. A row with no stamp, one that has had no provider event since
  1.12.0 (canceled only by an uncomp, say), applies any non-cancelling event
  for its old subscription after a restart.
- Events with an equal `created` stamp are applied, except that an event that
  would not cancel never revives a `canceled` row at the same stamp. The
  provider's stamp has one-second resolution, so two *different* events in the
  same second delivered in the wrong order remain a residual window.
- Checkout completion applies the state Kiln just retrieved from the provider,
  which is newer than any event: it is exempt from the ordering check, and the
  row is stamped with the checkout event's own `created` (the provider's clock,
  the same one later events carry), not the server's clock. A replayed checkout
  older than the stored stamp, for the same subscription, still applies but
  leaves the stamp where it was (#3159), so an event the stamp already outranks
  stays out of order.
- `invoice.payment_failed` carries its subscription id at
  `parent.subscription_details.subscription` on the newer Stripe API shape, and
  at `subscription` on the older one. Both are read.
- An event that carries no period end keeps the stored one while it is about
  the stored subscription (#3878). Before, it cleared the date, and the
  reconcile then no longer found the row.
- The check runs again inside the write transaction, under the row lock, so two
  workers racing on one membership cannot both pass. If the row moved and the
  event is now superseded, it settles as `ignored` as above. If the row moved but
  the event still applies, the write errors and Oban retries it (the event ends
  `failed` if every attempt does).
- Replaying an event that was already applied still appends a second `reconciled`
  audit row; the status does not change.

The stamp lives in a private column, `billing_memberships.last_provider_event_at`
(nullable; not in the API). It is added by an expand-only migration with no
config. A node still on the previous release simply does not stamp it, which only
makes ordering more permissive, so rolling back is safe.

### Find out why a billing event was ignored

The console does not list recorded provider events yet: `/editor/billing` holds
the credentials and the tiers only. Each event is a row in the
`billing_webhook_events` table, with its `status` and, when it was ignored or
failed, the reason in `error`. You need read access to the database.

1. In the provider's dashboard, open the event the member's payment produced
   and copy its id (`evt_…`). If you don't have it, skip to step 3 and look
   through the latest rows instead.
2. Connect to the database with `psql` (or your platform's database console).
3. Look the event up:

   ```sql
   SELECT provider_event_id, type, status, error
   FROM billing_webhook_events
   WHERE provider_event_id = 'evt_…'   -- or: WHERE status IN ('ignored', 'failed')
   ORDER BY inserted_at DESC
   LIMIT 50;
   ```

   You see one row per event. A subscription update that arrived after the
   cancellation it predates, for example, reads:

   ```text
    provider_event_id |             type              |  status   |    error
   -------------------+-------------------------------+-----------+--------------
    evt_…             | customer.subscription.updated | ignored   | out_of_order
    evt_…             | customer.subscription.deleted | processed |
   ```

   The row also has `membership_id` and `org_id` once the event resolved, and
   `inserted_at` and `processed_at`.

4. Read `error` against the tables above, and against the rest of the reasons:

   | `error` | Meaning |
   |---|---|
   | `unresolvable`, `metadata_mismatch` | The event names no membership Kiln holds, or contradicts the one it names ([Organizations](#organizations)). |
   | `other_subscription`, `out_of_order`, `comped_not_provider_managed` | The event was late, about another subscription, or for a comped member ([Late, repeated and foreign events](#late-repeated-and-foreign-events)). |
   | `not_active` | An `invoice.payment_failed` for a membership that is not `active`: only an active membership is moved to `past_due`. |
   | `not_a_subscription` | A `checkout.session.completed` whose checkout was not a subscription (a one-off payment), which no tier sells. |
   | `no_subscription_on_session`, `unknown_status`, `no_status` | The provider's object had no subscription, or no status or one Kiln does not map (`unknown_status` also logs a warning with the status). |

5. For a `failed` row, `error` holds the last attempt's error and the server
   log has a matching line, `billing webhook evt_… failed: …` (or `… raised: …`
   for an exception). Oban retries it (8 attempts, with backoff) and the row
   becomes `processed` when one succeeds. Once the attempts run out, the
   sweeper re-enqueues it, up to 3 times within 3 days of receipt, and then
   gives up on it and sets `gave_up_at`
   ([The webhook sweeper](#the-webhook-sweeper)).

What you can run into:

- **No row at all.** Kiln answered the delivery without recording it: billing
  was not configured, or
  [its secrets can't be read](#when-the-reconcile-cannot-read-its-credentials)
  (`404`; the second is logged), the signature did not verify (`400`), or the
  event type is not one of the four in [Webhook setup](#webhook-setup) (`200`,
  nothing recorded). The provider's dashboard shows the response code for each
  delivery.
- **A row stuck at `received`, `failed` or `processing`.** Its job has not
  run, ran out of attempts, or the worker died. The sweeper re-enqueues such a
  row at the first 10-minute sweep after it qualifies ([The webhook sweeper](#the-webhook-sweeper)
  has the thresholds), up to 3 times while the event is less than 3 days old. If `gave_up_at` is set, the sweeper has stopped: the server log
  has a `… was never processed and will not be retried …` line for it. Fix
  the cause, then resend the event from the provider's dashboard, which
  re-enqueues a `received` or `failed` row, and a `processing` one once its
  claim is more than 10 minutes old.
- **The row is gone.** A `processed` or `ignored` event is deleted once it is
  older than the retention period, 30 days by default
  ([Retention of recorded events](#retention-of-recorded-events)). The
  provider's dashboard still has the event. Unsettled and given-up events
  are never deleted by the purge.

### When the member was erased

Erasing an account cancels its paid memberships in Kiln, drops their provider
customer and subscription ids, and clears the audiences on every one of its
site memberships ([Data flows](data-flows.md#subject-rights-workflows)). It
does not cancel the subscription at the provider: do that in the provider's
dashboard, or the person stays billed.

Until you do, the provider keeps sending that subscription's events (a renewal
each period, say), and the event still finds the membership through the
metadata checkout stamped on the subscription. Kiln acknowledges the event
(`200`), records it as processed, and changes nothing (#2774): the membership
stays `canceled` with no provider ids, no entitlement event is recorded, no
`membership.activated` or `membership.canceled` webhook is sent, and no
audience or newsletter segment is granted. An admin's uncomp that reaches an erased
account's membership is the same no-op. Before this, a renewal set the
membership `active` again and re-sent `membership.activated` for the erased
person.

A webhook and an erasure of the same person can no longer deadlock: a
membership transition now locks the account's row before the membership row,
the order erasure uses.

## Webhook events

A site can tell another system when a membership starts or stops granting
access: subscribe a [webhook endpoint](webhooks.md) to
`membership.activated` and `membership.canceled` at `/editor/webhooks`. That is
enough to provision a hosted account for a paying customer, add them to a CRM,
or revoke either, without that system talking to the payment provider.

The events follow **access**, not every status change:

| Transition | Event |
|------------|-------|
| `incomplete` or `canceled` → `active`, or any status but `comped` → `comped` | `membership.activated` |
| `active`, `past_due` or `comped` → `canceled` | `membership.canceled` |
| `active` → `active` (a renewal), `active` ↔ `past_due` (dunning) | none |
| `incomplete` → `canceled` (an abandoned checkout) | none |

`past_due` still grants access, so a failing card is not a cancellation; the
provider giving up on it is.

```jsonc
// POST to your endpoint, membership.activated
{
  "event": "membership.activated",
  "data": {
    "event_id": "…",          // the audit row for this transition — dedupe on it
    "membership_id": "…", "org_id": "…",
    "user_id": "…", "email": "member@example.com",
    "tier": { "id": "…", "slug": "hosted-starter", "name": "Hosted Starter", "audience": "members" },
    "status": "active", "previous_status": "incomplete",
    "occurred_at": "2026-09-18T12:00:00Z",
    "activated_at": "2026-09-18T12:00:00Z", "canceled_at": null,
    "current_period_end": "2026-10-18T12:00:00Z"
  }
}
```

`canceled_at` is when the membership last stopped granting access. A member
who lapses, rejoins and lapses again reports the second date, and a repeated
cancellation of a membership that is already canceled (a duplicate provider
event, or removing the comp from a canceled row) leaves it unchanged. Before
1.15 it kept the first cancellation. A rejoined, active membership
still carries the earlier `canceled_at` until it is canceled again;
`activated_at` keeps the first activation. `activated_at` is when the
membership first granted access, by payment or by comp: a member who was only
ever comped reports the time of the comp. In 1.15.0 and earlier it was set
only by a payment, so a comp sent `null`, and a membership comped before the upgrade
still has `null`. `previous_status` is the status the
row really had: comping a canceled member reports `"canceled"`.

**The event cannot be lost to a crash.** It is enqueued inside the same
transaction that grants or revokes the access, and delivered after that
commits, with retries. Content events make the opposite trade (see
`KilnCMS.Billing.MembershipWebhooks` for why). A redelivery carries the same
`event_id`, so a receiver that acts on it (creating an account, say) should
ignore an `event_id` it has already handled.

**The payload carries the member's email.** It is read when the event is
delivered, never stored in the job queue, but the webhook delivery log keeps
each payload for its retention window (30 days by default) so it can be
redelivered. GDPR erasure does not rewrite that log, and erasing a member
sends no `membership.canceled`: erasure ends the membership locally without
going through a transition.

## The member journey

| Page | Who | What |
|---|---|---|
| `/membership` | anyone | The tiers on sale. Where the paywall CTA points. |
| `/account` | any signed-in user | Current membership, status, renewal date, "Manage billing", data export. |

A reader who isn't signed in and chooses a tier is sent to `/register` with
"Create an account to continue." Registration is the identity step and is kept
apart from payment. Registering does not sign anyone in: the page says "Check
your email - we have sent instructions for what to do next." and sends the
reader to `/sign-in`, whether or not the address already had an account. The
reader confirms their address from the email, signs in, and lands on `/account`
rather than the site root (an editor or admin lands on the console). From
there they open `/membership` and choose the tier again: the tier picked before
registering is kept in the session (`:join_tier`), but nothing reads it back
yet, so checkout does not resume on its own. On a site that
[holds sign-ups for approval](account-administration.md#approving-registrations),
checkout is refused until an admin approves the account: the member goes back
to `/account` with "Your registration on this site hasn't been approved, so
you can't join yet." If the site's registration settings can't be read at that
moment, checkout fails closed and sends the member back to `/membership` with
"We couldn't check your registration on this site just now. Please try
again." Nothing is created and the payment provider is never called, so the
member can simply try again
([Paying is not a way in](account-administration.md#paying-is-not-a-way-in)). A site that
[closed registration](account-administration.md#close-registration-on-a-site)
takes no new account at all, and refuses checkout for an account that has no
access there yet.

Both money-handling controls are ordinary form posts to
`KilnCMSWeb.BillingController`, not LiveView events: each ends on a
provider-hosted page on another origin, which a LiveView cannot navigate to. They
work with JavaScript disabled and survive a dropped socket.

Return URLs are built from the **request's** host, so a member on a
custom-domain site returns to that domain — otherwise their session cookie
wouldn't be there.

### Choosing a tier you already hold

On `/membership`, a tier the reader already holds (`active`, `past_due` or
`comped`) is marked **Your plan** and offers **Manage membership** instead of
**Join**. A **Join** pressed anyway, from a page opened before the membership
went live or from a second tab, does not start a second checkout and does not
touch the membership. Nothing is sent to the provider, so the member cannot be
billed twice, and their audience and audit trail are left alone. Instead the
member is sent to `/account` with the notice "You already have this
membership." The account page has the **Manage billing** button, which opens
the provider's billing portal for a billed member.

Only an `incomplete` or `canceled` membership restarts: its status goes back to
`incomplete` and the member gets a fresh checkout. Restarting a `canceled`
membership drops the old subscription's id, its period end and its "cancel at
period end" flag, which describe a subscription that is over, so the old
subscription's late events can no longer act on the new checkout
([Late, repeated and foreign events](#late-repeated-and-foreign-events)).
Restarting an `incomplete` one keeps them: that subscription is the checkout
still in progress (a payment challenge, say), and it can still be paid. Either
way the provider customer id stays, and the new checkout reuses it, so the
member is not duplicated at the provider and **Manage billing** keeps
working. Before this guard, a second
click on a live membership reset it to `incomplete`, which dropped the audience
until the webhook restored it (#2747). The guard is part of the `:start` action
itself (an `upsert_condition` on the row's status), so a second browser tab
racing the first is covered too. Calling `Billing.start_membership/2` on a live
row returns that row unchanged, with `upsert_skipped` set in its metadata
(`Ash.Resource.get_metadata(row, :upsert_skipped)`), instead of an error.

### Coming back from checkout

The member may land on `/account` before the provider's webhook arrives. When the
membership is still incomplete, the checkout session is retrieved server-side and
applied through the same path the webhook uses — but only after verifying the
session's metadata names *that* user. The session id comes from the query string
and is therefore attacker-suppliable; nothing is ever granted from the query
parameters themselves. The webhook remains the durable path; this only removes
the "activating…" wait.

## Reading gated content

The audience a reader holds is resolved **per organization**, from their
`OrgMembership` for the site being served:

| Reader | Result |
|---|---|
| member of this org (an active membership) | that membership's audiences |
| registration on this org awaiting approval, or rejected (#2251) | `[]`, whatever the row holds |
| member elsewhere, none here | `[]` — **fail-closed** |
| an erased account (#2774) | `[]` on every site, whatever its rows hold |
| no memberships at all | `[]` |
| anonymous | `[]`, with no database lookup |

Fail-closed matters because the organization is resolved from a
**client-controlled host**. Falling back to the global column for a foreign org
would let a member of one site read another's gated content by switching hosts —
the same reasoning the editorial scope axes already use.

On a site that [requires registration approval](account-administration.md#approving-registrations),
checkout is refused for an account not let in there yet, and the recompute
below creates no viewer membership for one: paying is not a way past the
queue ([Paying is not a way in](account-administration.md#paying-is-not-a-way-in)).

### The removed `User.audiences` fallback

Until 1.0, an account with no memberships at all read the global
`User.audiences` column on every org. 0.12 deprecated that fallback (#1538) and
1.0 removed it (#1543). An account still relying on it is moved onto a
membership on the default organization carrying its audiences and standing
role (and any live temporary role, with its expiry) — what the fallback granted
there — by `KilnCMS.Accounts.LegacyAudiencesWorker`, a background job queued on
every boot. Until the job has run, such an account reads only public content:
fail-closed, never wider. It is the same step the first paid membership and the
console's audience checkboxes take (below), and `mix kiln.deprecations
--migrate-audiences` runs it by hand; run that on 0.12 before upgrading and
there is no gap at all. `mix kiln.deprecations` lists any account left.
An erased account is neither listed nor moved, whatever its row still holds
(#3010): it reads nothing gated, and a membership for it would be refused.
From 1.18.1 neither is an account that an admin removed from a site: it is not
one from before 1.0. Removing its last membership empties the column, and the
job empties what an earlier release left there.

The column itself is kept. No access decision reads it, but it is the only
record of what a legacy account held, and billing still writes the
cross-organization union there. 2.0 may drop it.

### The first paid membership

The recompute gives a buyer a `:viewer` membership on each org they have paid on
and hold none for. A reader is not an author, so the paid membership never
raises a tier. It must not lower one either, and for an account with **no
memberships at all** it would: that account's first membership makes it
affiliated, which ends its standing-role tier on the default org. A legacy editor
buying on the default org would become a `:viewer` there; buying on another org
would leave it with no tier on the default org.

So before an account's first membership, the recompute gives it a default-org
membership carrying its standing `User.role`, any live temporary role with its
expiry, and its `User.audiences`. That is what it held on the default org before
it had a membership, so nothing it holds there changes, apart from the billing rule
above: a tier-claimed audience on that membership still lasts only as long as
something entitles it. The paid `:viewer` membership follows. The console's
audience checkboxes take the same step (below); both call
`KilnCMS.Accounts.LegacyAffiliation`. Each membership write is an upsert that
leaves an existing row alone, so two recomputes racing for one account write one
row per org (#1649).

### Editing audiences from the console

The audience checkboxes on `/editor/accounts/:id` edit the account's
`OrgMembership` for the site the page is served from, which is the value the
table above reads. They never write the global `User.audiences` column. Before
0.12 they wrote only that column, so for any account holding a membership they
saved and changed nothing (#1646).

The boxes show the audiences **stored** on that membership, and **Save
audiences** writes exactly the ticked ones. For an active member that is also
what it reads. A registration that is waiting for approval or was rejected
reads nothing gated whatever is ticked (the table above), but the audiences you
tick are kept on its registration and take effect when it is approved; the note
under the heading says which case you are looking at. The Registrations queue
shows them on the waiting row ("Approving also grants: member"), and they keep
an unconfirmed applicant's account from being erased if the site
[erases unconfirmed applicants it rejects](account-administration.md#erase-unconfirmed-applicants-you-reject)
(#3396, #3397). On 1.9.0 to 1.12.1 the
boxes showed such a registration with every box clear, so a save of the panel
removed what an earlier save had stored (#2783). If you saved that panel for
a waiting or rejected registration on one of those releases, open the account
again and re-tick what is missing: Kiln keeps no record of an audience edit on
its own to restore it from, though audiences a paid membership manages return
on that membership's next billing change.

An account with no membership on that site gets one on the first save
(`KilnCMS.Accounts.SiteAudiences`), with the tier it already holds there, so
gaining a membership changes what it reads and nothing else:

| Account | Membership created |
|---|---|
| no memberships at all, edited on the default org | its standing `User.role`, plus any live temporary role with its expiry |
| no memberships at all, edited on another org | first a default-org membership carrying its standing role, any live temporary role and `User.audiences` (the same step billing takes, above), then a `:viewer` membership here |
| member of other orgs, none here | a `:viewer` membership here |

The extra default-org write in the middle row is there because an account's
first membership anywhere makes it *affiliated*, and an affiliated account holds
nothing on an org it is not a member of. Without it, a legacy editor given
audiences on a second site would lose its editor tier on the default one. What
still changes, on purpose: once the account holds a membership, the global
column stops granting it anything on the sites it is not a member of.

Only platform admins may make these writes: they go through `OrgMembership`'s
own actions and policies, which admit platform admins only, as `/editor/team`
does. The billing rule above still applies to the membership: a tick on an
audience some tier has claimed lasts until the next recompute.

## The paywall

A gated document no longer 404s for a reader who isn't entitled to it. Instead the
public site serves a **teaser**: the title, a summary, and a link to the plans.

The summary is `excerpt || seo_description` and nothing more. It is never
synthesised from the document body — doing so would mean fetching the block tree
for a reader who may not read it, and the whole safety argument rests on never
doing that. Note `excerpt` is opt-in per content type (present on posts and
entries, **absent on pages**), so a gated page teases on its title and SEO
description alone.

### How the block tree is kept out

Three layers, only the third of which is a guarantee:

1. The teaser read *requires* a non-public audience, so it can never stand in for
   the entitled lookup.
2. Its `select` omits `blocks`, so the column is never fetched.
3. The record is projected onto `KilnCMSWeb.Teaser` — a struct with **no `blocks`
   field** — before it reaches the template. Even if someone later widened the
   select, the template could not render a block.

### Caching

Gated URLs are `private, no-store` with `Vary: Cookie`, for **both** the teaser
and the entitled member's render. The public delivery headers are
`public, max-age=60`, so without this a CDN would happily serve one member's
gated page to every anonymous visitor.

The in-process payload cache is the **anonymous, public-only** shape. Readers with
audiences bypass it entirely rather than the key gaining an audience component:
the key is a string, so correctness would depend on canonically serialising a
*set*, and any slip there serves gated content to the wrong people. Bypassing
makes that class of bug unreachable, at the cost of one query per gated page view.

### Search engines

Both the teaser and the entitled render emit `isAccessibleForFree: false` and a
`hasPart` marking the gated region. They must agree: a crawler and a subscriber
being told different things about the same URL is the cloaking signal search
engines penalise. The canonical URL stays the document's own — never the join
page.

Gated posts appear on the blog index with a "Members" badge. They always did
appear (the index filters on publish state alone); before the paywall their links
simply 404'd.

### What stays strict

The headless surfaces are unchanged. The JSON and GraphQL APIs never serve a
teaser, and the delivery `audiences` argument is **hidden from the GraphQL schema**
— otherwise an anonymous client could request gated content directly. Gated
content over headless still requires a bearer token or API key on an entitled
account. Sitemaps, `llms.txt`, feeds, related content, SEO link suggestions and
the optional Meilisearch index (#1006) all remain public-only — gating a document
removes it from the index, not merely from future updates.

## Member-only newsletters

Each tier gets an auto-maintained newsletter segment whose membership tracks
active paid memberships. It is the **only** kind of segment that may receive
gated content: a hand-built segment is refused even if an admin labels it with
the same audience, because that label has never been an access boundary.

Consent and entitlement stay separate bits — the sync writes only list membership,
never `Subscriber.status` — so a member can unsubscribe from email while keeping
full content access, and canceling a subscription doesn't withdraw their consent
record.

A new member lands **pending**, not subscribed: paying for access is not consent
to marketing email. Only a confirmed address is ever added to a list. See
[Newsletter](newsletter.md#member-only-newsletters-phase-2) for the details and
for how to change that default.

## Security notes

- Card data never touches Kiln. Both money-handling calls return a
  provider-hosted URL that the member is redirected to.
- Secrets are never returned by any API read: the encrypted columns are
  `sensitive?` and not writable from input, and the provider-config column holds
  only a pointer (a variable name or a path), never key material.
- Payment credentials are purged by the staging scrub, so a production clone
  cannot act on a real provider account.

## See also

- [Newsletter](newsletter.md) — subscribers, segments and sending
- [Granular RBAC](granular-rbac.md) — how audiences differ from editorial roles
- [Data flows](data-flows.md) — what personal data is stored, and subprocessors
- [Extending content](extending-content.md) — the delivery reads the paywall widens
