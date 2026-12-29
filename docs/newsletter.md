# Newsletter (Phase 1)

Send a published post to a segment of opted-in subscribers, using Kiln's
built-in MTA (`KilnCMS.Mail`) — no external email service. This is the first
phase of the "publishing → newsletter → membership" work
([issue #337](https://github.com/The-Verscienta/kiln_cms/issues/337)).

Phase 1 covers subscriber management, segments, double opt-in, manual
"send this post as a newsletter", and unsubscribe. Auto-send-on-publish shipped
alongside it as an automation rule (#376, documented below). Member-only
newsletters — sending gated content to paying members — arrived with Phase 2; see
[Paid memberships](memberships.md).

## What it does

- **Subscribers** (`KilnCMS.Newsletter.Subscriber`) — external email addresses
  with no login, distinct from `Accounts.User`. Double opt-in: `:subscribe`
  creates a `:pending` subscriber and mails them a confirmation link
  (`KilnCMS.Newsletter.Changes.SendConfirmationEmail`, queued on the `:mail`
  queue like every other outbound message); clicking it flips them to
  `:confirmed`. Only confirmed subscribers are mailed.
- **Segments** (`KilnCMS.Newsletter.Segment`) — named groups of subscribers (the
  "send to audience X" axis). A segment may optionally reference a consumer
  `audience` as a label; it is **not** an access boundary. Membership lives in a
  join table, not in `KilnCMS.CMS.Audiences` (which is a compile-time read-axis).
- **Campaign ledger** (`KilnCMS.Newsletter.NewsletterSend`) — one row per send,
  with per-recipient `sent_count` / `failed_count` / `skipped_count`, viewable in
  the admin.
- **Delivery** — the email body is the immutable, already-fired `:web` artifact
  of the post (the same output public delivery serves, never the live tree).
  Sending reuses the mail pipeline's DKIM signing, permanent-bounce suppression,
  greylist-aware retry, and per-attempt timeout.

## Gated content is refused — with exactly one exception

`send_as_newsletter/2` sends a document that is **published** and either
world-readable (`audience: :public`), or gated to precisely the audience the
target segment is entitled to by its **paid membership tier** (#337 Phase 2).
Anything else returns `{:error, :gated}` / `{:error, :not_published}` and nothing
is sent.

The exception is deliberately narrow:

| Target | Gated content? |
|---|---|
| A **tier-backed** segment whose tier grants that exact audience | **sent** |
| A tier-backed segment for a *different* audience | refused |
| A **hand-built** segment — even one labelled with that audience | refused |
| A segment whose audience is [no longer configured](memberships.md#remove-an-audience) | refused |
| No segment (every confirmed subscriber) | refused |

A hand-built segment's `audience` attribute is a **label and not an access
boundary** — it grants nothing, and setting it must never widen a gated blast to
a list an admin curated by hand. Only `managed_by: :tier` segments, whose
membership is maintained from active paid memberships, can receive members-only
content.

The admin post picker lists a gated post only when some tier-backed segment could
legally receive it; the server-side guard is the real boundary.

## Sending

Admin UI: **`/editor/newsletter`** — manage segments and subscribers, pick a
published post + segment, and send. Campaign history shows delivery counts.

Programmatically:

```elixir
{:ok, post} = KilnCMS.CMS.get_post(id)

KilnCMS.Newsletter.send_as_newsletter(post,
  segment_id: segment_id,   # omit to send to every confirmed subscriber
  subject: "This week at Kiln",  # defaults to the post title
  actor: admin
)
```

The call validates, records a `NewsletterSend`, and enqueues the fan-out worker;
delivery happens asynchronously.

## Find a subscriber

You need the admin tier on the site: a site admin, or a platform admin. The
page is admin-only, and so is the list behind it.

1. Open **Newsletter** (`/editor/newsletter`). Under **Subscribers** you see
   the 50 most recently added subscribers, newest first.
2. To see older ones, click **Load more** under the list. It adds the next
   50 and goes away once there are no more.
3. To find one address, type any part of it in **Search subscribers by
   email**. The list narrows as you type: `ada`, `ADA` and `@example.org` all
   find `Ada@Example.org`. The search covers every subscriber on the site, not
   only the ones already shown, and **Load more** pages through the matches
   the same way.
4. To list everyone again, clear the search box.

If nothing matches, the page says *No subscribers match “…”.* with what you
typed. The search box takes up to 255 characters.

Adding, confirming or removing a subscriber reloads the list from its first
page and keeps your search.

For code, the same list is `KilnCMS.Newsletter.search_subscribers/2` (the
`:admin_list` read action on `KilnCMS.Newsletter.Subscriber`): an optional
`query`, newest first, keyset-paged with 50 to a page by default. It is not
exposed through JSON:API or GraphQL.

```elixir
{:ok, %{results: subscribers, more?: more?}} =
  KilnCMS.Newsletter.search_subscribers("example.org",
    actor: admin,
    tenant: org,
    page: [limit: 50]
  )

# The next page starts after the last row of this one.
KilnCMS.Newsletter.search_subscribers("example.org",
  actor: admin,
  tenant: org,
  page: [limit: 50, after: List.last(subscribers).__metadata__.keyset]
)
```

Only a site admin is admitted. An editor, a viewer, an anonymous caller and the
newsletter system actor (`Newsletter.system/0`) get an empty page, not an
error; pass `authorize_with: :error` to get `Ash.Error.Forbidden` instead. A
call with no `tenant` is refused.

## Delete a segment

You need the admin tier on the site.

1. Open **Newsletter** (`/editor/newsletter`). Under **Segments**, find the
   segment's row.
2. Click the trash icon on that row (screen readers announce it as **Delete
   segment** and the segment's name).
3. Confirm **Delete this segment? Campaigns can no longer target it; its
   subscribers stay subscribed. A campaign queued to it that hasn't gone out
   yet won't be sent.** You see "Segment deleted." and the row is gone.

What deleting does:

- Its memberships go with it. The subscribers themselves stay on the list,
  with the same status, and still get campaigns sent to every confirmed
  subscriber or to another segment they are in.
- The segment is gone from the send form's segment picker.
- A campaign queued to it that hasn't gone out yet is not sent. It is marked
  `failed` in the campaign history and mails nobody; it never falls back to
  every confirmed subscriber (#3586). See
  [Read the campaign history](#read-the-campaign-history).
- Campaigns already sent to it stay in the campaign history with their
  counts, and their **Segment** column reads *name* **(deleted segment)**.
  A campaign sent before 1.15 recorded no segment name, so once its
  segment is gone it reads **All**, the same as a campaign sent to every
  confirmed subscriber.

A segment maintained by a membership tier (see
[Member-only newsletters](#member-only-newsletters-phase-2)) can't be deleted
by hand. Its row has no delete button; it reads **Follows its membership
tier** instead (screen readers hear "This segment follows its membership tier
and can't be deleted here."). It goes away with its tier: deleting the tier on
**Billing** (`/editor/billing`) asks **Delete this tier? Retiring it is
usually safer than deleting. A newsletter campaign queued to its segment that
hasn't gone out yet won't be sent.**, and a campaign queued to the tier's
segment is then failed the same way.

Right after upgrading to 1.15, let campaigns that were
already queued go out before deleting a segment or a tier: a campaign queued
before the upgrade has no segment name recorded, and is still sent to every
confirmed subscriber if its segment is deleted first. Wait until no campaign
in the history reads `pending`.

## Delivery pipeline

1. `KilnCMS.Newsletter.SendWorker` (queue `:newsletter`) resolves the confirmed
   subscribers for the segment, enqueues one `MailWorker` per recipient, and
   stamps `total_recipients` from the jobs the campaign holds. A campaign records its segment's name when it
   is sent (`segment_name`); if the worker finds the name but the segment has
   been deleted, it marks the campaign `failed` through `:mark_segment_gone`,
   with `failure_reason` `"segment_deleted"`, and resolves nobody. If a
   retried fan-out had already queued part of the segment's mail, that mail
   still goes out and the reason is `"segment_deleted_partway"`.
2. `KilnCMS.Newsletter.MailWorker` (queue `:newsletter`) rebuilds the email from
   the fired `:web` artifact, adds the `List-Unsubscribe` / `List-Unsubscribe-Post`
   headers (RFC 8058 one-click) and footer, and delivers via
   `KilnCMS.Mail.deliver_for_worker/2`. It skips a subscriber who unsubscribed,
   was erased, or whose address hard-bounced between fan-out and delivery, and
   counts the skip in `skipped_count`.

### Read the campaign history

On `/editor/newsletter`, the campaign history table (**Recent campaigns**)
lists the 25 most recent campaigns, newest first, with **When**, **Subject**,
**Segment**, **Status**, **Sent**, **Failed** and **Skipped** columns. The
**Segment** column reads:

- the segment's name, while the segment exists;
- *name* **(deleted segment)**, when the segment has since been deleted;
- **All**, for a campaign sent to every confirmed subscriber, and for a
  campaign sent before 1.15 whose segment has since been deleted.

**Status** is `pending` until the fan-out runs, then `sending` and `sent`
(fully queued for delivery). A `failed` campaign whose segment was deleted
says why under its status:

- **Not sent: its segment was deleted.** Nobody was mailed.
- **Stopped part-way: its segment was deleted.** The fan-out had queued part
  of the segment's mail before it stopped, and that mail still goes out; the
  **Sent** and **Failed** columns count it.

Before 1.15, a campaign whose segment was deleted before it went out was
sent to every confirmed subscriber, and its row reads **All**. If you deleted a
segment or a membership tier while a campaign to it was waiting, compare the
**Sent** total of that campaign with the size of the segment you meant.

### Read a campaign's counts

On `/editor/newsletter`, the campaign history table has a **Sent** column,
shown as `sent_count/total_recipients`, a **Failed** column
(`failed_count`) and a **Skipped** column (`skipped_count`). The **Subscribers** heading counts every confirmed
subscriber on the site, not only those in the list below it, which shows the
newest 50 and loads 50 more each time you click **Load more**.

Each recipient lands in one of the three counts once delivery is settled:

- **Sent**: the relay accepted the message.
- **Failed**: the relay rejected it permanently; or the post has no fired
  `:web` artifact to send; or the eighth and last attempt still failed (a
  recipient's mail server down for the whole retry window of about 15 hours,
  a greylist that never lifts, a relay that never answers, or the attempt
  running past its 60-second ceiling). For the last case the log has a
  warning, `Newsletter.MailWorker gave up after 8 attempts: (reason)`, naming
  the campaign and subscriber ids, and the job ends cancelled with the same
  reason.
- **Skipped**: the subscriber unsubscribed, was erased, or had their address
  suppressed after a hard bounce between fan-out and their delivery. They were
  not mailed, and it is not a failure.

Earlier attempts retry without moving any count, so the three can sit below
the total while retries are still pending. Once they are done, **Sent**,
**Failed** and **Skipped** add up to the total. That holds when the fan-out
itself was retried too: the total is the number of mail jobs the campaign
holds, counted once the fan-out is done, so a subscriber who left between the
two runs is counted (as skipped) and one who confirmed in between is added
with their new job (#3685).

Before 1.13, a recipient whose every attempt failed transiently was counted
nowhere, so a campaign could stay short of its total for good (#2755). Before
1.15, which added **Skipped** (#3366), skipped recipients were counted
nowhere either: campaigns sent before that upgrade show 0 skipped and keep
their old gap. Campaigns sent before an upgrade keep their old counts.

Newsletter delivery runs on a **dedicated `:newsletter` Oban queue** so a large
blast can't starve transactional `:mail` (auth, workflow notices). This raises
total worker concurrency to ~37 — size `POOL_SIZE` accordingly in production
(see `config/runtime.exs`).

## Public endpoints

All rate-limited on the `:form` bucket. Sign-up and unsubscribe are CSRF-free
(`:public_form` pipeline); confirmation runs under the ordinary browser pipeline
(session + CSRF) because only a person ever posts to it.

- `POST /newsletter/subscribe` — anonymous sign-up (`email`, optional `name`).
- `GET  /newsletter/confirm/:token` — the emailed link: a one-button page that
  **changes nothing**.
- `POST /newsletter/confirm/:token` — double-opt-in confirmation (that button).
- `GET  /newsletter/unsubscribe/:token` — unsubscribe (footer link): a
  one-button page that changes nothing.
- `POST /newsletter/unsubscribe/:token` — the unsubscribe itself, and the RFC
  8058 one-click target.

**No GET changes a subscription** (#1664). Mail security scanners and link
prefetchers follow the links in a message before — or without — the reader ever
opening it. A GET that confirmed would let one complete a double opt-in nobody
clicked, and a GET that unsubscribed would drop readers who never asked to go.
Confirmation links mailed before this change still work: they open the page,
one click from done.

Everything but sign-up is authorized by an opaque per-subscriber token rather
than a session. Sign-up needs no authorization because it can only ever produce
a `:pending` row, which receives nothing until the address owner clicks the link
mailed to them.

### Repeat sign-ups and the confirmation mail

Signing up again with an address that is still waiting for confirmation mails
the link again, because people lose the first one. Each address has a cooldown
on that mail, per site (#2500):

- at most **one confirmation mail per ten minutes**, and
- at most **three a day**.

Across every site of the deployment together, one address also gets at most
**five confirmation mails a day** (`KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY`), so
a deployment of many sites does not mail one inbox three times a day from each
of them.

A sign-up inside the cooldown still succeeds and gets the same "check your
inbox" page. Only the mail is withheld, so the page doesn't reveal whether the
address is waiting for confirmation. Any earlier mail's link still works,
because a repeat sign-up never changes the token it carries. Without the
cooldown, someone rotating IP addresses (past the `:form` bucket) could make
the site mail an inbox that never asked for it, and harm the site's sender
reputation.

The cooldown counts mailboxes, not spellings. Case, a `+tag`, a trailing dot
on the domain and, for `gmail.com` and `googlemail.com`, dots in the part
before the `@` are all ignored, and `googlemail.com` counts as `gmail.com`:
`Name+tag@example.com`, `name@example.com.` and `name@example.com` share one
budget, and so do `na.me@googlemail.com` and `name@gmail.com`. Each is still
its own subscriber row, stored as it was typed, and a variant's mail confirms
the variant, not the plain address. Dots count on every other domain, where
`a.b@` and `ab@` can be two people. An administrator adding a subscriber at
`/editor/newsletter` is not subject to the cooldown or to the ceilings below,
so that is the way to get someone a fresh link inside it.

A withheld mail is logged without the address ("Withheld a newsletter
confirmation mail"): at `info` level inside the ten minutes, and at `warning`
once the site's three or the deployment's five for the day are spent. The
windows are fixed and line up with the database's clock
(`KilnCMS.Accounts.ThrottleStore`). So two mails can go out seconds apart
across a ten-minute boundary, and up to six around midnight UTC. The two
per-site limits are not configurable. See
`KilnCMS.Newsletter.ConfirmationThrottle`.

### Hourly ceilings on confirmation mail

Past the address's own budget, confirmation mail counts against two hourly
ceilings (`KilnCMS.Mail.AnonymousCeiling`):

| Ceiling | Default | Set with |
|---------|---------|----------|
| Per site, an hour | 300 | `KILN_ANONYMOUS_MAIL_SITE_HOURLY` |
| Across every site, an hour | 10,000 | `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY` |

Form autoresponders have ceilings of the same size, counted separately: a busy
contact form never uses up newsletter confirmations, or the other way round
([Autoresponder](forms.md#autoresponder-468)).

The checks run in this order, each only once the one before it lets the mail
through: the site's ten-minute and day limits, the day across sites, the
site's hourly ceiling, the deployment's hourly ceiling. Past any of them the
mail is withheld and nothing else changes: the visitor sees the same "check
your inbox" page, the subscriber row is stored as it would have been, and its
token stays the same. A later sign-up with the same address, once the window
has turned, mails the link from that original token. When a later check
withholds the mail, the units the earlier ones charged are handed back, so
the address's owner is not short a mail for one that never went.

The hour is a clock hour by the database's clock: a full ceiling lets mail
through again on the hour. A full ceiling withholds every confirmation it
covers, a real reader's included, until then, and the deployment-wide pool is
shared by every site. A refund goes to the window current when it is made,
which after the window turns is not the one the unit came from. When the
database cannot be reached the counts are kept on each node instead, so the
ceilings hold per node.

The five a day across sites works the same way: five sign-ups for one address
on any of the deployment's sites withhold that address's confirmation mail on
every site for the rest of the day. How long a sign-up request takes can vary
with how many sign-ups that address had recently; it never varies with
whether the address is pending, confirmed or unsubscribed, because every
sign-up is charged the same way and nothing is refunded by status.

**What an operator sees.** A ceiling that withholds mail logs a warning with
the site's id and the limit, at most once a minute per node for each ceiling:

```text
Withheld a newsletter confirmation mail from site 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4: the per-site ceiling of 300 an hour is reached. Further mail of this kind is withheld until the hour turns; this is logged at most once a minute.
```

Every withheld mail, at any of the steps, also emits the telemetry event
`[:kiln_cms, :anonymous_mail, :withheld]`; see
[Mail withheld from anonymous requests](observability.md#mail-withheld-from-anonymous-requests).
Nothing appears in the editor, and the visitor is not told. If a legitimate
campaign drives more sign-ups an hour than the ceiling, raise
`KILN_ANONYMOUS_MAIL_SITE_HOURLY` ([environment variables](environment-variables.md#mail-a-visitor-can-make-kiln-send)).

### A sign-up on a page

Insert a **Newsletter sign-up** block in the editor and the page carries an
email sign-up form. It takes an optional heading and intro line, the button
label (default "Subscribe"), and a switch to ask for a name as well. It posts
to `/newsletter/subscribe` with the honeypot below, so everything in the next
section applies: double opt-in, and the same page for every outcome. A
subscriber joins the site that served the page.

The block's own labels (**Name**, **Email**, the honeypot's hint) are in the
article's language, the one its `<article lang>` declares, even when that
differs from the reader's `<html lang>`. On a multilingual site the form also posts under that
language's prefix, the default language's included: an English page posts to
`/en/newsletter/subscribe`, a French one to `/fr/newsletter/subscribe`, so the
"check your inbox" page answers in the language the visitor was reading. An
unprefixed post would take its language from the visitor's session instead. A
single-language site, the editor previews and the fired `web` HTML keep the
bare `/newsletter/subscribe`. If a theme stylesheet or an analytics rule
matches the form by its `action`, match the `.kiln-newsletter-signup` class
instead.

Use this block, not a *Form* block, for a sign-up. A form built under Forms
stores its submissions in the forms inbox, and they never reach the
subscriber list.

Headless frontends get the block on the `json` surface as
`{"_type": "newsletter_signup", "heading", "intro", "button_label",
"collect_name", "action", "honeypot_field"}`. `action` is relative, so post to
it on your Kiln host. The fired `web` HTML is the finished form with a
relative `action`. Served from another origin, it needs the action pointed at
Kiln.

### Signing up

Post `email` (and optionally `name`) to `/newsletter/subscribe`, or to
`/<locale>/newsletter/subscribe` for the result page in that language. Include the
shared honeypot input (`KilnCMS.Forms.honeypot_field/0` — `website`), which
public form submissions already use; filling it yields a fake success.

```html
<form method="post" action="/newsletter/subscribe">
  <input type="email" name="email" required />
  <input type="text" name="website" tabindex="-1" autocomplete="off" hidden />
  <button type="submit">Subscribe</button>
</form>
```

**Every outcome renders the same "check your inbox" page** — new address,
already confirmed, or previously unsubscribed. Otherwise the endpoint would
answer "does this person subscribe to this site?" for any address. Only a
malformed address gets a distinct response, since that leaks nothing.

Sign-up is also **non-resurrecting**: `:subscribe` upserts with
`upsert_fields [:name]`, so an existing row's status and tokens are untouched,
and the confirmation mailer sends only when the resulting row is `:pending`. A
confirmed subscriber is not re-mailed (that would make this a way to mail an
arbitrary address on demand), and an unsubscribed one is neither mailed nor
resurrected.

**The confirmation email is in the language of the sign-up.** A sign-up block
on a French page posts to `/fr/newsletter/subscribe`, so the email's subject
and text are in French, and its link opens `/fr/newsletter/confirm/<token>`,
whose page and button are in French too. A hand-written form picks the
language the same way, through the prefix on its `action`. Without a prefix,
the email is in the visitor's own language setting, or the site's default.

Unsubscribe tokens are **stored and non-expiring**, so links in old newsletters
keep working. Unsubscribe is treated as *consent* and is deliberately separate
from the mail pipeline's bounce-*suppression* list (a deliverability signal).

## Auto-send on publish (shipped via automation, #376)

Auto-send is an **automation rule**, not a hard-wired publish change: create a
rule "on `<type>.published` → `newsletter`" at `/editor/automation`
(`config`: `segment_id` optional — omit for all confirmed subscribers;
`subject` defaults to the title). The rule flows through the same funnel as
webhooks, reuses `send_as_newsletter/2` (so unpublished/gated/unfired content
is still refused, and the send briefly retries until the `:web` artifact is
fired), and is deduped per **{rule, content, publish revision}** on the
campaign ledger — re-fired events and re-delivered jobs can never double-send;
a genuinely new publish sends again.

## Member-only newsletters (Phase 2)

Each `KilnCMS.Billing.MembershipTier` gets an auto-maintained segment
(`managed_by: :tier`) whose membership tracks active paid memberships. Those
segments are the only ones that may receive gated content, and they can't be
edited by hand — their `audience` is derived from the tier, and the send guard
matches it against the document's.

**Consent and entitlement stay separate bits.** The billing sync writes only the
join rows and the `user_id` link; it never touches `Subscriber.status`. So:

- a member who unsubscribes keeps full content access and simply receives
  nothing (the recipient query requires `status == :confirmed` *and* segment
  membership);
- canceling a subscription removes the join row and leaves their consent record
  and any hand-built segment memberships untouched.

A brand-new member lands **`:pending`**, not `:confirmed` — paying for access is
not consent to marketing email, and this model is double opt-in throughout. If
your policy and jurisdiction treat purchase as the consent event, that is a
one-line change in `Subscriber`'s `:link_member` action. Only a **confirmed**
email address is ever added to a list.

Activating a membership sends **no** newsletter opt-in email: the person bought
access, they didn't ask for a message. They turn it on themselves from the
**newsletter card on `/account`**, which is the member-facing control for their
own consent (`:resubscribe` / `:unsubscribe`). Those two actions plus `:for_user`
are a **`bypass`** on the resource, not ordinary policies — Ash AND-combines
policies, so as a policy the self-grant was narrowed to nothing by the blanket
admin policy and every member-driven call came back forbidden. A failing bypass
falls through, so admin management of `:resubscribe` and `:unsubscribe` is
unaffected. `:for_user` stops there instead (#2991): it is the member's lookup
of their own rows on every site, it ignores the tenant, and so it is refused
to everyone else, site and platform admins included.

See [Paid memberships](memberships.md).

## When a member account is erased

Erasing an account (GDPR Art. 17, the `:anonymize` action; see
[Data flows](data-flows.md#subject-rights-workflows)) deletes every
subscriber row **linked** to it (#2991): the rows the billing sync tied to the
account through `user_id`, on every site, whatever their status. Their segment
memberships go with them. A campaign keeps its counts, which name nobody, and
a delivery that was already queued to one of those rows is canceled when it
comes to run instead of mailing the address. After the erasure, the billing
sync never links the account to a list again, even if a late payment webhook
or the nightly reconcile still finds an entitlement for it.

A row that was never linked to the account is kept, even at the same
address. Linking happens on a site where the account held a paid membership:
the billing sync links the row already at the member's address there (one
added by hand or through the public sign-up) rather than adding a second.
So the rows erasure keeps are on sites where the account never held a paid
membership. Erasure works on the account, and matching on the address would
delete a stranger's row wherever an address was reused. If the person asks for
such a row to go too, remove it by hand.

### Remove a subscriber by hand

You need the admin tier on the site the subscriber is on: a site admin, or a
platform admin.

1. On that site, open **Newsletter** (`/editor/newsletter`).
2. Under **Subscribers**, type the address, or any part of it, in **Search
   subscribers by email**. The search covers every subscriber on the site,
   not only the newest 50 shown (see [Find a subscriber](#find-a-subscriber)).
3. Click the trash icon on its row (screen readers announce it as **Remove
   subscriber** and the address), and confirm **Remove this subscriber? They
   get no more mail and would have to sign up and confirm again.** You see
   "Subscriber removed." and the row is gone, with its segment memberships.

An `unsubscribed` row asks something else instead: **Remove this opt-out
record? This address could then be added and mailed again. To keep them from
being mailed, leave them unsubscribed.** That row is the record that the
person opted out. Once it is gone, the address can be added to the list again
and mailed, so leave it in place unless the person asked for their data to be
deleted.

Removing deletes the row; it is not an unsubscribe:

- The address gets no more mail from this site. A campaign delivery already
  queued for it is canceled when it comes to run.
- Past campaigns keep only their counts, which name nobody.
- To get newsletters again, the person has to sign up and confirm again, as
  if new.

If you see "Couldn't remove that subscriber." instead, the row was already
gone (reload the page) or your account is not an admin of this site.

### Accounts erased before this release

Erasure did not delete newsletter rows before #2991, so a confirmed
subscription linked to an account erased earlier kept receiving newsletters.
A background job, `KilnCMS.Accounts.ErasureBackfill`, deletes those rows: each
boot queues it to run about 10 minutes later, at most once a day for the same
list of steps. A release that adds a step queues it on its first boot, even if
the previous release ran it that day. It finds
every erased account (`anonymized_at` set) that still has linked rows and
deletes them the same way erasure now does. A second run finds nothing to do.

The same job also demotes the site memberships of accounts erased before
#2774, which kept their tier, temporary tier and audiences: each one that
still grants something drops to `:viewer` with neither, as erasure now does
([Data flows](data-flows.md#subject-rights-workflows), erasure step 15).
It runs before the newsletter step.

Before both, it revokes every API key an erased account still holds
unrevoked. Such a key is already refused at sign-in, since an erased
account's key never signs in, revoked or not; revoking it makes that
permanent. It goes first so that a later step that fails cannot keep it from
running.

After the newsletter step, it finishes what erasure has done since #2514 for
accounts erased before then (#3010): it clears the audiences on the
account's own row, then deletes its Web Push subscriptions, its private saved
views (shared views are the team's and stay) and the notifications addressed
to it, on the sites where it has them
([Data flows](data-flows.md#subject-rights-workflows), erasure steps 7 and
11 to 13).

Last, it anonymizes the paid memberships an erased account still holds
(#3991). Erasure did not notice when canceling one was refused, so one could stay
active with the payment provider's identifiers. Each one that is
not canceled, or still holds a provider customer or subscription id or an
operator's note, is canceled in Kiln and loses all three
([Data flows](data-flows.md#subject-rights-workflows), erasure step 8). As
with erasure, nothing is canceled at the payment provider. A membership that
was not canceled and had a subscription may still be billed, so the job logs a
warning with its id and site (`erasure backfill canceled paid membership <id>
of org <id> locally`). Find the subscription in the provider's dashboard by the
`membership_id` in its metadata, and cancel it there.

- To run it by hand:

  ```bash
  bin/kiln_cms rpc "KilnCMS.Accounts.ErasureBackfill.run()"
  ```

  `run/0` returns what it did, for example:

  ```elixir
  %{memberships: 4, billing_memberships: 1, newsletter_accounts: 2,
    newsletter_subscribers: 3, audiences: 1, push_subscriptions: 2,
    saved_views: 5, notifications: 40, api_keys: 1, failed: 0}
  ```

  Four site memberships of erased accounts demoted; one paid membership
  anonymized (`billing_memberships`); two erased accounts had three
  newsletter rows between them; one erased account had its audiences
  cleared; two push subscriptions, five private saved views and 40
  notifications deleted; and one API key revoked (counted from what the
  revoke wrote). Wrap the call in `IO.inspect/1` to print it.
- To stop the boot from queuing it, set
  `config :kiln_cms, :erasure_backfill_on_boot, false`.
- An account whose rows could not be deleted, whose memberships could not
  be demoted, whose paid memberships could not be anonymized, whose audiences could not be cleared or whose API keys could
  not be revoked is logged at warning
  and counted under `failed`, once for each step that failed for it. The
  messages start `erasure backfill could not`, then
  `forget newsletter rows for <id>`,
  `demote the memberships of <id>`,
  `anonymize the paid memberships of <id>`,
  `clear the audiences of <n> erased account(s)`,
  `delete the push subscriptions of <n> erased account(s)`,
  `revoke the API keys of <n> erased account(s)`,
  `delete the saved_views of <id>` or
  `delete the notifications of <id>`. Each ends with the kind of error, such
  as `Ash.Error.Unknown.UnknownError`, and never a row's values (#4018); the
  paid memberships one ends with how many failed instead, and the kind is on
  a line of its own before it. Audiences, push subscriptions and API
  keys are each one pass over every account, so when one fails, every
  account in it is counted. The job then ends in error and Oban retries it, up to three
  attempts in all; each retry only finds what is still left.
