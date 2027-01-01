# 0125. The operator's single sign-on provider may stand in for Kiln's second step, off by default, and never for the recent-second-step actions

- **Status**: accepted (2026-12-31)
- **References**: [#331](https://github.com/The-Verscienta/kiln_cms/issues/331)
  (single sign-on), [#2247](https://github.com/The-Verscienta/kiln_cms/issues/2247)
  (two-step sign-in and its owner decisions);
  [Single sign-on](../sso.md#a-second-step-at-the-provider),
  [Two-step sign-in](../two-factor-auth.md).
- **Changelog**: the release this ships in, under Added and Security in
  [CHANGELOG.md](../../CHANGELOG.md).

## The problem

An account with a second factor that signs in through the operator's provider
(`OIDC_*`, the `:sso` strategy) is asked for Kiln's own code after the
provider has let it in. Where the provider already asked that person for a
second step a moment ago, that is two codes for one sign-in, and people who
are asked twice learn to stop noticing what they are asked.

The provider can say so. An OpenID Connect ID token may carry `amr`
(authentication methods, RFC 8176), where `mfa` means more than one factor was
used, and `auth_time`, when the person last authenticated there. Kiln never
read either: Assent drops both from the claims it hands on.

Trusting them moves part of the second step out of Kiln. Someone holding a
person's open session at the provider then gets into Kiln with that person's
role, for as long as the provider's step counts, without anything Kiln checks
itself. That is the price of one prompt, and it is why this is off unless the
operator turns it on.

## Decision

**A run-time setting, off by default.** `OIDC_MFA_MAX_AGE` is whole seconds
from 1 to 86400. Unset or blank, Kiln asks for its code exactly as before.
Anything else (`0`, `12h`, a day and a second) stops the boot, and
`bin/kiln_cms eval` commands too, with a message naming the variable (`KilnCMS.Accounts.OperatorSso.env_mfa_max_age!/1`,
`check_boot!/2`). It is read at start-up: a restart, never a rebuild, turns it
on or off. A day is the ceiling because a step older than that says nothing
about who is at the keyboard now.

**What it accepts, from where.** `OperatorSso.second_step/3` accepts the
provider's step only when the ID token's `amr` is a list of strings containing
`"mfa"` and its `auth_time` is an integer no older than the setting and no
more than 60 seconds ahead of the server's clock, both judged to the
microsecond. Anything missing, malformed,
in the future or old is refused, and Kiln prompts.

It reads the ID token in the `oauth_tokens` argument of
`User.:register_with_sso`, in `KilnCMS.Accounts.Changes.RegisterWithSso`, and
nowhere else. That map is the one `Assent.Strategy.OIDC.callback/2` returned
for this request, after checking that very token's signature, `iss`, `aud`,
`exp` and `nonce`; only AshAuthentication's own strategy call reaches the
action (its policies bypass for `AshAuthenticationInteraction` and forbid the
rest). So the claims are not verified a second time, and they are never taken
from `user_info`, the userinfo endpoint, the session or a request parameter.
The verdict rides the returned record as `:sso_second_factor_at` metadata and
is stored nowhere.

**It turns "ask for a code" into "done", and nothing more.**
`KilnCMSWeb.AuthController.success/4` takes `SecondFactorStepUp.decide/3`'s
answer first. Only a `:prompt`, only for the `{:sso, _}` activity, and only
for a record carrying the metadata becomes a finished sign-in. Every refusal
stays: an account held after a restore (refused in `RegisterWithSso` before
the verdict is even stamped, and again by `decide/3`), and a passkey-only
account on a host where the passkey can't run. A sign-in Kiln would not have
prompted is unchanged and records no provider step.

**Kiln's step and the provider's are kept apart.** The session marker
(`KilnCMSWeb.SignInMarker`) keeps `second_factor_at` for Kiln's own and adds
`sso_second_factor_at` (the provider's `auth_time`) and `provider: "operator"`.
Each reader was decided on purpose:

| Reader | Asks | Counts the provider's step? |
|---|---|---|
| `SecondFactorGate.session_verified?/1`: the passkey step-up (`Plugs.PasskeyStepUp`); `session_second_step/1`, kept in the collaborative editor's token as `"sf": "sso"` and judged again on each connect and re-check (`CollabSocket.refused?/3`) | Did this sign-in pass a second step at all? | **Yes**, while the setting is on. Otherwise a passkey-only person, who has no code to type, would be sent through the passkey again. |
| `AccountsLive` (reset a colleague's two-step sign-in), `TwoFactorPolicyLive` (change the site's requirement), `TotpEnrolment` (remove a passkey), so `CMS.Changes.SaverVerifiedSecondFactor` | Was a second step passed in the last 15 minutes? | **No**, however recent. They read `second_factor_at` only, so they ask for Kiln's own code. A passkey-only person signs in again with the passkey for these. |
| `SettingsLive`, `TwoFactorSetupLive`, so `Accounts.EnrolmentProof` (on `User.:confirm_totp` and `Passkey.:register`) | May this session add a second factor without proving its email? | **No**: see below. |

Turning the setting off withdraws the credit at once: `session_verified?/1`
and the collab socket check it on every call, so an open passkey-only session
goes through the passkey on its next request, and its editor connection is
refused at its next connect or re-check. An open session of an authenticator-app holder
carries on until it ends (Kiln has no step-up for those); "Sign out everyone"
ends it sooner.

**A session the provider's step let in proves its email before it adds any
factor.** Its account already has one (that is why Kiln would have prompted),
so no site holds it and the hold-based proof would never ask. Without this,
someone holding only the person's session at the provider could register a
passkey of their own, sign in with it, and so reach the 15-minute actions
after all. `EnrolmentProof.decide/4` therefore asks such a session
(`SignInMarker.enrolment_session/1`'s `provider_second_step?`) whether or not
a site holds the account, and `accept/4` takes no "no working mail relay"
skip from it: nobody is locked out, because the account has a factor.
This holds whatever the setting says now, so turning it off doesn't open the
add to the sessions it already let in. A session that never had the
provider's step in its place carries no mark, so a deployment that never
turned the setting on sees no change.

**Other operator-SSO sessions are asked like a password session.**
`EnrolmentProof` left identity providers unasked (owner decision 1b on #2247).
While the setting is on, a session the operator's provider signed in without
a second step (an account with no factor, which a site holds) is asked like a
password session, grace period included. So is an `"sso"` session whose
marker predates this record and names no provider, since it may have been the
operator's. A site's own provider's sessions now say `provider: "site"` and
stay unasked. These two follow the setting: while it is off, decision 1b
stands unchanged for them.

**A new sign-in starts clean.** The recovery-code waiver
(`"totp_recovery_login"`, #786) now names the token it was earned with:
`SignInMarker.put/3`, which every sign-in door calls once its token is stored,
binds a waiver earned in that request and drops any other, and
`SignInMarker.recovery_login?/1` honours only one that names the current
token. So a sign-in on the provider's word, or any other, cannot inherit an
earlier sign-in's licence to replace the authenticator app without a code.
And a sign-in through the operator's provider that does stop at Kiln's prompt
keeps `provider: "operator"` on the session the prompt completes.

**The security log says so.** The `sign_in` event's `second_factor` is
`"sso"` and reads "Second step at the single sign-on provider".

**The operator's provider only.** A site's own provider
(`RegisterWithSiteSso`, `SiteSsoController`) arrives as `{:site_sso, _}`, never
stamps the metadata, and is not matched by the controller: two independent
reasons it never gets this. A site admin chooses that provider; the operator
did not.

## Rejected

- **Verifying the ID token again in `RegisterWithSso`.** It would need the
  provider's keys, the configured algorithm and the browser's `nonce` a second
  time, and add a second place where those can disagree. The token was
  verified by the same code that verifies everything else this sign-in trusts
  (the email and the identity link come from it too).
- **Reading the claims in `KilnCMS.Accounts.OperatorSso.Strategy`.** It sees
  the same token, but handing a verdict on to the action would mean putting it
  into `user_info`, which is stored with the identity link.
- **Counting the provider's step as `second_factor_at`.** One key is simpler,
  and it would let a session at the provider reset a colleague's second factor
  or switch the site's requirement off.
- **Also accepting `acr`.** Its values are provider-defined; `amr`'s `mfa` is
  the one standard way to say "more than one factor".
- **Asking an operator-SSO session for the emailed proof whether or not the
  setting is on.** It closes the same gap for sign-ins that already work
  without a Kiln code (an account with no factor, on a site that requires one),
  but it reverses an owner decision for deployments that didn't ask for this.
  It is the owner's call, and left for one.
- **No ceiling on the age.** Nothing stops a typo of an extra zero from
  meaning "any step this year".

## What this does not do

SSO checks a person when they sign in, not afterwards: signing out at the
provider doesn't end a Kiln session (Kiln supports no back-channel logout).
Kiln's idle limit does. Removing someone from Kiln is unchanged: remove their
role, revoke their API keys, and sign them out everywhere.
