# Enterprise SSO (OpenID Connect)

Sign in to the Kiln console through any OpenID Connect provider — Entra ID,
Google Workspace, Okta, Keycloak, Authentik, … — via AshAuthentication's OIDC
strategy (#331). One provider per install (multi-IdP is a follow-on).

## Enabling it

SSO is **compile-gated and off by default** (like invite-only registration):
the lean install compiles no strategy, shows no SSO button, and exposes no
OAuth routes.

1. Set `config :kiln_cms, :sso_oidc, enabled: true` (config.exs or a deploy
   overlay) and rebuild.
2. Provide at runtime (read in `runtime.exs`):

   | Env | Meaning |
   | --- | --- |
   | `OIDC_CLIENT_ID` | The client id registered at the IdP |
   | `OIDC_CLIENT_SECRET` | Its secret (`client_secret_basic`) |
   | `OIDC_ISSUER` | Provider base URL — discovery at `/.well-known/openid-configuration` |
   | `OIDC_REDIRECT_URI` | This site's callback base, e.g. `https://cms.example.com/auth` |
   | `OIDC_LABEL` | Optional. The provider's name on the sign-in button ([below](#button-label)) |
   | `OIDC_ID_TOKEN_ALG` | Optional. The algorithm the provider signs ID tokens with: `RS256` (the default) or `ML-DSA-65` ([below](#accept-id-tokens-signed-with-ml-dsa-65)) |
   | `OIDC_MFA_MAX_AGE` | Optional, off when unset. Seconds a second step at the provider counts in place of Kiln's own code ([below](#a-second-step-at-the-provider)) |

3. Register the callback URL `<OIDC_REDIRECT_URI>/user/sso/callback` at the IdP.

The sign-in page then offers a "Sign in with single sign-on" button alongside
password/magic-link.

### Button label

Set `OIDC_LABEL` to the name your staff know the provider by. With
`OIDC_LABEL="Acme ID"` the button reads "Sign in with Acme ID". Unset or blank,
it reads "Sign in with single sign-on". The words around the name follow the
visitor's language; the name is shown as you wrote it. It is read at startup, so
a change needs a restart and no rebuild.

A site's own provider ([below](#per-site-providers)) uses the same wording with
the label its admin chose. Where a site shows both buttons, set `OIDC_LABEL` so
the two can be told apart.

## Accept ID tokens signed with ML-DSA-65

Kiln expects the operator's provider to sign its ID tokens with `RS256`. If
your provider can sign them with **ML-DSA-65**, the post-quantum signature
standard ([RFC 9964](https://www.rfc-editor.org/rfc/rfc9964.txt)), you can tell
Kiln to expect that instead. Leave the setting out unless your provider does
this: with nothing set, sign-in works as it always has.

Kiln accepts **one algorithm at a time**, and it is always the one you set, never
the one a token names. There is no period in which both work, so changing it is
a cutover: from the moment one side has changed until the other has, single
sign-on refuses everyone. People already signed in stay signed in.

You need SSO [compiled in](#enabling-it), access to the server's environment, and
someone who can change the provider's client.

1. **Upgrade every node** to a release that has this setting. An older one
   ignores the variable and goes on expecting `RS256`.
2. **Make sure an admin can sign in another way** (a password, an email link or a
   passkey), in case the cutover goes wrong.
3. **Check that the provider publishes an ML-DSA-65 key.** Use the `jwks_uri` from
   `<OIDC_ISSUER>/.well-known/openid-configuration`:

   ```bash
   curl -s https://idp.example.com/jwks | jq '.keys[] | {kid, kty, alg, use, key_ops, pub_chars: (.pub // "" | length), has_priv: has("priv")}'
   ```

   A key Kiln can use looks like this:

   ```json
   {
     "kid": "2026-ml-dsa",
     "kty": "AKP",
     "alg": "ML-DSA-65",
     "use": "sig",
     "key_ops": null,
     "pub_chars": 2603,
     "has_priv": false
   }
   ```

   `kty` and `alg` must be exactly these. `pub` must be base64url and
   decode to 1952 bytes, which is 2603 characters without padding. `use` may be missing, or
   `sig`; `key_ops` may be missing, or a list that includes `verify`. A key that
   carries `priv`, the private half, is refused.

   A provider may publish its `RS256` key beside this one. Each key then needs
   its own `kid`, and the ID token must name the right one in its header.
4. **Switch both sides together.** Set the provider's client to sign ID tokens
   with ML-DSA-65, set this on every node, and restart them. No rebuild is
   needed:

   ```bash
   OIDC_ID_TOKEN_ALG=ML-DSA-65
   ```

5. **Sign in through the provider** in a private window. You should land in Kiln
   signed in to the same account as before.

To go back, set the provider's client to `RS256`, remove the variable and
restart. **Do the same before you roll back to a release without this setting**,
or single sign-on refuses every sign-in there.

This covers the signature on the ID token, for the operator's provider only. A
[site's own provider](#per-site-providers) is `RS256` whatever you set here, and
the client secret, PKCE and every other check work as they do with `RS256`.

### When ML-DSA-65 sign-in fails

**Kiln doesn't start:**

| Message | What to do |
| --- | --- |
| `OIDC_ID_TOKEN_ALG="…" is not an ID token algorithm Kiln accepts` | Write `RS256` or `ML-DSA-65` exactly: capitals, no spaces around it. A blank value means `RS256`. Commands run with `bin/kiln_cms eval`, migrations included, stop with the same message until it is corrected |
| `OIDC_ID_TOKEN_ALG=ML-DSA-65, but this runtime can't verify ML-DSA-65 signatures` | Erlang/OTP was compiled against an OpenSSL older than 3.5. Run the official image, or build on Debian trixie or later ([Deploying](deploy.md)). `eval` commands still work on such a node |

Kiln never falls back to `RS256` in either case. Neither is checked when SSO isn't
compiled in: the variable then does nothing.

**The sign-in page says "Single sign-on failed — the identity couldn't be verified
or linked. Try again, or contact an administrator."** The page never says more
than that; the server log does. Look for a warning starting `SSO sign-in failed:`
and, when the token's signature or key was the problem, one just before it
starting `Operator SSO refused an ID token:`.

| In the log | What it means |
| --- | --- |
| ``expected `alg` in JWT header to be "ML-DSA-65", got: "RS256"`` (the quotes may be escaped) | The provider still signs with `RS256`. With the two names the other way round, the provider has switched and Kiln hasn't |
| `expected provider key IDs to include …` | The token's `kid` isn't among the published keys |
| ``expected `kid` in JWT header because provider returned multiple keys`` | The provider publishes several keys and the token doesn't say which it used |
| `JWK kty is not AKP`, `JWK alg is not ML-DSA-65` | The key with the token's `kid` is of another type. Check that no two keys share a `kid` |
| `JWK pub is missing or not base64url`, `JWK pub is not 1952 bytes` | The published key is malformed, or for another ML-DSA size |
| `JWK use is not sig`, `JWK key_ops does not include verify` | The key is marked for something other than checking signatures |
| `the JWK contains a private key` | The provider is publishing its private key. Replace that key at the provider: anyone could have copied it |
| `the signature does not match` | The token was altered, or signed with a different key from the one published under its `kid` |

## A second step at the provider

By default, someone whose Kiln account has a second factor is asked for Kiln's
code after the provider has let them in, even when the provider asked them for
a second step a moment ago. If your provider asks for one, Kiln can take its
word for it instead: one code per sign-in. This is off unless you turn it on.
[ADR 0125](decisions/0125-the-operators-single-sign-on-provider-may-stand-in-for-kilns-second-step-off-by-default-and-never-for-the-recent-second-step-actions.md)
has the reasoning.

**What it costs.** Someone holding a person's open session at the provider
then gets into Kiln with that person's role, without anything Kiln checks
itself, for as long as the provider's step counts. Keep the time short, and
keep the provider's own sessions safe.

### Turning it on

1. Check that the provider puts `amr` and `auth_time` in its ID tokens, with
   `mfa` in `amr` when the person passed a second step, and `auth_time` the
   moment they last proved who they are there. Many providers send both only
   when asked, or only to a client set up for it.
2. Set `OIDC_MFA_MAX_AGE` to how long that step may count, in whole seconds
   from 1 to 86400 (a day). For 12 hours:

   ```sh
   OIDC_MFA_MAX_AGE=43200
   ```

   Any other value (`0`, `12h`, `86401`) stops Kiln at start-up with a message
   naming the variable.
3. Restart. No rebuild is needed to turn it on or off.

### What Kiln checks

A sign-in through this provider skips Kiln's code only when its ID token, the
one Kiln has just verified for this sign-in:

- has `amr`, a list of strings, containing `mfa`; **and**
- has an `auth_time` no older than `OIDC_MFA_MAX_AGE`, and no more than a
  minute ahead of Kiln's clock.

Anything else, a token without either claim included, is asked for Kiln's code
as before. Nothing else is read: not the userinfo endpoint, not the claims the
sign-in stores, and nothing the browser sends.

### What it doesn't change

- **Only the prompt.** An account held after a restore is still refused, and a
  passkey-only account is still refused on a site's own host, where the
  passkey can't run. An account Kiln wouldn't have asked for a code signs in as
  before.
- **Not for the 15-minute actions.** Resetting a colleague's two-step sign-in,
  changing a site's two-step requirement and removing a passkey want a second
  step in the last 15 minutes. The provider's never counts for those, however
  recent: Kiln asks for its own code. A passkey-only person signs in again with
  the passkey for them.
- **Adding a factor needs the emailed code.** While this is on, a session the
  provider's second step let in proves it can read the account's email before
  it adds another authenticator app or passkey, even though the account has a
  factor already, and even when no working mail relay is left (the account can
  still sign in with the factor it has). Any other session the operator's
  provider signed in is asked as a password session is
  ([When the emailed code is asked for](two-factor-auth.md#when-the-emailed-code-is-asked-for)).
  So is an SSO session opened before the upgrade, which can't say which
  provider made it.
- **A site's own provider never gets it.** Only the operator's provider
  (`OIDC_*`) can stand in for Kiln's code.
- **Don't remove people's authenticator apps or passkeys.** Kiln still needs a
  way in when the provider is down, and an account with no factor is sent to
  set one up wherever a site requires one.

### What you see

The security log's sign-in event reads **Second step at the single sign-on
provider** (`second_factor` is `sso`). A passkey-only person isn't sent through
the passkey again after such a sign-in.

### Turning it off

Unset `OIDC_MFA_MAX_AGE` and restart. Sign-ins ask for Kiln's code again. An
open passkey-only session goes through the passkey on its next page, and its
collaborative-editing connection is refused at its next check. A session the
provider's step let in still has to prove its email before it adds a factor.
An open session of someone with the authenticator app carries on until it
ends.

**If you turn it off because the provider may be compromised**, also use
**Sign out everyone** on each site. That ends every session the provider's
step let in. Without it, those sessions stay open until they time out.

Signing out at the provider doesn't end a Kiln session, with or without this:
Kiln can't be told. Kiln's idle limit ends it.

## Going back to the page asked for

Someone who opens a console page while signed out, from a link in an email say,
is sent to the sign-in page and, once signed in, back to the page they asked
for, with its query string (`?focus=…`). This works for every way of signing in:
a password, an authenticator code, a passkey, an emailed link opened in the same
browser, "Remember me", the operator's single sign-on and a site's own.

- **Console pages only.** That is the pages under `/editor`, `/media` and any
  plugin's console pages. Downloads and form posts are not repeated after
  sign-in, and public pages never write a cookie for this, so a shared cache can
  still store them.
- **Used once.** The last console page asked for is kept in the encrypted
  session cookie until a sign-in uses it or the browser session ends. So someone
  who opened a console page, left, and later signs in from `/account` still goes
  to the console page. Only an address on the same site is ever kept, and one
  longer than 512 bytes is kept without its query.
- **Not a permission.** The page still checks who may open it. An account that
  must [set up a second factor](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)
  does that first. On a site's own host that setup is on the main host, where
  the page asked for isn't carried over.
- **Not kept:** the page an already open tab was showing when its session ended
  (an idle timeout, or a sign-out from another device), or an emailed link
  opened in a different browser. Those sign-ins land on the default page: the
  console overview for editors and admins, the account page for readers.

## Security posture

- **Authorization code flow with `state`, `nonce` and PKCE.** Every sign-in
  sends a fresh `S256` code challenge and proves it at the token endpoint, so an
  intercepted code can't be redeemed from another browser. There is nothing to
  turn on: a provider that doesn't support PKCE ignores it. If your provider can
  *require* PKCE for a client, you can turn that on for Kiln's.
- **One signature algorithm, chosen by you.** An ID token must be signed with the
  algorithm `OIDC_ID_TOKEN_ALG` names, `RS256` unless you change it, by a key at
  the provider's `jwks_uri`. A token naming any other is refused before a key is
  looked up, `none` and the `HS*` family included.
- **Stable identity linking.** The provider's `iss`/`sub` is persisted in
  `KilnCMS.Accounts.UserIdentity` — after the first link, sign-in matches the
  stored identity, not the email claim, so an email change at the IdP can't
  re-target an account.
- **Verified email only for first-time linking** (`trust_email_verified?`):
  attaching an SSO identity to an *existing* local account requires the IdP's
  `email_verified` claim (`true`, or the string `"true"` from string-typed
  providers) — point Kiln only at a provider that reliably asserts email
  ownership. An unverified match is rejected outright, and our
  `RegisterWithSso` change independently refuses any unverified claim.
  Providers that **omit** the claim entirely (Entra ID does by default) are
  rejected unless you explicitly set
  `config :kiln_cms, :sso_oidc, assume_email_verified: true` — only do this
  for an IdP that exclusively asserts owned addresses.
- **Invite-only + identity linking:** with registration disabled, SSO admits
  accounts known by their **linked provider identity or** their email — an
  identity-linked employee whose corporate email changes stays signed in;
  unknown identities are refused.
- **Unconfirmed password accounts** are taken over, not linked as they stand.
  Anyone can register an address they don't own, so when the provider vouches
  for an address whose account was never confirmed, the sign-in confirms the
  account, replaces its password with a random one and removes every other
  credential on it
  ([What taking over an account removes](account-administration.md#what-taking-over-an-account-removes)).
  Whoever registered the address first can't sign in any more. A *site's* own
  provider refuses such an account instead ([below](#per-site-providers)).
- **Linking, not privilege.** An existing account signs in as-is (role,
  audiences, display name untouched). A new user lands as `:viewer` with no
  audiences and no membership, which makes it a viewer on the default site; an
  admin grants access afterwards. A site's
  [registration approval](account-administration.md#approving-registrations)
  does not hold accounts created through this provider: only password sign-ups
  and, with its own switch, a site's own provider ([below](#per-site-providers))
  wait for an admin. A site that
  [closed registration](account-administration.md#close-registration-on-a-site)
  does not close this provider either: it signs in to the whole deployment,
  and an account it creates has no membership on that site.
- **Invite-only respected.** With `:registration_enabled` false, SSO signs in
  existing accounts only; unknown emails are refused, not auto-provisioned.
  To let a new person in, an admin invites their address: a platform admin
  from **Team** (`/editor/team`), a site admin from **Registrations** (see
  [Invite someone to a site](account-administration.md#invite-someone-to-a-site)).
  An address with no account and a live invitation **a platform admin sent**
  is admitted through SSO (#2450): the account is created and every such
  invitation is accepted in the same step, so the person holds the invited
  tier on each invited site, and the invitations are used up. A site admin's
  invitation does not admit through this provider, which signs in to the
  whole deployment rather than to that site: the invitee accepts it on the
  invitation page or through the site's own provider. An expired or revoked
  invitation admits nobody, and the refusal reads exactly as for an address
  never invited. An address that already has an account (one that was never
  confirmed included) signs in as before, and accepts its invitations with
  the link. With open registration on, SSO creates the account as a
  `:viewer` and the invitation stays for the link.
- **No password backdoor.** SSO-provisioned accounts store an unguessable
  random hash; password sign-in works only after an explicit password reset.
- **2FA still applies**, unless you let the provider's second step stand in
  for Kiln's ([A second step at the provider](#a-second-step-at-the-provider)). SSO completes through the same
  `AuthController.success/4`, so a TOTP-enrolled account still hits the
  second-factor gate ([Two-factor authentication](two-factor-auth.md)), and
  can answer it with a passkey on the main or console host
  ([Using a passkey at the code prompt](two-factor-auth.md#using-a-passkey-at-the-code-prompt)).
  On a site that [requires two-step sign-in](two-factor-auth.md#requiring-two-step-sign-in-on-a-site),
  an SSO sign-in is held like any other: past the deadline, an account with
  no second factor is sent to set one up, and a passkey-only account stops at
  the passkey prompt on the main or console host and is refused on a site's
  own host. An SSO session is not asked for the
  [emailed code](two-factor-auth.md#when-the-emailed-code-is-asked-for)
  before adding a factor; the enrollment is recorded with `proof`
  `not_required`. The exception is the operator's provider while
  `OIDC_MFA_MAX_AGE` is set, whose sessions are asked like a password's
  ([A second step at the provider](#a-second-step-at-the-provider)).
- SSO users are auto-confirmed (the IdP verified the email) — no second
  confirmation loop.
- **Held accounts stay out.** After a database restore with
  `scripts/restore.sh`, every staff account but the admin named in
  `RESTORE_KEEP_ADMIN` is held until a platform admin approves it, and SSO
  does not sign a held account in, even though the provider vouches for it
  (`KilnCMS.Accounts.Changes.RegisterWithSso` refuses the matched account).
  The sign-in page shows the generic "Single sign-on failed — the identity
  couldn't be verified or linked. Try again, or contact an administrator."
  Approve the account first
  ([Approve accounts held after a restore](account-administration.md#approve-accounts-held-after-a-restore)).
  v1.14.1 and earlier don't know about the hold and would sign the account
  in, so never serve a held database with one of them.

## Per-site providers

On a deployment with several sites, a site admin can give their site its own
OpenID Connect provider at **Configure → Sign-in & access → Single sign-on**
(`/editor/site-sso`, #1561). It sits *beside* the operator's provider above —
which is unchanged and still offered where it was — and needs no rebuild and no
environment variables.

1. Register a client at your provider with the callback URL the page shows:
   the site's own address plus `/auth/site-sso/callback`.
2. Enter the provider's **issuer URL** (`https://` only; discovery is at
   `<issuer>/.well-known/openid-configuration`, and its `issuer` must match
   exactly), the **client ID** and the **client secret**. The secret is stored
   encrypted and never shown again; leave it blank to keep it.
3. Add each **email domain** the provider may sign in, publish the TXT record
   the page shows — `_kiln-sso.<domain>` with the value
   `kiln-sso-verification=<token>` — and press **Verify**.

The sign-in page on that site then shows a "Sign in with …" button. Until a
domain is verified it shows nothing, because the provider could admit no one.

### What a site's provider may do

Accounts belong to the whole deployment, so a provider a site admin chose is
not trusted for everything it asserts:

- **Only verified domains.** An address is admitted only if its domain is one
  the site verified, *exactly* (`example.com` does not cover
  `mail.example.com`), and the provider says `email_verified: true`. The TXT
  record is looked up again on **every** sign-in — keep it in place; taking it
  down stops the provider signing anyone in.
- **Never an account with access elsewhere.** The provider cannot sign in a
  platform admin, anyone with a membership on another site, or a
  membership-less account whose global editor/admin role
  reaches beyond this site. One kind of membership elsewhere doesn't count: a
  plain *Viewer* one, with no live temporary tier, audiences, custom role,
  scopes or field grants, because it reads only what any visitor reads
  ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).
  A registration that is waiting or was rejected on another site is judged the
  same way: with none of those it doesn't count, and with any of them, such as
  an audience set on it in advance, it does. Anyone refused by this rule signs
  in with a password, an email link, a passkey, or the operator's provider
  instead.
- **No pre-registered accounts.** An account whose address was never confirmed
  is refused rather than handed to the provider's user.
- **An existing account joins the site.** Someone the rules above admit who has
  no membership here gets one at their first sign-in: a *Viewer*, or waiting
  for approval if the switch below is on
  ([ADR 0118](decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md)).
  It holds with open registration off too. Someone who has a membership or a
  registration here, in any state, keeps it as it is, so a rejected person
  stays rejected. Two cases differ, both for accounts from before site
  memberships. On the default site, an editor or an account with account-wide
  audiences keeps what it holds, written to a membership. On any other site,
  an account with account-wide audiences signs in but gets no membership.
- **Someone you removed can come back this way.** With no membership left here,
  their next sign-in through the provider makes them a *Viewer* again. To
  prevent it, see
  [Remove someone and keep them out](account-administration.md#remove-someone-and-keep-them-out).
- **New people** get an account (`:viewer`) and a `:viewer` membership on this
  site only — unless open registration is off, in which case only existing
  accounts can sign in. On an invite-only site, invite new people instead,
  from **Team** as a platform admin or from **Registrations** as a site admin
  ([Invite someone as a site admin](account-administration.md#invite-someone-as-a-site-admin)): an address with no account and a live invitation to this site
  signs in through the site's provider and gets the invited tier straight
  away, from whoever sent the invitation, and the invitation is used up
  (#2450). That holds with open registration on or off, and the approval
  switch below does not hold an invited person: the invitation is the
  admin's decision. An `:admin` invitation does so only while the platform
  admin who sent it still is one. An expired or revoked invitation, or one
  to another site, admits nobody, and the refusal reads exactly as for an
  address never invited. An existing account signs in as before and accepts
  its invitation with the link.
- **New people can be made to wait for approval.** A site admin ticks
  **People who join through this site's single sign-on wait for approval too** on
  **Registrations** (`/editor/registrations`; off by default, separate from
  the password sign-up setting). A new account is then created and signed in
  with no access on any site, and its registration waits for an admin to
  approve it. An existing account with no membership here waits the same way;
  one that already belongs to the site signs in as before. An address invited to the
  site does not wait (above). Someone who signed in before they were invited
  and is waiting this way gets the invited tier when they accept the
  invitation. If the setting can't be read, a sign-in by anyone with no
  membership here is refused with the "unavailable" message below and creates
  nothing. Details:
  [Hold new single sign-on accounts too](account-administration.md#hold-new-single-sign-on-accounts-too).
- **A site that closed registration lets in only people who already belong.**
  With **Close registration on this site** ticked on **Registrations**
  ([Close registration on a site](account-administration.md#close-registration-on-a-site)),
  the provider creates no account for a new address and gives an existing
  account with no membership or registration here none. Both get
  "Registration is closed on this site, so its single sign-on admits only
  people who already belong to it. If you were invited, use the link in your
  invitation email." Anyone with a membership or a registration here, in
  any state, signs in as before, and an address with no account and a live
  invitation to this site still gets the invited tier. An existing account
  you invited is refused the same way until it accepts with the link. The approval switch above then
  has nothing to act on.
- **Never a held account.** An account held after a database restore is
  refused until a platform admin approves it. Once the provider has vouched
  for the address, the page says "This account can't sign in until an
  administrator approves it.": only the account's owner gets that far, so it
  tells a stranger nothing.
- **A second factor still applies**, as for the operator's provider above,
  including the site's
  [two-step sign-in requirement](two-factor-auth.md#requiring-two-step-sign-in-on-a-site).
- **`RS256` ID tokens only**, from the keys at the provider's `jwks_uri`; the
  operator's `OIDC_ID_TOKEN_ALG` doesn't apply here. Every
  request Kiln makes to the provider goes through the same SSRF guard as
  webhooks: `https://`, no private or metadata addresses, no redirects.

If the settings can't be read, or the client secret can't be decrypted (after
a `SECRET_KEY_BASE` rotation — see [secrets-rotation.md](secrets-rotation.md)),
or a membership would be created and the site's registration settings can't be
read, the sign-in page says "Single sign-on isn't available on this site right
now. Sign in another way." It never sends
people to the operator's provider instead.

A change to the site's provider or its email domains is recorded in the
[security log](security-events.md) and alerts the site's admins ("Single
sign-on changed" in [Security alerts](security-alerts.md)) unless they
turned that alert off.

Not yet: turning password sign-in off for a site, SAML, and more than one
provider per site.

## The rest of #331

- **SAML** — needs a dependency decision (`esaml`/`samly`); OIDC covers most
  modern IdPs (including Entra/Okta/Google) so SAML is deferred until a
  concrete need.
- **Passkeys / WebAuthn** — shipped; see [Passkeys](passkeys.md).
- **Multiple simultaneous IdPs** — the operator's strategy is singular
  (`:sso`); each site can add one of its own
  ([above](#per-site-providers)).
