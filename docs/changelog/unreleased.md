# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Added

<a id="operator-sso-mfa"></a>

- **The operator's single sign-on provider can stand in for Kiln's second step ([ADR 0125](../decisions/0125-the-operators-single-sign-on-provider-may-stand-in-for-kilns-second-step-off-by-default-and-never-for-the-recent-second-step-actions.md)).** Someone with a second factor who signs in through the `OIDC_*` provider was asked for Kiln's code even when the provider had just asked them for a second step. With `OIDC_MFA_MAX_AGE` set, Kiln takes the provider's word for it instead.
  - **What it checks.** The ID token Kiln has just verified for this sign-in must have `mfa` in `amr` (a list of strings) and an integer `auth_time` no older than the setting and at most a minute ahead of Kiln's clock. Anything else, including a token with neither claim, is asked for Kiln's code. The claims are read from that token only, in `RegisterWithSso`, never from the userinfo endpoint, the stored claims or the browser.
  - **The setting.** Whole seconds from 1 to 86400 (`43200` is 12 hours). Unset or blank is off. Any other value stops the boot with a message naming the variable. Read at start-up: a restart turns it on or off, with no rebuild.
  - **What changes for people.** One code per sign-in. The security log's sign-in event says the second step came from the provider (`second_factor: "sso"`). A passkey-only person isn't sent through the passkey again afterwards. What it doesn't change is in the [Security entry](#operator-sso-mfa-limits).
  - **Before turning it on**, check that your provider sends both claims; many send `amr` and `auth_time` only when asked. See [A second step at the provider](../sso.md#a-second-step-at-the-provider).
  - No migration. Rolling back is safe: an older release asks for Kiln's code again.

## Changed

<a id="touch-targets"></a>

- **Controls are larger on a touch screen.** Under `pointer: coarse`, the kit's buttons, tabs, pills, menu items and sidebar links, and all text fields and selects, are at least 2.75rem (44px) high. Buttons in the rich-text formatting toolbars are 2.25rem (36px), because fifteen of them share a row. Every other button, checkbox and radio is at least 1.75rem (28px). 44 and 28 are the default and minimum iOS control sizes in Apple's Human Interface Guidelines. On a phone, 26 of the editor's 45 controls were below 28px. Mouse layouts keep their sizes.
  - **Public pages too.** The rules are in the shared stylesheet, so public forms and buttons grow on phones as well. Your own custom CSS still wins; if it sizes these controls, check a page on a phone.

<a id="pressed-states"></a>

- **Controls show when they are pressed.** Kit controls get an inset wash of the text colour, and other buttons dim, as soon as they are pressed. Before, nothing changed until the server answered. Nothing moves, so Reduce Motion needs no exception.

<a id="increase-contrast"></a>

- **The system's Increase Contrast setting is honoured.** With `prefers-contrast: more`, secondary text is drawn at full strength, accents used as text move further from the surface, and borders are drawn as solid lines, in both themes. Before, the setting changed nothing.

## Fixed

<a id="console-muted-text"></a>

- **Secondary text in the console meets WCAG AA in the light theme.** Text at `text-base-content/60` measured 4.12:1 on white, `/50` 3.09:1, and the editor's "Insert" line 1.88:1, against a minimum of 4.5:1. All of it is now `/70`, at least 5.1:1, and so are the component kit's own secondary text and comments in highlighted code blocks. Decorative icons keep their lighter shade. The baseline that `muted_text_contrast_test.exs` ratchets against drops accordingly.

## Security

<a id="operator-sso-mfa-limits"></a>

- **The provider's second step stands in for Kiln's prompt, and for nothing else.** This is what `OIDC_MFA_MAX_AGE` ([Added entry](#operator-sso-mfa)) does not change, and what it adds to protect the accounts it applies to.
  - **Every refusal stays.** An account held after a restore is still refused, and a passkey-only account is still refused on a site's own host. A sign-in Kiln would not have prompted is unchanged.
  - **Not for the 15-minute actions.** Resetting a colleague's two-step sign-in, changing a site's requirement and removing a passkey still ask for Kiln's own code, even a minute after the provider's. The session marker keeps the two apart (`second_factor_at` for Kiln's, `sso_second_factor_at` for the provider's).
  - **The emailed code before a new factor.** While the setting is on, a session the provider's second step let in proves it can read the account's email before it adds any factor, though its account has one, and a missing mail relay is no way round it, nor is turning the setting off afterwards: otherwise a passkey added on the provider's word would reach the 15-minute actions. Other operator-SSO sessions, and SSO sessions from before the upgrade that name no provider, are asked as a password session is. Identity-provider sessions were not asked before (owner decision 1b on #2247), and still aren't while the setting is off or for a site's own provider, whose sessions now say so (`provider: "site"`).
  - **Turning it off** keeps the emailed proof for sessions the provider's step already let in, and withdraws the rest of the credit at once. If the provider may be compromised, also use Sign out everyone on each site. Otherwise: an open passkey-only session goes through the passkey on its next page, and its collaborative-editing connection is refused at its next check. The collab token records where its second step came from (`"sf": "sso"`), which a node of the previous release reads as none.
  - **A new sign-in starts clean.** It drops the previous sign-in's recovery-code waiver, so a sign-in on the provider's word can't replace the authenticator app without a code. Fixed for every sign-in, not only these.
  - **The operator's provider only.** A site's own provider never stands in for Kiln's code.
  - A stolen session at the provider now opens Kiln with its person's role for as long as the setting allows. Keep it short. Signing out at the provider still doesn't end a Kiln session; Kiln's idle limit does.
