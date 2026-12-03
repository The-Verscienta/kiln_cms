# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Changed

<a id="second-factor-sign-in-log"></a>

- **The security log records which second factor a sign-in dealt with (#2826).** A `sign_in` or `sign_in_failed` event at the second-factor prompt now carries a `second_factor` metadata key, and the [Security log](../security-events.md) page shows it as a sub-line under the event — "Authenticator app", "Passkey" or "Recovery code". Before this, every refused second factor recorded the same opaque `method="second_factor"`, `reason="invalid_code"`, so a reviewer could not tell a mistyped authenticator code from a failed passkey step-up, and a successful sign-in recorded only its first factor.
  - **On a success (`sign_in`).** The value is exact, taken from the verified account: `totp` for an authenticator code, `recovery` for a spent recovery code (which also writes its own `recovery_code_used` event), `passkey` for a passkey step-up. A one-factor sign-in carries no such metadata, so the key is absent and the event shape is unchanged.
  - **On a refusal (`sign_in_failed`).** The value names the channel the refused step came through, not the factor the person meant to use: `totp` for the code form and `passkey` for the step-up. The code form is a single field that takes either an authenticator code or a recovery code, so a wrong recovery code is honestly recorded as `totp` — the two cannot be told apart at the prompt. The key is absent on a `sign_in_failed` that was not at the second-factor prompt (a wrong password, a human-verification refusal, a breached password at sign-in).
  - **What did not change.** No migration: `second_factor` is a new allowlisted key on the existing event `metadata` map, which names no person. The CSV export columns are unchanged — metadata has never been in the export — and no JSON:API or GraphQL surface exposes these events, so there is no API change. Rolling the pin back is safe; an older node simply stops recording the key.

<a id="headless-sign-in-error-locale"></a>

- **Headless sign-in error detail strings are localizable (part of #3506).** The human-readable `detail` (and `message`) strings returned by `POST /api/auth/sign_in` and `POST /api/auth/sign_in/verify` — "Invalid email or password", "That code isn't valid", "Too many attempts. Try again later." and the rest — now go through gettext, with Spanish and French translations shipped. The machine-readable `code` values (`invalid_credentials`, `invalid_code`, `pending_expired`, `too_many_attempts`, `second_factor_required`, `password_reset_required`, `challenge_required`, `challenge_failed`, `challenge_unavailable`, `sign_in_unavailable`, `missing_parameters`) and the HTTP statuses are untouched, so a client that keys off `code` is unaffected.
  - **A caller opts in.** `KilnCMSWeb.Plugs.SetLocale` reads a locale from a leading path segment and strips it, so `POST /es/api/auth/sign_in` or `/fr/api/auth/sign_in/verify` returns the `detail` in that locale. A request with no such prefix falls back to the session locale, then to the default (English). A server-to-server client sends no session, so the default English response is byte-identical to before unless the client requests a locale prefix. This limits the real-world effect until clients opt in.
  - **Not localized.** The sign-in **alert emails** (`KilnCMS.Accounts.SignInAlert`) stay English, by [ADR 0029](../decisions/0029-security-alert-email-stays-english-until-accounts-store-a-locale.md): the request's locale is often the attacker's, not the account owner's, and a per-recipient locale would need a stored preference. Localizing them is a separate, ADR-superseding change.
  - **The breached-password verify-step behavior is unchanged.** [ADR 0085](../decisions/0085-an-administrators-password-answers-to-the-strictest-policy-of-every-site-they-administer-and-is-checked-at-sign-in-only-where-a-site-asks.md)'s rule still stands — a warn verdict is issued even if the site moved Warn→Block between the two steps — and this change does not re-read that policy at verify.

<a id="restore-reopen-wait"></a>

- **When to wait 24 hours before reopening after a database restore.** [Rolling back after a database restore](../releasing.md#rolling-back-after-a-database-restore) now says: if you restore because of a break-in, or after taking someone's access away, and any node ran v1.13.x or earlier, keep the site closed until 24 hours after the last of those nodes stopped. Collaborative-editing tokens those releases created aren't tied to a session, and this release still accepts them for up to a day (#2490). They're signed with `SECRET_KEY_BASE`, which a restore keeps, so ending sessions or changing `TOKEN_SIGNING_SECRET` doesn't stop them. A routine restore, or a site where every node already ran v1.14.0 or later, needs no wait. Docs only; no code change.
