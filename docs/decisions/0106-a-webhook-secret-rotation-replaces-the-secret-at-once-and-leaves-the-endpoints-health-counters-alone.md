# 0106. A webhook secret rotation replaces the secret at once and leaves the endpoint's health counters alone

- **Status** — accepted (2026-12-11), recording the choices that shipped with
  #2347 in 1.9.0.
- **References** — [#2347](https://github.com/The-Verscienta/kiln_cms/issues/2347)
  and [#2381](https://github.com/The-Verscienta/kiln_cms/pull/2381), the
  rotation itself; [#2382](https://github.com/The-Verscienta/kiln_cms/issues/2382),
  which asked for this record. `KilnCMS.CMS.WebhookEndpoint`'s `:rotate_secret`
  action (`KilnCMS.CMS.rotate_webhook_secret/2`),
  `KilnCMS.CMS.WebhookEndpoint.secret/1`,
  `KilnCMS.Webhooks.timestamped_signature/3`,
  `KilnCMS.Webhooks.DeliveryWorker` and `KilnCMS.Webhooks.auto_disable_after/0`.
  The guide is [Rotate a webhook signing secret](../webhooks.md#rotate-a-webhook-signing-secret).
- **Changelog** — [1.9.0, Added](../changelog/v1.9.0.md#webhook-rotate-secret).

## The problem

Every Kiln-format delivery carries `x-kilncms-webhook-signature: t=<unix
seconds>,v1=<hex>`, an HMAC-SHA256 under the endpoint's own secret
(`secret_encrypted`, a `KilnCMS.Keys.Vault.Ciphertext`). Before #2347 the only
way to change a secret was to delete the endpoint and add it again, which lost
its events, its delivery history and its health. `:rotate_secret` replaces the
secret in place. Two questions came with it, and both have an obvious
alternative that a later change will be tempted to take:

1. Should the old secret keep working for a while, so a receiver can switch
   without dropping a delivery? Stripe-style receivers already parse a header
   with more than one `v1=` signature (Kiln's own
   `KilnCMS.Billing.Providers.Stripe.Signature` does), so signing each
   delivery under both secrets during a window looks cheap.
2. Should a rotation reset the endpoint's health, `consecutive_failures` and
   `auto_disabled_at`, the way any admin edit through `:update` does?

## Decision

- **No dual-secret window.** `:rotate_secret` writes a new ciphertext over the
  old one, and every delivery attempt after the write signs with the new
  secret only. Deliveries sign at send time (the worker reads the endpoint's
  secret per attempt), so queued deliveries and retries switch too. An attempt
  already on the wire when the rotation commits can fail and is retried under
  the new secret.
- **The old secret is never decrypted.** The action does not read it, so an
  endpoint whose secret no longer opens (its `SECRET_KEY_BASE` was lost, see
  `docs/secrets-rotation.md`) can be rotated back to health.
- **Receivers that cannot afford a gap accept both secrets themselves.** The
  guide's steps put the overlap on the receiver's side: accept either secret,
  rotate, copy the new one in, drop the old one. Kiln never vouches for the
  old secret after the click; the receiver decides how long it trusts it.
- **Health counters are left as they are.** `:rotate_secret` sets
  `secret_encrypted` and nothing else (`accept []`): `consecutive_failures`
  and `auto_disabled_at` keep their values, and an auto-disabled endpoint
  stays off.

## Rejected

- **A grace period that signs with both secrets.** Rotation is the remedy for
  a leaked secret. While the window lasts, whoever holds the leaked secret
  can still forge deliveries the receiver accepts, and a receiver that
  checks "any `v1=` matches" cannot tell which secret signed. It also costs
  more than it looks: a second ciphertext column and its expiry (a
  migration), `mix kiln.vault.reencrypt` coverage for that column across a
  `SECRET_KEY_BASE` rotation, a header carrying two signatures for every
  format and every receiver whether or not it wanted one, and a way to end
  the window early when the leak is confirmed. The receiver-side overlap
  gives the same no-gap switch to those who need it, and nothing to those
  who don't.
- **An optional window, off by default.** The same column, migration and
  re-encrypt coverage for a setting the leak case must never use.
- **Resetting the counters on rotation.** The counters describe the
  receiver, not the secret. Clearing them would hide a receiver that is
  failing for an unrelated reason, and re-enabling an auto-disabled endpoint
  would start deliveries to a receiver that does not have the new secret
  yet, every one of which fails. An admin who wants the endpoint back on
  ticks **Active**, which goes through `:update` and does reset the count.

## Consequences

- An endpoint near the limit (`auto_disable_after/0`, 10 exhausted deliveries
  in a row by default) can be auto-disabled by deliveries that exhaust their
  retries while the receiver still holds the old secret. The guide says to
  update the receiver promptly and check the row afterwards. Retractions still
  reach an auto-disabled endpoint (#1926), so a document taken down during the
  gap is retracted once the receiver has the new secret.
- A receiver without the two-secret overlap rejects every delivery between the
  click and its own update. An ordinary delivery gets 5 attempts over about a
  minute and a half (`KilnCMS.Webhooks.DeliveryWorker`, Oban's default
  backoff), then is marked failed and counts once toward auto-disable; only a
  retraction retries for about a day. Failed deliveries can be redelivered
  from the console once the receiver has the new secret.
- The rotation is an admin act recorded in the site's security log
  (`webhook_secret_rotated`, #2383), in the rotation's own transaction, and,
  for an endpoint subscribed to `security.*` events, raises the
  `webhook_secret_rotated` silencing notice (#2245). Creating, re-pointing
  and deleting an endpoint are not in the security log; this record does
  not decide whether they should be.

## When to revisit

- Receivers that cannot run two secrets at once and cannot drop a delivery
  during the switch: a real integration that loses data in the gap, and
  cannot be fixed on its side, reopens the grace period. It would then be
  scoped to a non-leak rotation (an explicit "scheduled rotation" with a
  short, fixed window), never to the button the leak case uses.
- A failure count that a rotation routinely tips over, seen in practice:
  that argues for pausing the auto-disable count for a short time after a
  rotation, not for resetting it.
