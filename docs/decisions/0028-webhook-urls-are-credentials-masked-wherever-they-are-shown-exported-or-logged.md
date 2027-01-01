# 0028. Webhook URLs are credentials, masked wherever they are shown, exported or logged

- **Status** — accepted (2026-11-12). Amended 2026-12-31 (#2794): URLs are
  encrypted at rest and the delivery ledger is masked; see "Amendment".
- **References** — [#2245](https://github.com/The-Verscienta/kiln_cms/issues/2245)
  (part 2, PR #2793), [#2796](https://github.com/The-Verscienta/kiln_cms/issues/2796);
  the open follow-up [#2794](https://github.com/The-Verscienta/kiln_cms/issues/2794)
  (encrypt URLs at rest, scrub them on staging clones); the threat model's
  URL-disclosure bullet.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md)
  (#2793).

## The problem

A webhook endpoint's URL was treated as configuration: shown in full on the
Webhooks page, pre-filled in its edit form, named in the delivery history,
the governance trail and its exports, the "Retraction not delivered" notice
and the log line behind it.

For many receivers the URL is the secret. A Slack, Teams, Discord or Zapier
incoming webhook carries its token in the path or query, and Slack checks no
signature at all, so whoever holds the URL can post into the channel. #2793
added Slack-format endpoints for security alerts, which made this the normal
case rather than an edge case. Every admin of the site, every reader of an
export and everyone with log access could copy the credential.

The tempting fixes are narrower: mask only Slack-format endpoints, or mask the
page and leave exports and logs alone.

## Decision

**A webhook URL is a credential everywhere, for every format.** Any surface
that shows, exports or logs one shows `KilnCMS.Webhooks.display_url/1`, and
the full URL leaves the database only to be posted to, or on an admin's
explicit re-read.

- **One masking rule.** `display_url/1` keeps the scheme, host and a
  non-default port, then `/…/` and the last four characters of the path and
  query when those are at least 16 characters long, otherwise the host alone.
  Userinfo is always dropped; anything without a scheme and host is `••••`.
  It is idempotent, so a value masked twice is unchanged. It applies to every
  endpoint whatever its format, so no surface has to know which receivers
  embed a token.
- **Where it applies today.** The Webhooks list, the delivery history and the
  screen-reader labels of the secret buttons (`KilnCMSWeb.WebhookLive`); a
  document's governance trail and its JSON and CSV exports
  (`KilnCMS.Governance`, `KilnCMS.Webhooks.lost_retractions/3`); the
  `retraction_lost` notice and its log line
  (`KilnCMS.Webhooks.RetractionLost`). The JSON export carries `endpoint_id`
  beside the masked URL, because two endpoints on one host whose paths end
  alike mask to the same text; the CSV export has the masked URL only.
- **Reveal is a re-read.** **Reveal URL** reads the endpoint again as the
  admin, under the current site as tenant, so a demoted admin or an id from
  another site reveals nothing. The revealed URL lasts for that LiveView
  session.
- **The edit form never pre-fills.** It shows "Current URL" masked and an
  empty field; leaving it blank keeps the URL and is not a URL change, so it
  raises no `webhook_changed` notice
  ([ADR 0027](0027-security-alerts-derive-from-the-audit-log-and-turning-a-sites-alerts-down-is-never-silent.md)).
- **Kept out of `inspect`, changeset logs and errors.**
  `KilnCMS.CMS.WebhookEndpoint.url` and the ledger snapshot
  `KilnCMS.CMS.WebhookDelivery.endpoint_url` are `sensitive?: true`, and the
  URL validation (`lib/kiln_cms/cms/validations/webhook_url.ex`) reports no
  `value`.
- **Payloads say no more than they did.** The Kiln-format `"ping"` still
  carries `endpoint_url`: webhook payloads are additive-only under 1.x, and
  the receiver already holds its own URL. A Slack-format ping carries the
  site's name instead (`KilnCMS.Webhooks.ping/1`), because it is posted into
  a channel other people read. No security-alert payload carries a URL; a
  silencing notice names the endpoint by id.

The rule for a future surface: if it names a webhook endpoint to a person, a
file or a log, it calls `display_url/1` and, where two rows must be told
apart, carries `endpoint_id`.

## Rejected

- **Mask Slack-format endpoints only.** Teams, Discord, Zapier and many custom
  receivers on the Kiln format embed tokens too, and Kiln cannot tell which.
  A per-format rule is also one more thing each new surface has to get right.
- **Mask on the page but not in exports or logs.** Exports leave the
  installation and logs go to third-party aggregators; both outlive the
  session that produced them.
- **Pre-fill the edit form and mask it client-side.** The value would still be
  in the HTML sent to the browser.
- **Drop `endpoint_url` from the Kiln ping.** It would break a receiver that
  reads it, for a value the receiver already knows.
- **Stop keeping the URL in the delivery ledger.** The snapshot is what names
  an endpoint on the governance trail after the endpoint is deleted, and a
  redelivery copies it onto the new ledger row. Encrypting it at rest is the
  follow-up (#2794), not deleting it.

## Consequences

- At rest the URL is still plaintext: `webhook_endpoints.url` and
  `webhook_deliveries.endpoint_url`, and a Kiln-format ping's ledger payload.
  A database dump, backup or staging clone carries every URL, and
  `KilnCMS.Staging.Scrub` deactivates endpoints without replacing their URLs.
  #2794 tracks encrypting them and scrubbing them on clones.
- `retraction_lost` notifications written before #2793 held the full URL in
  their excerpt. A data migration masks them
  (`20261227093012_mask_retraction_lost_excerpts`, #2795). It carries a copy
  of the masking rule, so a later change to `display_url/1` does not reach
  what it wrote. Database backups taken before it still hold those URLs, and
  a node left running a release before v1.10.0 can store another after it.
- Two endpoints on one host can look identical on the page; an admin tells
  them apart by Reveal or by their events, the JSON export by `endpoint_id`.
- A delivery is always posted to the endpoint's **current** URL
  (`KilnCMS.Webhooks.DeliveryWorker` reads the endpoint at send time); the
  ledger snapshot only names it.
- A failed delivery's `last_error` is one of Kiln's own messages
  (`endpoint returned HTTP 503`), a `KilnCMS.SafeFetch` refusal reason, which
  names no URL, or what `KilnCMS.FetchError` keeps of the HTTP client's error:
  a transport error's reason, or the kind of any other (`:invalid_request_target`).
  *Corrected 2026-12-27:* this ADR first said that a client's error carries no
  URL. A transport error doesn't, but a client that refuses to send a request
  quotes its path and query, or the header it refused, and that text was
  stored. `20261227160000_drop_quoted_requests_from_stored_errors` cuts it out
  of the rows already stored. A backup made earlier still holds it, and so
  does a row that a node on an older release writes after the migration ran.
- A webhook URL whose path or query a client would refuse to send is refused
  when it is saved. An endpoint that already has one stays editable; its
  deliveries fail until the URL is changed.
- `SafeFetch` names a refused redirect by the origin it came from, not by its
  URL. Webhook deliveries follow no redirects.

## Amendment (2026-12-31, #2794): the URL is encrypted at rest, and the ledger keeps the masked form

The first Consequence above, that the URL is plaintext at rest, no longer
holds. The decision stands and now reaches the database:

- **The endpoint's URL is vault ciphertext** (`webhook_endpoints.url_encrypted`,
  `KilnCMS.Keys.Vault.EncryptedString`), under the same key as its signing
  secret. This is the first of three releases. The plaintext column stays, for
  nodes of the previous release, and `KilnCMS.Webhooks.UrlBackfill` empties it
  after the deploy. A later release stops reading it, and the one after drops
  it. Until then `KilnCMS.CMS.WebhookEndpoint.url/1` is the one place that
  decides between the two.
- **The ledger stores `display_url/1`, not ciphertext.** "Rejected" says the
  snapshot would be encrypted, not deleted. It is masked instead. Nothing
  delivers to it, and what it is for, naming an endpoint after its deletion,
  needs no more than every surface already shows. A second encrypted copy would
  have to be re-encrypted on each key rotation and would outlive the URL's own
  replacement. Masking the existing rows can't be undone.
- **The Kiln ping still tells the receiver its full URL**, for the reason given
  above. The stored payload is masked, and the worker puts the URL in as it
  sends, before signing.
- **A staging clone gets neither.** `KilnCMS.Staging.Scrub` gives every endpoint
  an address under `.invalid` and a new signing secret.

What it costs:

- Losing `SECRET_KEY_BASE` now loses the URL as well as the secret. A delivery
  to such an endpoint is refused, and an admin enters the URL again.
- The column can't be filtered or sorted on.
- Rolling back needs `KilnCMS.Webhooks.UrlBackfill.revert/0` first
  ([releasing.md](../releasing.md#rolling-back-past-encrypted-webhook-urls)).
- Backups and dumps taken before the upgrade still hold every URL in full. The
  remedy is a new URL from the provider.
