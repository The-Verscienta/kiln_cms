# Webhooks

An operator guide to Kiln's outbound webhooks: signed HTTP push on content
lifecycle events, with SSRF-safe delivery, retry/backoff, and a delivery
ledger. Split out of [#53](https://github.com/The-Verscienta/kiln_cms/issues/53)
as [#570](https://github.com/The-Verscienta/kiln_cms/issues/570) — the feature
(`lib/kiln_cms/webhooks/`) had never had a guide of its own; see
[Automation](automation.md) for the complementary in-app reactions
(email/broadcast/cache/reindex) that don't need a receiver at all.

## Registering an endpoint

Admins manage endpoints at **`/editor/webhooks`**. Adding one takes a format, a
URL and a set of events to subscribe to; Kiln generates a signing secret at creation time.
The **Format** is **Kiln (signed JSON)**, the envelope described below, unless
you choose **Slack (incoming webhook)** for a channel that receives the site's
security alerts ([Slack-format endpoints](#slack-format-endpoints)). The format
is fixed once the endpoint is added: to change it, add a new endpoint.
After you add it, the list shows the endpoint's URL masked
([See or change an endpoint URL](#see-or-change-an-endpoint-url)).
The signing secret does not change when you edit the endpoint (only a
[Slack-format endpoint](#mend-an-endpoint-whose-url-is-unreadable) whose secret is
unreadable gets a new one with its URL); an admin replaces it on purpose with
**Rotate secret** ([Rotate a webhook signing secret](#rotate-a-webhook-signing-secret)
below). Each row shows the secret masked
until an admin reveals it ([Copy a webhook signing secret](#copy-a-webhook-signing-secret)
below). The secret and the URL
are stored encrypted with the app's vault key, which is derived from
`SECRET_KEY_BASE`. Replacing that key without
[re-encrypting first](secrets-rotation.md) leaves every endpoint's secret and URL
unreadable: the row says so, and deliveries are refused rather than sent unsigned
([Mend an endpoint whose URL is unreadable](#mend-an-endpoint-whose-url-is-unreadable)). Toggling
**Active** or editing an endpoint gives it a clean slate: its failure count
resets (see [Auto-disable](#auto-disable) below).

Deleting an endpoint keeps its delivery history (see
[Delete an endpoint](#delete-an-endpoint) below).

The form starts with the default subscription ticked, the same list an
endpoint created over code or AshAdmin gets when it names no events: the
"Subscribed by default" rows of the table below, plus `form.submitted`. The
events that carry unpublished content are marked **includes unpublished
content** and start unticked. **Select all**, **Clear** and **Reset to
defaults** act on the whole list, and each group (one per content type, plus
tasks, releases, experiments, memberships, security, and the tag, tag group and category
taxonomy) has its own toggle. **Select all** leaves the `security.*` events
as they are: it ticks every other event, and keeps a security event only if
it was already ticked. Security alerts carry client addresses and user ids,
so an endpoint receives them only when someone ticks them in the `security`
group, whose own toggle ticks them all. An endpoint
that receives unpublished content says so on its row.

## Copy a webhook signing secret

Your receiver needs the endpoint's signing secret to
[verify each delivery](#verifying-the-signature). The list keeps it masked so
that it isn't on screen, or in the page, for anyone looking over your shoulder
or watching a screen share. You need the admin role; `/editor/webhooks` is
admin-only.

1. Open **Webhooks** (`/editor/webhooks`): in the sidebar under **Outbound**,
   or under **Configure** when the sidebar shows only the essentials. Each
   endpoint's row says **Signing secret:** followed by `••••` and the
   secret's last four characters, and a **Reveal** button. A secret shorter
   than 16 characters shows the dots alone, since its last four would give
   away too much of it.
2. Click **Reveal**. The full secret replaces the dots, with **Copy** and
   **Hide** buttons beside it.
3. Click **Copy**. The secret goes to your clipboard and the page says
   "Signing secret copied." Paste it into your receiver's configuration.
4. Click **Hide** to mask it again. Reloading the page or leaving it masks
   every secret too: a reveal lasts only while the page stays open.

A newly added endpoint skips step 2. After **Add webhook** the page says
"Webhook added. Copy its signing secret into your receiver." and the new row's
secret is already revealed, with **Copy** beside it.

The masked row carries only the last four characters. The full secret is sent
to the browser when you click **Reveal** (or add the endpoint), after the
server reads the endpoint again as you, on the current site.

What can go wrong:

- **"Couldn't reveal that signing secret."**: the endpoint was not found,
  usually because another admin deleted it after your page loaded. Reload the
  page to see the current list.
- **The row says the secret is "unreadable"** and has no **Reveal** or
  **Copy**: it was encrypted under a `SECRET_KEY_BASE` this server no longer
  has. Click **Rotate secret** and give the receiver the new secret
  ([Rotate a webhook signing secret](#rotate-a-webhook-signing-secret),
  [secrets rotation](secrets-rotation.md)).
- **"Your browser did not allow copying. The text is selected: press Ctrl+C
  (⌘C on a Mac) to copy it."**: the browser refused the clipboard write, which
  it does on a page not served over HTTPS (other than `localhost`), when
  clipboard access is blocked, or in an older browser. Kiln selects the
  revealed secret for you; press Ctrl+C (⌘C) to copy it. If the message says
  "Select the text and copy it by hand." instead, nothing could be selected:
  select the revealed secret yourself and copy it. Serving the editor over
  HTTPS makes **Copy** work again.

## Rotate a webhook signing secret

Replace an endpoint's signing secret when it may have leaked, or when the row
says the secret is "unreadable". You need the admin role; `/editor/webhooks`
is admin-only, and so is the rotation. The URL, events and **Active** setting
stay as they are.

The old secret stops working at once. There is no window in which both are
accepted: rotation is the remedy for a leaked secret, and a grace period would
leave the leaked one valid. If your receiver can accept two secrets at a time,
do this in order:

1. Change the receiver to accept signatures made with either the old or the
   new secret. You have the old one; you get the new one in step 4. If the
   receiver can't do this, skip to step 3 and expect the gap described below.
2. Open **Webhooks** in the console navigation (`/editor/webhooks`) and find
   the endpoint's row.
3. Click **Rotate secret**. Kiln asks: "Rotate this signing secret?
   Deliveries start using the new secret now, and the old one stops working,
   so update the receiver with the new secret." Click **Rotate secret** in the
   dialog.
4. The page says "Signing secret replaced. Copy the new secret into your
   receiver; the old one no longer works." and the row's secret is already
   revealed, with **Copy** beside it and, under it, "Update your receiver
   now: deliveries already use this secret." Click **Copy** and put it in the
   receiver ([Copy a webhook signing secret](#copy-a-webhook-signing-secret)).
5. Once the receiver uses the new secret, remove the old one from it.
6. Click **Ping** on the row and check the receiver accepts it.

What to expect:

- **Deliveries sign at send time.** Queued deliveries and retries read the
  endpoint's secret when each attempt is sent, so everything sent after the
  click uses the new secret, whatever its age.
- **One in-flight attempt can fail.** An attempt already on the wire when you
  click was signed with the old secret. A receiver that has switched to the
  new one rejects it; Oban retries it, and the retry carries the new
  signature. A receiver that has not switched yet rejects every attempt made
  after the click until it does.
- **Failures count toward auto-disable.** Rotation leaves `consecutive_failures`
  and `auto_disabled_at` as they are. An endpoint near the limit of 10 can be
  auto-disabled by deliveries that exhaust their retries while the receiver
  still holds the old secret ([Auto-disable](#auto-disable)). Update the
  receiver promptly, and check the row afterwards. Rotating does not
  re-enable an auto-disabled endpoint; tick **Active** for that.
- **Why no window, and why the counters stay.** The reasoning, and what would
  reopen it, is in [ADR 0106](decisions/0106-a-webhook-secret-rotation-replaces-the-secret-at-once-and-leaves-the-endpoints-health-counters-alone.md).
- **An unreadable secret can be rotated.** Kiln never opens the old value, so
  an endpoint whose secret was encrypted under a lost `SECRET_KEY_BASE` gets a
  working one, and the receiver then needs it ([secrets rotation](secrets-rotation.md)).
- **Each rotation is in the security log.** Open **Security log**
  (`/editor/security-log`) and filter by **Webhook signing secret rotated**:
  each entry names the admin who rotated, when, from which address, and the
  endpoint (target `webhook_endpoint` and the first characters of its id),
  never the secret or the URL ([The security log](security-events.md)). The
  entry is written with the rotation, so a rotation that could not be logged
  does not happen. Kiln also logs `webhook secret rotated endpoint_id=…
  org_id=… actor_id=…` at info level. When the endpoint is subscribed to any
  `security.*` event, the rotation also sends the site's admins a
  `webhook_secret_rotated` [silencing notice](security-alerts.md#silencing-notices),
  because its receiver stops verifying security deliveries until it has the
  new secret.

What can go wrong:

- **"Couldn't rotate that signing secret."**: the endpoint was not found
  (another admin deleted it after your page loaded) or the rotation was
  refused: you are no longer an admin of the site, or the endpoint is
  Slack-format, which the action itself refuses too, whoever calls it (#3807).
  Reload the page to see the current list.
- **No Rotate secret button**: your role can't rotate secrets (ask an
  admin), or the endpoint is Slack-format, which has no secret to give a
  receiver ([Slack-format endpoints](#slack-format-endpoints)).
- **The receiver answers 4xx after the rotation**: it still holds the old
  secret. Reveal the new one and update the receiver; failed deliveries retry
  on their own and can be redelivered ([Ping and redeliver](#ping-and-redeliver)).

## See or change an endpoint URL

An endpoint's URL can be a credential. A Slack, Teams, Discord or Zapier
incoming-webhook URL carries its own token, and anyone holding it can post to
the channel. So Kiln shows every endpoint's URL masked, whatever its format,
and sends the full URL to the browser only when an admin asks for it. You
need the admin role; `/editor/webhooks` is admin-only.

1. Open **Webhooks** (`/editor/webhooks`). Each row shows its URL masked: the
   scheme and host, then `/…/` and the last four characters of the path and
   query, such as `https://hooks.slack.com/…/9xQz`. When the path and query
   are shorter than 16 characters, only the scheme and host are shown
   (`https://example.com`). A user name and password in the URL are never
   shown, nor is the scheme's default port.
2. Click **Reveal URL** beside it. Kiln reads the endpoint again as you, on
   the current site, and the full URL replaces the masked one, with a
   **Hide URL** button. It stays revealed until you click **Hide URL** or
   leave or reload the page.
3. To change the URL, click **Edit** on the row. The form shows the
   endpoint's **Format** (read-only), an empty **Endpoint URL** field with the
   hint "Leave blank to keep the current URL.", and under it **Current URL:**
   followed by the masked URL and its own **Reveal URL** button.
4. Type the new URL and click **Save**, or leave the field empty to keep the
   URL as it is and change only **Active** or the events. The page says
   "Saved."

Adding an endpoint, changing its URL, switching it on or off, changing its
events and deleting it are each recorded in the site's **Security log**
(`/editor/security-log`) as **Webhook endpoint changed**, with who did it and
the endpoint's id, never the URL. When its URL starts receiving events that
carry unpublished content, or `form.submitted`, which carries what visitors
typed into a form, the entry names them
([The security log](security-events.md#what-is-recorded)). Kiln switching an
endpoint off after repeated failures ([Auto-disable](#auto-disable)) is not
recorded there.

Leaving the field empty does not count as a URL change, so saving an endpoint
subscribed to security alerts without typing a URL sends no
[silencing notice](security-alerts.md#silencing-notices) for its URL.

The same masked form names an endpoint everywhere else it appears: the
**Recent deliveries** table, the labels of the buttons read by screen readers
(each names its endpoint, and **Redeliver** also the event and the time), a document's governance trail and its JSON and CSV exports,
the "Retraction not delivered" notice, and the application log. The database
keeps the URL itself only encrypted, and the delivery ledger stores the masked
form (#2794). Every delivery, a redelivery
included, is posted to the endpoint's current URL. Why every URL is treated
as a credential, whatever the format, is argued in
[ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md).

What can go wrong:

- **"Couldn't reveal that URL."**: the endpoint was not found (another admin
  deleted it after your page loaded) or you are no longer an admin of the
  site. Reload the page.
- **"has a character in its path or query that must be percent-encoded"**
  when you add an endpoint or change its URL: the path or query holds a space,
  a `|`, a `{`, an accented letter or a stray `%`. Kiln could never send to
  such an address. Write the character percent-encoded (`%20` for a space). An
  endpoint saved with one before 1.19 stays listed and can still be edited, but
  its deliveries fail until you set a corrected URL.
- **"That webhook no longer exists."**: you clicked **Edit** on an endpoint
  another admin deleted after your page loaded. The list is reloaded without
  it.
- **Two rows show the same URL.** Two endpoints on one host whose paths are
  short, or end alike, mask to the same text. Those rows also show the start of
  the endpoint's id, such as **ID 3f2a1b9c** (#3788), and so do the labels of
  their buttons and the **Recent deliveries** table. The security log names an
  endpoint by the same characters, and the governance exports carry the whole
  `endpoint_id`. Or reveal both URLs.
- **"URL unreadable"** in place of the URL: see the next section.

**Backups from before the URLs were encrypted hold them in full**, in the
endpoints and in the delivery log. That includes the one a boot takes just before
the upgrade's migrations, and a backup taken in the ten minutes or so before the
old plaintext copy is cleared
([which backups hold them](backups.md#webhook-urls-in-backups-and-after-a-restore)).
If somebody may have read one, and the URL is the credential, regenerate the URL
at the provider and save the new one on the endpoint as above.

### Mend an endpoint whose URL is unreadable

When the `SECRET_KEY_BASE` an endpoint was saved under is gone, its row shows
"URL unreadable — it was encrypted under a SECRET_KEY_BASE this server no longer
has. Edit the endpoint and enter the URL again." in place of the URL, without a
**Reveal URL** button. Nothing is sent to it: each delivery fails with
`delivery failed: endpoint URL unreadable`, or with `signing secret unreadable`
while that is unreadable too, and counts toward [auto-disable](#auto-disable).
Its name elsewhere is the masked URL a delivery recorded, or `••••`.

If you still have the old key, don't re-enter anything: set it as
`PREVIOUS_SECRET_KEY_BASE` and re-encrypt
([secrets rotation](secrets-rotation.md)). Otherwise, as an admin:

1. Get the URL from the receiver, or a new one from the chat tool. Kiln has no
   other copy.
2. On `/editor/webhooks`, click **Edit** on the row, type it into **Endpoint
   URL** and click **Save**. The row shows the new URL masked. An empty field
   leaves the URL unreadable. Kiln can't tell whether it is the same URL as
   before, so the security log records a changed URL, and an endpoint subscribed
   to `security.*` events sends a [silencing notice](security-alerts.md#silencing-notices).
3. The signing secret was encrypted under the same key, so it is unreadable too,
   and deliveries are refused with `delivery failed: signing secret unreadable`
   until you replace it: click **Rotate secret** and give the receiver the new
   one ([Rotate a webhook signing secret](#rotate-a-webhook-signing-secret)).
   A [Slack-format endpoint](#slack-format-endpoints) has no such button and
   needs none: saving its URL replaced the secret too.
4. Click **Ping** and check that the delivery reads **Delivered**. If the
   endpoint was auto-disabled, tick **Active** again and
   [send what it missed](#recover-after-an-auto-disable).

## Slack-format endpoints

A Slack-format endpoint posts the site's [security alerts](security-alerts.md)
into a chat channel as a message, instead of Kiln's signed JSON envelope. It
works with a Slack incoming webhook and with receivers that accept the same
body: Mattermost, Rocket.Chat, and Discord's `/slack` URL. The step-by-step
setup is in [Send alerts to Slack](security-alerts.md#send-alerts-to-slack).

- **Security events only.** Its events must all start with `security.`. A
  Slack endpoint is never sent a content event, a retraction, a form
  submission or a taxonomy event: content carries document bodies that have
  no sensible chat rendering. Adding or saving one with another event ticked
  is refused with "Slack endpoints can only receive security events". An
  endpoint added with no events gets every security event.
- **The body.** A JSON object with `text` (the whole message on one line,
  ending with the link to the console as a bare URL, for receivers that ignore
  `blocks`), `blocks` (a section with the headline, the site and when, and a
  context line with a link to the security log and the event name) and
  `"unfurl_links": false, "unfurl_media": false`. The wording is the same
  English headline as the alert email. The site name, the IP address, a
  blocked-address alert's block rule and the event name are put in code spans, with backticks replaced and line breaks
  collapsed, and `&`, `<` and `>` are escaped, so nothing typed into a site
  name can mention `@channel`, add a link or format the message. It carries no
  user id, delivery id or endpoint id.
- **Ping** posts "KilnCMS webhook test for `Site`" and never the endpoint's URL.
- **The site is always named.** A message is built when it is sent, from the
  payload that was queued. When that payload names no site, as a ping queued
  by a 1.9 node during a rolling deploy does, the endpoint's own site name is
  used instead (#2797). The delivery ledger keeps the payload as it was queued.
- **Signed, but nobody checks.** The `x-kilncms-webhook-signature`,
  `x-kilncms-event` and `x-kilncms-delivery-id` headers are still sent, and
  the signature covers the body actually sent, so a relay in front of the
  channel can verify it. Slack itself checks no signature: **the URL is the
  credential**. That is why the row shows no signing secret and no **Rotate
  secret** button, and why the URL is masked
  ([ADR 0028](decisions/0028-webhook-urls-are-credentials-masked-wherever-they-are-shown-exported-or-logged.md)). If the URL leaks, regenerate it
  in Slack, then **Edit** the endpoint and save the new URL.
- **Failures are ordinary.** Slack answers `400 invalid_payload`, `403`,
  `404 channel_not_found` or `410 channel_is_archived` when it can't post;
  those are retried and count toward [auto-disable](#auto-disable) like any
  non-2xx answer.
- **An event it has no message for**, such as a content event an older node
  queued for it during a rolling deploy, is posted as one neutral line naming
  the event, with nothing from its payload.
- **A format this release doesn't know** (an endpoint added by a newer release,
  met after a rollback) is not sent at all: the delivery fails with
  `delivery failed: endpoint format not supported by this release`.

## Delete an endpoint

You need the admin role; `/editor/webhooks` is admin-only, and so is the
delete itself. An endpoint can be deleted whether it is active, disabled or
auto-disabled: there is no need to disable it first.

1. Open **Webhooks** in the console navigation (`/editor/webhooks`). Each
   endpoint's row ends with **Ping**, **Disable** (or **Enable**), **Edit**,
   **Rotate secret** (not on a Slack-format row) and a red **Delete**.
2. Click **Delete** on the endpoint's row. If you already have the endpoint
   open under **Edit**, the form's **Delete webhook** button, to the right of
   **Save** and **Cancel**, does the same.
3. Kiln asks: "Delete this webhook? Queued deliveries, including
   retractions, won't be sent. Delivery history is kept." Click **Delete** in
   the dialog.
4. The page says "Webhook deleted." and the endpoint's row is gone.

What deleting does:

- **Nothing more is sent to the URL.** A delivery already queued or waiting
  to retry settles as `failed` with the error `endpoint deleted` on its next
  attempt, instead of being sent. That includes retractions
  (`unpublished`, `archived`, `deleted`), which disabling an endpoint does not
  stop ([Retractions are exempt](#retractions-are-exempt)).
- **The history stays.** Past deliveries keep their ledger rows under the
  usual [retention](#delivery-history). In **Recent deliveries** each row
  still shows the URL it was sent to, masked, followed by "(deleted endpoint)", and
  has no **Redeliver** button: there is no endpoint to send it to, and the
  signing secret went with it. A failed retraction in a document's
  **Retractions not delivered** panel on the governance trail is shown the
  same way.
- **It can't be undone.** The signing secret goes with the endpoint. To
  deliver to the same URL again, add it as a new endpoint and give the
  receiver its new secret.

What can go wrong:

- **"Couldn't delete that webhook."**: the endpoint was not found (another
  admin deleted it first, or the page was stale) or the delete was refused.
  Reload the page to see the current list.
- **"That delivery's endpoint was deleted, so it can't be redelivered."**
  after clicking **Redeliver**: the endpoint was deleted after your page
  loaded (by another admin, or in another tab). Nothing is sent, and the row
  updates to "(deleted endpoint)" without the button. A deleted endpoint's
  deliveries can't be replayed; to reach the same receiver again, add its URL
  as a new endpoint and give the receiver the new secret. Events from then on
  go there.

## Event names & payload

An event name is `<type>.<verb>`. Every registered content type — built-in and
admin-defined dynamic types alike (D17) — gets one event per lifecycle verb it
can emit, so a new content type has webhook events for free:

| Verb | Fires when | Subscribed by default? |
| --- | --- | --- |
| `published` | A document goes live | Yes |
| `unpublished` | A live document is taken down | Yes |
| `updated` | A **published** document is edited (draft edits/autosaves stay silent), or re-rendered without an edit (see below) | Yes |
| `in_review` | A document is submitted for review ([#375](https://github.com/The-Verscienta/kiln_cms/issues/375)) | **No — opt in** |
| `returned_to_draft` | A review is sent back to draft | **No — opt in** |
| `created` | A document is created (API, editor, or import) | **No — opt in** |
| `archived` | A document is archived, from any state | Yes |
| `deleted` | A document is moved to the trash (`DELETE` over the API is this too) | Yes |
| `restored` | A document comes back from the trash, or is unarchived to draft | Yes |

A mirror needs `archived`, `deleted` and `restored`, or it keeps serving
documents the site no longer has. They are on by default for that reason, and
they are safe defaults because of what they carry (see the payload
shapes below): `archived` and `deleted` send a
**tombstone**, the document's identity and nothing else, since they fire for
drafts as readily as for live documents. `restored` sends the full body only
when the document is published again (it is back on the delivery path and a
mirror must re-ingest it); otherwise it sends the tombstone too.

The trash is a soft delete. A hard purge from the trash, or the nightly
auto-purge, sends nothing more: the receiver already heard `deleted`.

After `deleted`, a document sends nothing until `restored` (#2332). An editor,
API client or job that loaded it before the trash can no longer write to it,
so no `updated`, `unpublished` or `archived` follows a `deleted`. Trashing it
twice sends one `deleted`, and restoring it twice sends one `restored`. When a
purge clears the purged document out of another document's reference field,
a referrer that is itself in the trash is cleared silently; a live referrer
still sends `updated`.

`updated` also fires when a published document's fired artifacts are
re-rendered without an edit, so what delivery serves may have changed while
`updated_at` did not: an overlay's `KilnCMS.Firing.refire/3`
([#2048](https://github.com/The-Verscienta/kiln_cms/issues/2048)), and an
operator's re-fire sweep run with `notify: true` after an upgrade
([Re-render published content after an upgrade](releasing.md#re-render-published-content-after-an-upgrade)).
Those payloads carry `"reason": "refire"` in `data`; an edit's carries no
`reason` key ([#2463](https://github.com/The-Verscienta/kiln_cms/issues/2463)).
Treat a re-fire like an edit: refetch the document. Don't drop it as a
duplicate because its `updated_at` matches what you hold. A sweep's
`updated` reaches webhook endpoints and the public change feed only, not
automation or federation, and the CDN is purged once per site when the
sweep's fires have finished rather than once per document. The change
feed's `updated` event carries the same `"reason": "refire"` in its SSE
`data` (#2584); an edit's has no `reason` key.

`unpublished` fires for both an explicit unpublish **and** archiving a
published document (#914) — both remove it from delivery, and a receiver
watching for content leaving delivery should not have to subscribe to two
events to hear about it. The payload's `data.state` reflects which happened:
`"draft"` for an unpublish, `"archived"` for an archive.

**An `unpublished` payload describes the page as it was live.** Taking a page
down turns any saved, unpublished changes into the draft, but the event doesn't
carry them: `title`, `slug`, `locale`, `blocks`, `excerpt`, the SEO fields,
`canonical_url`, `audience` and `locked` are the ones readers had. `state`,
`updated_at` and the other dates are the document's new ones. The `archived`
tombstone sent beside it names the live `slug` and `locale` too. So:

- withdraw the page at the `slug` in the payload; it is the address you were
  serving;
- don't store the payload as the current draft. Read the document over the API,
  or subscribe to `in_review`, for the draft's text;
- expect the same payload on every endpoint, those subscribed to events with
  unpublished content included.

`in_review`, `returned_to_draft` and `created` are opt-in only. Their payload is
the full serialized body of a document that has **never been published**, and a
receiver built for publish-mirroring must not be sent draft or embargoed content
it didn't ask for. `created` fires for every create path, bulk
[import](content-portability.md) included, so expect one per imported record.

More event names exist outside the `<type>.<verb>` pattern:

- **`form.submitted`** — a public form submission ([Forms](forms.md)); every
  endpoint is subscribed by default.
- **`membership.activated`** / **`membership.canceled`** — a paid membership
  started or stopped granting access ([Paid memberships](memberships.md#webhook-events));
  opt in.
- **`task.assigned`** / **`task.overdue`**, **`release.published`** /
  **`release.rolled_back`** / **`release.failed`**, and
  **`experiment.concluded`** — editorial tasks, content releases and A/B
  experiments; opt in. `experiment.concluded` is sent once per experiment: a
  second **Conclude** (another tab, or `mix kiln.experiment conclude` on an
  experiment the console already concluded) is refused and sends nothing.
- **`tag.created`** / **`tag.updated`** / **`tag.deleted`**, the same three for
  **`tag_group`**, and the same three for **`category`** — taxonomy changes
  ([#1965](https://github.com/The-Verscienta/kiln_cms/issues/1965)); opt in. A
  receiver that caches taxonomy (a tag cloud, a list of payers kept as a tag
  group) can invalidate on them instead of polling. See
  [Taxonomy events](#taxonomy-events) below.
- **`security.new_admin`**, **`security.role_elevation`**,
  **`security.failed_sign_ins`**, **`security.lockout`**,
  **`security.two_factor_disabled`**, **`security.sso_config_changed`**,
  **`security.blocked_ip`**, **`security.form_held_wrong_host`**,
  **`security.form_check_unusable`**,
  **`security.registration_pending`** and
  **`security.alerts_silenced`** — the site's
  [security alerts](security-alerts.md) and the notice that someone turned
  them down ([#2245](https://github.com/The-Verscienta/kiln_cms/issues/2245));
  opt in. See [Security alert events](#security-alert-events) below.
- **`ping`** — a manual test delivery (see [Ping](#ping-and-redeliver) below);
  never subscribed to, and delivered on demand regardless of an endpoint's
  active state or event list.

Each of these namespaces (`form`, `membership`, `task`, `release`,
`experiment`, `tag`, `tag_group`, `category`, `security`) is reserved: a new content type
cannot take one as its name, so `release.published` always means a release
and never a document of a type called `release`
([#1994](https://github.com/The-Verscienta/kiln_cms/issues/1994)). A type
created with one of these names before the rule keeps working and can still be
edited, but its events still share names with the built-in ones.

The request body is always
`{"event": "<name>", "delivery_id": "<uuid>", "data": {...}}`. `delivery_id` is
the ledger row's id: the same on every retry of one delivery, and new for a
redelivery. It is inside the signed body, so a receiver can trust it as a
dedupe key. `data` shape depends on the event:

- **Tombstones** (`archived`, `deleted`, and `restored` for a document that is
  not published) — `{"id", "slug", "locale", "state", "updated_at"}`. `state`
  is the document's workflow state: `"archived"` after an archive, and the state
  it was trashed in for `deleted` (`"published"` tells you it was live).
- **Other content lifecycle events** (`published`/`unpublished`/`updated`/
  `in_review`/`returned_to_draft`/`created`, and `restored` for a published
  document) — the document's public fields (`id`, `title`, `slug`,
  `excerpt`, `blocks`, `seo_*`, `canonical_url`, `locale`, `state`, `audience`,
  `locked`, `published_at`, `scheduled_at`, `inserted_at`, `updated_at`); each block
  trimmed to `type`, `content`, `data`, `order`, `children`. Internal-only
  fields (e.g. search text) are never included. These payloads also carry
  **`affected`**: the published documents whose fired artifacts embed this
  one, each as `{"type", "id", "slug", "locale"}` (see below). An `updated`
  sent for a re-render rather than an edit also carries `"reason": "refire"`
  (above).
- **`form.submitted`** — `{"form": "<slug>", "data": {...submitted fields...}}`.
  A value is a string, number, boolean or, for a `checkboxes` field, a list of
  strings (see [Forms](forms.md#field-types)); don't assume every value is a string.
  For a file upload field the value is the file's name: the file itself is
  never sent, and there is no address to fetch it from
  ([Take a file on a form](forms.md#take-a-file-on-a-form)).
- **`membership.activated`** / **`membership.canceled`** — the member (`user_id`,
  `email`), the tier (`id`, `slug`, `name`, `audience`), the transition
  (`status`, `previous_status`, `occurred_at`), the membership's
  `activated_at`, `canceled_at` and `current_period_end`, and `event_id` to
  dedupe on. `previous_status` is the status the membership really had, so a
  comp over a canceled member reports `"canceled"`; `canceled_at` is the most
  recent cancellation, not the first; `activated_at` is when access first
  started, by payment or by comp; comping a member who is already comped
  sends nothing. See [Paid memberships](memberships.md#webhook-events).
- **Taxonomy events** (`tag.*`, `tag_group.*`, `category.*`) —
  `{"id", "slug", "name", "updated_at"}`, plus `tag_group_id` for a tag. An
  `updated` adds `previous_slug` when the slug changed and, for a tag,
  `previous_tag_group_id` when it moved group. A `deleted` is the record as it
  was. See [Taxonomy events](#taxonomy-events).
- **Security alert events** (`security.*`) — the alert, its window's summary
  or a silencing notice, told apart by `phase`. See
  [Security alert events](#security-alert-events).
- **`ping`** — `{"message": "KilnCMS webhook test", "endpoint_url": "...", "sent_at": "<ISO 8601>"}`.
  `endpoint_url` is the endpoint's full URL. The delivery ledger stores it masked,
  and the full one is put in as the ping is sent, before it is signed (#2794). A
  [Slack-format endpoint](#slack-format-endpoints) is not sent this envelope:
  its ping is a chat message naming the site, without the URL.

```jsonc
// POST to your endpoint, page.published
{
  "event": "page.published",
  "delivery_id": "0b9c…",
  "data": {
    "id": "…", "title": "Launch", "slug": "launch", "state": "published",
    "audience": "public", "locked": false,
    "blocks": [{ "type": "paragraph", "content": "…", "data": {}, "order": 0, "children": [] }],
    "published_at": "2026-08-04T12:00:00Z", "…": "…",
    "affected": [{ "type": "page", "id": "…", "slug": "about", "locale": "en" }]
  }
}
```

### Taxonomy events

Creating, editing or deleting a tag, tag group or category sends one event,
after the write commits, to the endpoints of that site that selected it. None
is subscribed by default, so an endpoint created before these events existed
receives none of them until an admin ticks them.

```jsonc
// tag.updated: renamed, re-slugged and moved to another group
{
  "event": "tag.updated",
  "delivery_id": "…",
  "data": {
    "id": "…", "slug": "payer-acme-health", "name": "Acme Health",
    "tag_group_id": "…", "updated_at": "2026-10-15T12:00:00Z",
    "previous_slug": "payer-acme", "previous_tag_group_id": "…"
  }
}
```

- **`previous_slug` / `previous_tag_group_id`** are present only when that
  field changed. They come from the record the editor was working on, so treat
  them as a hint: if two people edited the same tag at once, one of them may
  report a value that was already out of date. `id` is what to key on.
- **`updated` fires on every save**, including one that changes only a tag
  group's position. Use `updated_at` to drop a retry that arrives after a
  later event. A `deleted` carries the `updated_at` of the last edit, so it can
  tie with the `updated` before it: on a tie, `deleted` wins.
- **Deletes cascade without further events.** Deleting a tag removes it from
  every document, media item and entry that carried it, and those records get
  no `updated` event. Deleting a tag group leaves its tags ungrouped, and those
  tags get no `tag.updated`. On `tag.deleted`, drop the tag's `id` from
  anything you cached; on `tag_group.deleted`, treat the group's tags as
  ungrouped. Deleting a category leaves its documents with no category, with
  no event for them either.
- **A taxonomy delete is not a retraction.** It is delivered and retried like
  any other event (see [Retractions are exempt](#retractions-are-exempt), which
  covers documents only), and it counts toward auto-disable.
- Taxonomy events do not run [automation](automation.md) rules or federate.
  They do trigger the optional CDN purge, because the cached taxonomy lists
  and every cached document carrying the term change.
- A content type cannot be named `tag`, `tag_group` or `category`, so these
  names always mean taxonomy. The same goes for every other namespace above
  (`form`, `membership`, `task`, `release`, `experiment`).

### Security alert events

A site's [security alerts](security-alerts.md) can be sent to its endpoints:
one event per site alert kind, `security.<kind>`, and
`security.alerts_silenced` for the notice that someone turned the alerts down
(an alert kind or admin notifications switched off, a security webhook
changed, deleted, re-keyed or auto-disabled, an admin removed or demoted, the
site's mail relay changed).

- **Opt in.** None is in the defaults, so an endpoint receives none until an
  admin ticks them in the `security` group of its event list. The list's
  **Select all** does not tick them; the `security` group's own toggle does.
  A kind added in a later release is not ticked on existing endpoints either:
  `security.blocked_ip` (a request refused by a block rule an admin added;
  the scanner guard's temporary rules send nothing) reaches an endpoint, Slack-format ones included, only once someone ticks it.
  So does `security.form_held_wrong_host` (#2503: a form's first entry held
  because its check was completed on a host the form doesn't accept;
  its event names the form by `form_id` and `form_slug`, never the visitor).
  So does `security.form_check_unusable` (#4017: the site's own
  human-verification settings can't be used; its event carries `reason`,
  `form_id` and `form_slug`, never a key or anything from the submission).
  So does `security.registration_pending` (#2515: someone waiting for
  approval confirmed their address), which is sent by webhook only: the
  site's admins already get the registration notice by bell and email.
- **To a chat channel.** A [Slack-format endpoint](#slack-format-endpoints)
  receives these events as a chat message instead of this JSON envelope.
- **When.** Within about a minute of the event. Alerts are grouped per kind
  into 15-minute windows: the first event of a window is sent as an alert
  (`"phase": "alert"`), and when more followed, one summary
  (`"phase": "summary"`, with the window's `count`) about a minute after the
  window closes. Notices are never grouped.
- **What the site's settings change.** A kind the site turned off is sent to
  nobody, webhooks included. Switching off the admins' bell and email leaves
  webhooks on.
- **What it carries.** The site, the window, and for an alert the security log
  event that raised it (id, type, actor and target ids, metadata), with its IP
  address cut to the network (`/24`, `/48`) unless the site shows full
  addresses. A `security.blocked_ip` alert's event has no address at all
  (`ip` is `null`); its `metadata` names the block `rule` that matched,
  masked the same way, and the `surface`. Never an email address, user
  agent, secret or endpoint URL. The
  full shape and examples are in
  [Security alerts → Payload](security-alerts.md#payload).
- **Platform alerts** (new platform admins, platform role changes, new API
  keys, a stolen API key used again, an API key over a rate limit) are not
  webhook events in this release;
  they go to the platform admins by bell and email only
  ([ADR 0027](decisions/0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md)).
- **Sent only to the endpoint.** A security event is not a content change:
  it does not run [automation](automation.md) rules, federate, purge the CDN
  or appear in the change feed. It is otherwise an ordinary delivery: on the
  ledger, retried, redeliverable, and counted toward auto-disable.
- **Changing a subscribed endpoint is announced.** Editing the URL of an
  endpoint subscribed to any `security.*` event, unticking **Active** or one
  of its `security.*` events, rotating its secret, deleting it, or its being
  auto-disabled sends `security.alerts_silenced` to the site's admins (and to
  every endpoint of the site subscribed to it). Subscribing to more events
  does not.

### `affected`: the other pages this change touched

A document that embeds another (a formula page listing a herb, a page with a
reference block, a fragment's users) re-fires when its target changes, so its
delivered artifact changes too. A consumer that caches per page used to learn
only about the document in the event, and the pages built on it waited out
their TTL. `data.affected` lists those referrers, so a receiver can
invalidate or refetch them in the same breath (#1925):

- Each entry is `{"type", "id", "slug", "locale"}`, with `type` the public
  type name exactly as event names use it (`"recipe"`, not `"entry"`).
- Only referrers that are **currently published** are listed: the list is
  for invalidating pages a consumer serves, and a referrer that has since
  been unpublished or trashed has no page to invalidate.
- It is the firing dependency graph as it stands at the moment of the
  event, the same edges Kiln's own re-fire wave walks. Edges are written
  when a referrer fires (on publish), so a draft that has never been
  published is never listed.
- Present on every full payload, including `unpublished`, where it names the
  pages that embedded the retracted document. Tombstones stay identity only.
- An empty list means nothing embeds the document, never that the lookup
  was skipped; a failed lookup is logged and answers `[]` rather than cost
  the delivery.

### Gated content is delivered too — check `audience`

A webhook fires for an **audience-gated** document exactly as it does for a
public one, and the payload carries the full block tree. That is deliberate: an
endpoint is somewhere you chose to send content, the request is HMAC-signed and
the URL is SSRF-guarded, so this is not the anonymously-queryable surface the
Meilisearch index is (which *does* exclude gated content, [#1006](https://github.com/The-Verscienta/kiln_cms/issues/1006)).

But it means **your receiver decides**, and the payload carries both halves of
the decision Kiln makes for its own surfaces:

| Field | Value when open | Filter if your sink is public |
| --- | --- | --- |
| `audience` | `"public"` | anything else (`"member"`, or whatever your deployment configures) is content a reader was supposed to pay for or be granted |
| `locked` | `false` | `true` means a shared passphrase stands between the reader and this body ([#496](https://github.com/The-Verscienta/kiln_cms/issues/496)) |

Both, not either. Kiln's own rule is three-part — published **and** `public`
**and** unlocked — so a receiver checking only `audience` mirrors a document
that was published openly and locked afterwards, which still arrives as
`"audience": "public"`. `locked` is derived; the hash and the
`password_fingerprint` never leave.

**A narrowing `updated` event is a retraction.** Gating or locking a live
document fires `<type>.updated` with the new values, so a receiver that filters
only at ingest keeps serving the body it already mirrored. Treat an `updated`
whose `audience` moved away from `"public"`, or whose `locked` became `true`, as
an instruction to withdraw it.

## Verifying the signature

Every request carries these headers:

| Header | Value |
| --- | --- |
| `x-kilncms-webhook-signature` | `t=<unix seconds>,v1=<hex>` where `v1` is the lowercase hex HMAC-SHA256 of `"<t>.<raw body>"`, keyed by the endpoint's secret |
| `x-kilncms-delivery-id` | The delivery's id, the same value as the body's `delivery_id`. Stable across retries |
| `x-kilncms-event` | The event name (redundant with the body's `event` field, for routing without a parse) |

To verify a delivery:

1. Split the header on `,` into `t` and one or more `v1` values.
2. Reject it if `t` is more than **300 seconds** (five minutes) from your own
   clock, in either direction. This is what stops a captured request from
   being replayed later. Kiln signs each attempt when it sends it, so a retry
   carries a fresh `t`. Keep your clock NTP-synced.
3. Compute the HMAC of the string `t`, then `.`, then the **raw request body**,
   using the exact bytes you received. Do not re-serialize the parsed JSON: key
   order and whitespace aren't guaranteed to round-trip.
4. Accept if any `v1` matches, compared in constant time.
5. Optionally, remember each `delivery_id` for the length of your window and
   drop a repeat. That makes delivery exactly-once inside the window as well
   as outside it.

The official clients do all of this: `verifyWebhook` in the
[JS client](https://github.com/The-Verscienta/kiln_cms/blob/main/clients/js/README.md) and `KilnClient.Webhook.verify/4` in the
[Elixir client](https://github.com/The-Verscienta/kiln_cms/blob/main/clients/elixir/kiln_client/README.md). By hand:

```js
// Node
const crypto = require("crypto");
function verify(secret, rawBody, header, toleranceSeconds = 300) {
  const pairs = header.split(",").map((p) => p.trim().split(/=(.*)/s));
  const ts = pairs.filter(([k]) => k === "t").map(([, v]) => v);
  if (ts.length !== 1 || !/^\d+$/.test(ts[0])) return false;
  if (Math.abs(Date.now() / 1000 - Number(ts[0])) > toleranceSeconds) return false;
  const expected = Buffer.from(
    crypto.createHmac("sha256", secret).update(`${ts[0]}.`).update(rawBody).digest("hex"),
  );
  return pairs.some(([k, v]) => {
    if (k !== "v1") return false;
    const given = Buffer.from(v);
    return given.length === expected.length && crypto.timingSafeEqual(given, expected);
  });
}
```

```python
# Python
import hmac, hashlib, time

def verify(secret: str, raw_body: bytes, header: str, tolerance: int = 300) -> bool:
    pairs = [p.split("=", 1) for p in header.split(",") if "=" in p]
    ts = [v for k, v in pairs if k == "t"]
    if len(ts) != 1 or not ts[0].isdigit() or abs(time.time() - int(ts[0])) > tolerance:
        return False
    expected = hmac.new(secret.encode(), ts[0].encode() + b"." + raw_body, hashlib.sha256).hexdigest()
    return any(hmac.compare_digest(expected, v) for k, v in pairs if k == "v1")
```

**The removed `x-kilncms-signature`.** Releases 0.10 and 0.11 also sent a
body-only `x-kilncms-signature`: the hex HMAC of the body alone. It proved a
delivery came from Kiln unmodified, but not when it was sent, so a captured
request could be replayed indefinitely to a receiver that checked only that
header. It was deprecated in 0.10.0 and is no longer sent from 0.12.0 (#1616).
A receiver still reading it sees the header missing on every delivery; switch
it to `x-kilncms-webhook-signature` as above.

An admin **redelivery** is a new delivery: a new `delivery_id` and a fresh `t`.
It is meant to be accepted.

## Egress protections (SSRF)

Endpoint URLs are validated on every create/edit, and re-resolved (not just
re-checked) on every delivery attempt, by `KilnCMS.Webhooks.SafeUrl`:

- **Blocked hosts**: `localhost`, `metadata.google.internal`, `metadata.goog`,
  and any `.local` / `.internal` hostname.
- **Blocked addresses**: loopback (`127.0.0.0/8`, `::1`), unspecified
  (`0.0.0.0`, `::`), link-local (`169.254.0.0/16`, `fe80::/10`), private
  ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `fc00::/7` ULA),
  carrier-grade NAT (`100.64.0.0/10`), and the broadcast address — checked
  against IPv4-mapped/-compatible IPv6 addresses too, so `::ffff:10.0.0.1`
  doesn't slip through.
- **DNS resolution is checked, then pinned.** A hostname is resolved once
  before delivery, every answer is checked against the same blocklist, and the
  HTTP client connects to *that* resolved address (not the hostname) with the
  original `Host` header and TLS SNI restored separately. Re-resolving at
  connect time would reopen a DNS-rebinding window — an attacker's DNS could
  answer safely during validation and privately at connect time — so the
  pinned address is what the request actually dials. Resolution has a 3-second
  timeout so a stalled/firewalled name can't hang a delivery worker.
- **Redirects are not followed.** A 3xx response is treated as the delivery
  outcome (and retried like any other non-2xx), not a new destination — an
  endpoint can't hop to a blocked address after passing validation.
- **HTTPS is required in production** (`require_https: true`); HTTP is
  accepted in dev/test.

## Delivery, retries, and failure handling

A publish/unpublish/update/form-submit enqueues one Oban job per active,
subscribed endpoint, plus one ledger row (`WebhookDelivery`) per job — the row
is updated on every attempt, not just the outcome. The row's id is the
`delivery_id` the receiver sees.

- Delivery is a `POST` with a 5-second connect timeout and a 15-second
  response timeout.
- A non-2xx response or a transport error fails the job, and Oban retries with
  exponential backoff up to **5 attempts**. Retractions get a longer schedule
  (see [Retractions are exempt](#retractions-are-exempt)).
- Once retries are exhausted, the delivery is marked `:failed` — permanently;
  nothing retries it further unless an admin redelivers it, one row at a
  time or with **Redeliver failed**
  ([Recover after an auto-disable](#recover-after-an-auto-disable)).
- A delivery whose endpoint secret can no longer be decrypted (see
  [Registering an endpoint](#registering-an-endpoint)) fails with
  `delivery failed: signing secret unreadable` and is never sent. One whose
  endpoint URL can't be decrypted fails with
  `delivery failed: endpoint URL unreadable`
  ([how to mend it](#mend-an-endpoint-whose-url-is-unreadable)).

### Auto-disable

Every exhausted delivery counts against the endpoint's `consecutive_failures`.
After **10** exhausted deliveries in a row, the endpoint is auto-disabled
(`auto_disabled_at` stamped, shown in the UI) and stops receiving new
deliveries — a dead receiver doesn't burn the delivery queue forever. Any
successful delivery to an active endpoint, or any admin edit, resets the
counter to zero.

The count is kept in the database, one `UPDATE` per exhausted delivery,
not on the delivery job's copy of the endpoint. So a success that lands
while a failing delivery is still retrying resets the run, and that
failure then counts as the first of a new run rather than pushing a
healthy endpoint over the limit. Two deliveries that exhaust at the same
moment each count. A failure against an endpoint that is already off,
whether auto-disabled by a concurrent failure or unticked by an admin, leaves
it as it is. (Before 1.13, a failure was counted on the job's copy, so an
endpoint could be switched off by a run a success had already broken.) `auto_disabled_at` is cleared only when the endpoint is
active again: a ping or a retraction that gets through to an auto-disabled
endpoint leaves it auto-disabled, and so does an edit that leaves **Active**
unticked (fixing the URL before you ping it, say). Tick **Active** to turn it
back on. To stop an auto-disabled endpoint receiving retractions, delete it.

### Failure alerts

The site's admins are told when an endpoint stops getting through, at two
points:

- **"A webhook is failing"**: the first delivery in a row that exhausts its
  retries (the failure that leaves an active endpoint at a
  `consecutive_failures` of 1). Content changes may not be reaching the
  receiver from this point on.
- **"A webhook was switched off"**: the failure that auto-disables it. Only
  the one update that switched the endpoint off raises it, so several
  deliveries exhausting at once against the same endpoint send one notice
  and one email, not one each.

Each one is a notice in the console bell and `/editor/inbox`, linking to
`/editor/webhooks`, and an email to the same effect, titled "A webhook is
failing on (site)" or "A webhook was switched off on (site)". The server log
gets a warning too: "Webhook endpoint (id) (masked URL) is failing after (n)
failed deliveries in a row", or "… was switched off after (n) …". The
failures in between raise nothing. While a notice about an endpoint is still
unread, another of the same kind is not sent, so a flapping receiver is one notice and one email,
not one per publish. Opening `/editor/webhooks` marks your notices about the
site's endpoints read, so the next failure is news again. A successful
delivery resets the count, so a failure after it is a new "failing" notice.

**Who is told:** a standing platform admin, and anyone whose active
membership on the site is admin. A temporary platform admin is not, nor is
an erased account. The notice and the email name the endpoint by its
[masked URL](#see-or-change-an-endpoint-url), and never
carry the delivery's error: open the webhooks page for that.

**Turn the email off.** Open **Your settings** (`/editor/settings`), and under
**Email notifications** untick **Webhook failures — email me when a webhook
on a site I administer stops delivering or is switched off, or when a page
still shows an item after it was withdrawn**, then click
**Save preferences**. This mutes the email only: the bell notice still
appears. The same switch covers the emails about
[a withdrawn page that is still shown](#when-a-withdrawn-page-is-still-shown). The switch is one for your whole account, across every site you
administer, and is shown only to someone who would get these notices on some
site. It is on for every account until turned off; erasure sets it back to on,
and the whole **Export my data** file lists it under `notification_preferences`
([which sites the file covers](data-flows.md#subject-rights-workflows)).

The column behind the switch, `users.notify_on_webhook_failure`, came with
1.11; run `mix ash.migrate` when you upgrade. Rolling back to 1.10 is safe:
1.10 ignores the column and shows these notices in the bell as a neutral line.

Retractions are not part of this: they never count toward auto-disable, and
a lost one has its own notice (below). An endpoint subscribed to a
`security.*` event raises one more notice when it auto-disables: the
site's member admins get an `alerts_silenced` notice (`webhook_auto_disabled`),
which nothing mutes
([Silencing notices](security-alerts.md#silencing-notices)).

**If new content stops appearing on a site that a webhook rebuilds**, check
`/editor/webhooks` for a **Disabled** badge first. Fix the receiver, tick
**Active**, send a **Ping**, and **Redeliver** the deliveries it missed.

### Retractions are exempt

Three verbs take a document *off* a consumer: `<type>.unpublished`,
`<type>.archived` and `<type>.deleted`. When the document was published
before the action, a consumer that misses one keeps serving something the
site has withdrawn, so these are exempt from auto-disable. (`archived` and
`deleted` also fire for drafts. A draft was never delivered, so its tombstone
is an ordinary delivery.)

- **They still go to an auto-disabled endpoint.** An endpoint that has been
  failing `updated` deliveries for an hour and was switched off by the
  pipeline still receives the `unpublished` that follows. An endpoint an
  admin switched off (unticked **Active**) receives nothing; that was a
  decision, not a fault.
- **They retry longer**: **30 attempts**, starting 30 seconds apart and
  doubling up to one hour apart, which comes to about a day. An endpoint that
  has been auto-disabled for more than **7 days**
  (`retraction_stale_after_days`) gets one attempt, so a long-dead receiver
  cannot hold the queue for a day per retraction.
- **They never count against `consecutive_failures`.** A failing retraction
  cannot be what disables an endpoint, and one that gets through to an
  auto-disabled endpoint does not re-enable it.
- **When one exhausts its retries, an editor is told:**
  - every admin of the site gets a **"Retraction not delivered"** notice in
    the console bell and `/editor/inbox`. It names the document, the endpoint
    and the last error. It cannot be muted. It is not sent for an endpoint
    past the 7-day stale window, whose losses were announced while it was
    fresh; those still show on the trail.
  - the document's governance trail (`/editor/governance/:type/:id`, which
    the notice links to) shows a **Retractions not delivered** panel. The
    panel lists each failed delivery with its endpoint, attempt count and
    error. Once any later `unpublished`, `archived` or `deleted` of the same
    document reaches the same endpoint (a redelivery, or a later verb), the
    row shows when. A trashed document still has a trail for this reason.
    The JSON and CSV trail exports carry the same rows.
  - a failed retraction is **kept past the 30-day ledger retention**, and
    through the deletion of its endpoint, so the trail does not lose it.
    Past the retention window its payload is cut down to the tombstone's
    identity fields (`id`, `slug`, `locale`, `state`, `updated_at`), so a
    withdrawn body is not kept indefinitely; a redelivery after that sends
    the identity only.

Fix the receiver, then press **Redeliver** on the row in the trail's panel.
A row whose endpoint has since been deleted keeps its URL (shown masked), marked
"(deleted endpoint)", and has no **Redeliver** button
([Delete an endpoint](#delete-an-endpoint)).
`/editor/webhooks` lists only the 25 newest deliveries, and a retraction is
given up on about a day after it was sent.

### Ping and redeliver

- **Ping** sends a one-off `"ping"` test event to a single endpoint — it
  delivers even while the endpoint is inactive or auto-disabled, so you can
  verify a receiver before flipping it on (or diagnose one that's already
  off).
- **Redeliver** replays a recorded delivery — same endpoint, event, and
  payload — as a **new** ledger row. History is immutable; a redelivery never
  overwrites the original failed attempt. The original row is stamped
  `redelivered_at`, so **Redeliver failed** does not send it a second time.
  A delivery whose endpoint was
  deleted can't be redelivered and shows no button
  ([Delete an endpoint](#delete-an-endpoint)).

### Recover after an auto-disable

The delivery list shows the 25 newest rows, so sending back what an endpoint
missed one **Redeliver** at a time is impractical after a long outage, or
after `mix kiln.refire_all --notify` tripped auto-disable on a receiver that
answered `429` ([Re-render published content after an
upgrade](releasing.md#re-render-published-content-after-an-upgrade)). Each
endpoint's row has **Redeliver failed** for that. You need the admin role.

1. Fix the receiver, then tick **Active** on the endpoint again. Deliveries
   to a disabled endpoint aren't sent, so Kiln refuses to queue them until
   it is on.
2. In **Failed since (UTC)**, keep the time shown or pick an earlier one.
   While the endpoint is auto-disabled, the time shown is an hour before it
   was disabled. Enabling the endpoint keeps it there until you reload the
   page. Otherwise it is 24 hours ago.
3. Press **Redeliver failed**. The flash says how many it queued.

Which deliveries it sends again:

- **Failed deliveries created at or after that time.** It skips delivered
  ones, ones still retrying, and test pings.
- **The newest delivery of each document to this endpoint, and nothing a
  later one replaces.** Suppose a `page.updated` failed and the
  `page.unpublished` that followed got through. Resending the update would
  put the withdrawn page back at the receiver, so it is skipped. Of several
  failed deliveries of one document, only the last is sent.
- **Only documents that are still published**, for an event that carries
  a body (`published`, `updated`, `restored`). An endpoint you switched off
  by hand is sent no retractions, so if a page was unpublished, deleted or
  purged while it was off, its failed `page.updated` is skipped rather than
  sent. Retractions, release and other domain events, and taxonomy events
  are sent as they are.
- **Each one once.** A row sent again, by this button or by its own
  **Redeliver**, is marked as such (`redelivered_at`), and pressing the
  button again does not resend it. Two admins pressing at once can't both
  send it either. A retraction resent from the
  [governance trail](governance-dashboard.md) is not marked, but its resend
  is a later delivery of the same document, so the rule above leaves the
  failed row out.
- **100 at a time, two seconds apart**, so a receiver that was rate-limiting
  isn't handed the whole backlog at once and tripped again. If the flash
  says more remain, press it again.

Each resend goes through the same path as **Redeliver**: a new delivery row
with the same event and payload, signed with the endpoint's current secret.

The form is shown on each endpoint's row to admins only, and not while that
endpoint's edit form is open. The time is read as UTC.

What can go wrong (the flash text):

- **"Enable this endpoint first: deliveries to a disabled endpoint aren't
  sent."** The endpoint is still off (auto-disabled or unticked). Tick
  **Active**, save, and press again.
- **"Enter the date and time to redeliver from."** The **Failed since (UTC)**
  field was empty or not a date and time.
- **"No failed deliveries to send again since then. Events from while the
  endpoint was disabled were never recorded: re-announce the site, or have
  the receiver read /api/sync."** Nothing matched: every failed row since
  that time was already sent again, superseded by a later delivery of its
  document, or for a document no longer published. Pick an earlier time, or
  catch the receiver up as described below.
- **"Queued N failed deliveries to send again. More remain: redeliver again
  for the next batch."** More rows matched than one press sends (100 by
  default). Press it again once the receiver has taken these.
- **"Couldn't redeliver that webhook."** The endpoint was deleted after the
  page loaded, or you no longer hold the admin role on this site. Reload the
  page.

**What it can't recover:** events dispatched while the endpoint was off. A
disabled endpoint gets no delivery row for them (only retractions are still
sent to it, see [Retractions are exempt](#retractions-are-exempt)), so there
is nothing to resend. To catch a receiver up on a whole site, re-announce the
site with `mix kiln.refire_all --notify --site <slug>` (on a release,
`KilnCMS.Firing.Sweep.run_org("<org uuid>", notify: true)`). Every endpoint
of the site receives that round. Or have the receiver read
[`GET /api/sync`](api.md#sync-delta-api) from its last cursor.

From code: `KilnCMS.CMS.redeliver_failed_webhook_deliveries(endpoint_id,
since, actor: admin, tenant: org_id)` returns `{:ok, %{queued: n, more:
boolean}}`. It is admin-only and refuses a call without a tenant
(`KilnCMS.Webhooks.Redelivery`).

## Delivery history

`/editor/webhooks` shows the 25 most recent deliveries across all of an
org's endpoints: timestamp, event, target endpoint (its URL masked), status
(delivered/retrying/failed), attempt count, last HTTP status, and last error.
Delivery rows are retained for **30 days**, then pruned by a nightly job (per
org, so one site's retention sweep never touches another's history). A failed
retraction is the exception: it is kept, because it is on the document's
governance trail.

**The log keeps an endpoint's URL masked only** (#2794). Each row stores the
host and, for a longer path, its last four characters, and so does the payload of
a test ping. Rows from before the upgrade were masked by its migration, which
can't be undone; a full URL that an older node writes during a rolling deploy is
masked by a job afterwards. While the endpoint exists, its rows show the
URL it has now, masked, also those sent before you changed it. Once it is
deleted, or its URL can't be read, they show the copy stored with the delivery.

After a rollback, a delivery can have a status only the newer release knows.
It is shown with its stored status and no **Redeliver**. It isn't sent, and it
is kept past the 30 days, until a release that knows the status runs again.

Each row is one delivery to one endpoint, and `delivered_at` is when that
endpoint answered 2xx. For an `unpublished`, the latest `delivered_at` across
the endpoints is when the last consumer heard about the withdrawal. Whether its
page then changed is a separate question
([Check that the page really changed](#check-that-the-page-really-changed)).

## Check that the page really changed

A delivered webhook says your site **received** a change. It doesn't say the
page shows it: a site can answer 200 and go on serving what it had. With a
**page check** (a read-back check, [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951)), Kiln
requests the page after the webhook is answered and records what it showed.

Nothing is requested until an admin approves an address, and the site has to
put a small marker on its pages. So this takes two people, or one person twice:

| Who | Does what |
| --- | --- |
| Developer of the consuming site | [Adds the marker](#add-the-marker-to-your-pages) and says what happens to a withdrawn page |
| Admin of the Kiln site | [Approves the page address](#approve-a-page-address) and [reads the results](#read-the-results) |

Add the marker first. Without it every check ends as **Can't tell**.

### Add the marker to your pages

1. **Put one meta tag in the page's `<head>`**: the document's id, an `@`, and
   its `updated_at` copied as it is.

   ```html
   <meta name="kiln-revision" content="3f0c2b1e-6f0a-4c7d-9a53-0d1f5e8b7a11@2026-12-19T17:17:27.123456Z">
   ```

2. **Take both values from the response the page was rendered from.** For the
   `json` artifact:

   ```js
   const res = await fetch(`https://cms.example.com/api/content/post/${slug}`);
   const artifact = await res.json();
   const marker = artifact.updated_at && `${artifact.id}@${artifact.updated_at}`;
   // Write the tag only when `marker` is set.
   ```

   A page built from JSON:API uses that document's `id` and `updated_at`, and
   one built from GraphQL uses `id` and `updatedAt`. Never copy the value from the
   webhook onto a page built from something else: the page would claim a
   revision it doesn't show. If `updated_at` is missing from the artifact,
   leave the tag out
   ([when it is absent](headless-consumer-guide.md#tell-how-recent-an-artifact-is)).
3. **Agree with the Kiln admin what a withdrawn document's page does.** There
   are two choices:
   - **The page answers 404 or 410.** Nothing to add.
   - **The page stays**, for example to say that the article was withdrawn. It
     then carries the document's id and the word `withdrawn`. Keep the id from
     the webhook's `data.id`, since the artifact is gone by then:

     ```html
     <meta name="kiln-revision" content="3f0c2b1e-6f0a-4c7d-9a53-0d1f5e8b7a11@withdrawn">
     ```

   Only dropping the marker is not one of the choices. It never counts as
   withdrawn, because a site that never had a marker would pass.
4. **Let the request through.** It is an ordinary `GET` with the user agent
   `KilnCMS-ReadBack` and no cookie or credential. The page must answer 200
   itself: not a redirect, a sign-in or a bot challenge. Kiln reads the first
   256 KB, so keep the tag near the top.
5. **Check it.** The two commands must name the same id and time:

   ```bash
   curl -s https://www.example.com/blog/hello-world | grep kiln-revision
   curl -s 'https://cms.example.com/api/content/post/hello-world?fields=updated_at'
   ```

### Approve a page address

You need the admin role on the site.

1. Open **Webhooks** (`/editor/webhooks`) and find the endpoint that feeds the
   site. Each endpoint in the **Kiln (signed JSON)** format has a **Page
   checks** section. A Slack endpoint has none, since it hears about no content.
2. Press **Add a page address** and choose the **Content type**. An endpoint
   takes one address per content type.
3. Enter the **Page address** of one item, with placeholders where its values
   go:

   ```
   https://www.example.com/{locale}/blog/{slug}
   ```

   It must start with `https://` and contain `{slug}` or `{id}`; `{locale}` is
   optional. Placeholders go in the path only. A port, a query string, a
   fragment (`#…`), a user name or a private host is refused.
4. Under **When an item is withdrawn**, choose what the site agreed to: **the
   page answers 404 or 410**, or **the page stays and carries the withdrawn
   marker**.
5. If a warning says **This endpoint isn't sent …**, edit the endpoint and tick
   those events. Every change is checked only when the endpoint gets the
   type's `published`, `updated`, `unpublished`, `deleted` and `restored`
   events.
6. Press **Save and allow checks**. The address is listed as **On**. Saving is
   the approval: from the next change on, Kiln requests that type's pages.
7. Publish or edit an item of that type, then open its governance page. Its
   first check should end as **Change seen**.

To change an address or the condition later, press **Edit**. Checks still
running for the old address end as **Replaced**. **Switch off** stops the
requests and keeps the address; **Remove** deletes it. Past results are kept
either way.

**A save approves exactly what the form showed.** If another admin changed the
address, the condition or the switch meanwhile, the save is refused and the
form shows the current values: check them, then save again. **Switch on** is
refused the same way when the address or the condition is no longer the one on
your page. **Switch off** always works.

### Read the results

Open the item's governance page (**Governance**, then the item) and find **What
consumer pages showed**. There is one row per change and approved address. It
shows the newest 50 and says how many there are; **Export trail (JSON)** has
them all.

| Result | What it means | Code |
| --- | --- | --- |
| **Change seen** | Kiln requested the page and it showed the expected revision or a newer one, or the withdrawal as agreed | `verified` |
| **Still the old version** | The page showed an older revision at the last look | `stale` |
| **Still shown** | The page still showed the withdrawn document at the last look | `stale` |
| **Change not seen** | The page was missing, or said the document was withdrawn, while it was live | `stale` |
| **No usable answer** | No connection, a timeout, a 401, 403 or 429, another 4xx, or a 5xx | `unreachable` |
| **Can't tell** | The page answered, but that proves nothing (see below) | `unsupported` |
| **Webhook not delivered** | The webhook was given up on, so the page was not looked at | `not_delivered` |
| **Replaced** | A newer change took its place, or the address was changed, switched off or removed | `superseded` |
| **In progress** | There may be more looks; the row says what the last one found and when the next is | `in_progress` |
| **Ended without an answer** | The check lost its place (a node stopped, say) and no look was finished in time | `no_answer` |

The JSON export, [`mix kiln.propagation`](#see-how-a-whole-site-is-doing) and the
[telemetry event](observability.md#read-back-checks) use the codes (the task
writes them with hyphens, such as `no-answer`). **Still the old
version**, **Still shown** and **Change not seen** share the code `stale`; in the
export, the last look's `reason` tells them apart.

**Say what was seen, and no more.** The record supports "Kiln requested this
page at 14:02 and it showed the expected revision". It doesn't support "readers
saw it": each look is one anonymous request from Kiln's server, and another CDN
region, a browser cache or an open tab may differ.

**Time taken is a range.** The page changed some time between two looks, so a
row reads "between 20.0 s and 50.0 s", or "at most 5.0 s" when the first look
found it right.

### When a withdrawn page is still shown

When the check of a withdrawal ends as **Still shown**, the site's admins are
told, so nobody has to go and look
([#3980](https://github.com/The-Verscienta/kiln_cms/issues/3980)):

- **In the bell and `/editor/inbox`:** "A withdrawn page was still shown", with
  the item's title, the endpoint by its
  [masked URL](#see-or-change-an-endpoint-url) and the time of the last look. It
  opens the item's governance page.
- **By email**, with a link to the same page. The email gives the item's content
  type, not its title: the title may be what you withdrew.

There is one notice and one email per check, not one per look, so two endpoints
that both still show the item send two. A check that expires while its last look
still showed the item counts too. **No usable answer** and **Can't tell** send
nothing, and nor does a check overtaken before the notice went out: the item is
live again, or a newer check of the page is open.

**It says what was seen, and when.** Kiln doesn't look at the page again after
the check has ended, so the page may have changed since. The notice is marked
read when a newer check of the same item at the same endpoint opens, or finds
the page right.

The people told are the ones who hear about
[webhook failures](#failure-alerts), and the same switch in **Your settings**
turns the email off. The bell notice still appears.

**What to do:** open the governance page and expand the looks. Then remove the
page on the consuming site, or clear its cache, and open the address yourself to
be sure. Redelivering the webhook sends the withdrawal again, but doesn't start
a new check.

### When Kiln looks

The first look comes about five seconds after the endpoint's 2xx, later in a
large release so the site isn't hit all at once. The next ones follow after 15
and 30 seconds, then 1, 2, 5, 10, 15, 30 and 60 minutes: ten looks over about
two hours. The check ends at the first look that finds the page right. Any
other result is final only after the last look.

Each host gets at most one request every two seconds from each Kiln node.

### When a 404 counts as a withdrawal

A mistyped address answers 404 too, and so does a page that was lost weeks
before its document was withdrawn. So a 404 or 410 counts only when all of
these hold:

- **the 404 was agreed** for this address;
- **the page was last seen with this document**, at this exact address, by an
  earlier check;
- **it is seen twice**, at least 30 seconds apart.

While the document is live, a 404, a redirect or a page without its marker
takes that proof away. A timeout, a 401, 403 or 429, or a 5xx leaves it as it
was. After a republish, a rename or a new address, the page must be seen
there again. Until then a withdrawal's 404 reads **Can't tell**. Publish or
edit the document once while the address is approved, and wait for **Change
seen**, before you count on the proof of a withdrawal.

[ADR 0119](decisions/0119-a-consumers-page-is-verified-only-by-a-revision-marker-it-shows-and-a-missing-marker-is-never-proof.md)
says why the marker is the only proof.

### What page checks can't do

- **Changes that don't move `updated_at`.** An edit to an embedded fragment, a
  changed setting or a computed field renders the page again without writing the
  document, so no check is made.
- **Gated documents.** Members-only and passphrase-locked documents are not
  checked, since Kiln asks as an anonymous visitor.
- **Private sites.** Kiln doesn't request an address on a private network, and
  can't sign in.
- **A redelivery doesn't start a check again.** A check that has ended stays as
  it is; the next change gets a check of its own.
- **A page that is right after more than two hours** stays recorded as it was
  at the last look.
- **Nodes with clocks that differ.** With several Kiln nodes, two changes of one
  document made close together can be put in the wrong order if the nodes'
  clocks differ by more than the time between them. Keep the clocks in step.
- **Results are kept for 90 days**
  (`config :kiln_cms, :readback, retention_days:`, set when Kiln is built).
  Only the few needed to judge a later withdrawal are kept longer. Export the
  trail if you need the evidence for longer.

### If a result isn't what you expected

| What you see | Likely cause |
| --- | --- |
| No checks at all for an item | No address is approved for its type, it is switched off, the endpoint doesn't get the event, or the document isn't public |
| **The page carried no revision marker** | The tag is missing, is added by JavaScript in the browser, or comes after the first 256 KB |
| **The page's revision marker was unreadable, or not one Kiln issued** | The value is not `<id>@<updated_at>`, or the time is newer than the document's own |
| **The page carried the marker of another document** | The address leads somewhere else, or the site fell back to another locale's document |
| **The page redirected, and Kiln does not follow** | A trailing slash, `www` or a locale redirect. Approve the final address |
| **The page answered with a status that is not a page** | A sign-in, a bot challenge or a server error. Let `KilnCMS-ReadBack` through |
| **The host pointed to a private address** | The name resolves to an internal address |
| **The page showed a revision that can't be told apart from an earlier one** | The document's `updated_at` wasn't newer than one already recorded, usually after a server clock was set back. The next edit clears it |
| Every check stays **In progress** and is never looked at | The deployment sets its own Oban `queues:` list without `readback` ([deploy.md](deploy.md)) |

When an address is refused, the message under the field says why: "must start
with https://", "must contain {slug} or {id}", "must not name a port", "must
not have a query string", "hostname could not be resolved" or "already has a
page address for this endpoint".

### See how a whole site is doing

`mix kiln.propagation` prints a `read-back` line for each kind of change that
had a check in the window: `withdraw`, `publish` and `update` (a live edit).

```bash
mix kiln.propagation --kind withdraw --days 7
```

```
Propagation for org 6d1c…, last 7 day(s):
withdraw   n=42  p50=0.38s  p95=1.92s  max=4.10s  lost=0  no-endpoints=3  open=1
withdraw  read-back  verified=40  p50=9.10s  p95=64.00s  max=301.20s  in-progress=1  unresolved=3 (stale=1 unreachable=2)  superseded=4
```

The first `withdraw` line is about the webhooks: how long until the last
endpoint answered. The `read-back` line is about the pages. Leave `--kind` out
for all three kinds. Without `--days` the window is 7 days, and without
`--org-id <site id>` the site is the default one.

On the `read-back` line, the times cover verified checks only, from the change
to the look that saw it, which is the longest it can have taken. `unresolved`
is counted apart and is never part of a time. In a release, which has no `mix`, call
`KilnCMS.Readback.summary(org_id, kind: :withdraw)` from a remote console
(`bin/kiln_cms remote`), with `KilnCMS.Accounts.default_org_id()` as `org_id`
for the default site. It covers the last 7 days unless you pass `since:`.

### Approve an address from code

`KilnCMS.CMS.create_readback_target/2`, `update_readback_target/3` and
`destroy_readback_target/2` are the same admin acts, with the same refusals:

```elixir
alias KilnCMS.{Accounts, CMS}

site = Accounts.default_org_id()
admin = Accounts.get_user_by_email!("you@example.com", authorize?: false)

endpoint =
  CMS.list_webhook_endpoints!(actor: admin, tenant: site)
  |> Enum.find(&(CMS.WebhookEndpoint.url(&1) == "https://www.example.com/webhooks/kiln"))

CMS.create_readback_target!(
  %{
    endpoint_id: endpoint.id,
    document_type: "page",
    url_template: "https://www.example.com/{locale}/{slug}",
    withdrawal_condition: :gone
  },
  actor: admin,
  tenant: site
)
```

`withdrawal_condition` is `:gone` (404 or 410, the default) or `:marker`. No
API or MCP tool can approve an address.

## Configuration

```elixir
# Days an endpoint may sit auto-disabled before a retraction to it gets one
# attempt and no console notice (default 7)
config :kiln_cms, KilnCMS.Webhooks, retraction_stale_after_days: 7

# Exhausted deliveries in a row before auto-disable (default 10)
config :kiln_cms, KilnCMS.Webhooks, auto_disable_after: 10

# Delivery ledger retention, in days (default 30)
config :kiln_cms, :webhooks, delivery_retention_days: 30

# Redeliver failed: rows sent per press (default 100) and seconds between
# two of them (default 2)
config :kiln_cms, KilnCMS.Webhooks.Redelivery, cap: 100, spacing: 2

# SSRF guard (see config/prod.exs for the production defaults)
config :kiln_cms, KilnCMS.Webhooks.SafeUrl,
  require_https: true,
  resolve_dns: true

# Days a page check is kept (default 90); read when Kiln is built
config :kiln_cms, :readback, retention_days: 90

# Whether a boot queues the job that clears endpoint URLs still stored in
# plaintext, ten minutes later (default true). Turn it off for a rolling deploy
# that takes longer (docs/releasing.md, "Rolling back past encrypted webhook
# URLs"). Set in config/project.exs; there is no environment variable
config :kiln_cms, :webhook_url_backfill_on_boot, true
```

## Multi-tenancy

Endpoints and deliveries belong to one organization ([epic #336](https://github.com/The-Verscienta/kiln_cms/issues/336)): a publish only fans out to
its own site's subscribed endpoints, and the admin panel only ever shows the
current org's endpoints and history.

### Calling the endpoint actions from code

`KilnCMS.CMS.update_webhook_endpoint/3`, `destroy_webhook_endpoint/2` and
`rotate_webhook_secret/2` are admin acts on one site's endpoint. Read the
endpoint inside that site (`tenant:` set on the read) and pass the same
`tenant:` to the write, as the console does. Ash takes a write's tenant from
the caller's `tenant:`, else from the read that returned the record, so a
record read without a tenant gives a write with none.

**Read an endpoint's URL with `KilnCMS.CMS.WebhookEndpoint.url/1`, never as
`endpoint.url`** (#2794). Until a later release drops the old plaintext column,
that column can hold a newer URL than the encrypted one, and only `url/1` knows
which counts. It returns `nil` for a URL that can't be decrypted. A query that
selects its fields must select the two it needs, or it raises:

```elixir
alias KilnCMS.CMS
alias KilnCMS.CMS.WebhookEndpoint

query = Ash.Query.select(WebhookEndpoint, [:id | WebhookEndpoint.url_fields()])

for endpoint <- CMS.list_webhook_endpoints!(query: query, actor: admin, tenant: site) do
  {endpoint.id, WebhookEndpoint.url(endpoint)}
end
```

An endpoint can't be filtered or sorted by `url` any more: the same URL encrypts
to different bytes each time, so such a query is refused. Read the endpoints and
compare in Elixir. Setting the URL has not changed: pass `url:` to
`create_webhook_endpoint/2` or `update_webhook_endpoint/3`. To show or log one,
pass it through `KilnCMS.Webhooks.display_url/1`.

- **A release is strict.** Every release is compiled with strict tenancy
  (`config :kiln_cms, :strict_tenancy, true`): a read or write with no tenant
  is refused, and a write with one only reaches that site's rows.
- **A fail-open build refuses the cross-site write too (#2385).** A build
  compiled with `strict_tenancy: false` (the legacy rollout setting, and the
  main test suite) answers a tenant-less read with every site's endpoints.
  The admin check on these three actions judges the request's site (the
  default site when there is no tenant), never the endpoint's, so each action
  also refuses an endpoint that is not in the request's site, with "is not a
  webhook endpoint of this site". Reads are not covered: in that build a
  tenant-less read of any admin-only resource crosses sites, so such a build
  is supported for a single site only
  ([Fail-open builds are single-site only](multi-tenancy.md#fail-open-builds-are-single-site-only)).
- **`rotate_webhook_secret/2` refuses a Slack-format endpoint** with "Slack
  endpoints have no signing secret to rotate: regenerate the URL in Slack,
  then set it on this endpoint" (#3807).
