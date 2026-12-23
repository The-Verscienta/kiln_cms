# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="visual-editing-locale-answers"></a>

- **`GET /api/visual-editing/:type/:slug` answers a request without `?locale=` differently (#3886).** It used to look only for the default locale's variant, so a post that existed only in French was a `404`. A request that names a locale finds the same variant as before, and so does one with a preview token, which names its own document.
  - **One readable variant, not in the default locale:** `200` with that variant; it was `404` `not_found`. A front end that took the `404` to mean "no preview in this language" now renders French on its English page. Send `?locale=` (`KilnBridge.fetchPreview(type, slug, locale)`), or compare the response's `locale` with the page's language.
  - **Several readable variants, none in the default locale:** still `404`, but the code is `ambiguous_locale` instead of `not_found`, with `source.parameter: "locale"`. Send `?locale=`.
  - **The default-locale variant is readable:** no change; it answers, however many others there are.
  - **The database is unreachable:** `503` `temporarily_unavailable` with `Retry-After: 2`; it was `404` `not_found`, which told a front end that the document was gone. This applies with or without a locale. Retry it.
  - Only variants the caller can read count, so an anonymous caller cannot tell from the answer that a draft exists in another language.
  - No migration and no setting. Rolling back restores the old answers. See [Which language you get](../visual-editing-bridge.md#which-language-you-get).

<a id="billing-reconcile-rotation-upgrade"></a>

- **The hourly membership reconcile checks more memberships, and warns less often (#3878).** This affects sites that sell memberships; the reconcile still does nothing until billing is configured.
  - **The first runs may change access.** The sweep now also checks `active` and `past_due` memberships with no stored period end, and `incomplete` ones that hold a subscription id, once nothing has happened to them for 24 hours. A member who paid but whose event was lost gets access, with the usual `membership.activated` webhook; a checkout that expired becomes `canceled`. Each change adds a trail row whose `metadata` is `{"source": "reconcile"}`. To hold this back while you look at the rows, set `KILN_BILLING_RECONCILE_CRON=false` before you upgrade.
  - **Alerts.** A membership the provider can't help with used to log a warning every hour. It now warns when the answer changes, then at most every 7 days. Alert on the counts instead: `[:kiln_cms, :billing, :reconcile]` has a new `backlog` measurement, `ignored` now includes erased accounts (they were counted as `changed`), and the summary line ends in `backlog N`. On a single-site install a provider outage shows as `failed 3`. A handler or log parser that matches the exact counts or line needs updating.
  - **A check that can't be saved fails the job,** which gives the ids of the sites concerned.
  - **Migration.** One expand-only migration adds `reconcile_checked_at`, `reconcile_outcome` and `reconcile_warned_at` to `billing_memberships`, all nullable. The previous release ignores them, so a rolling deploy and a rollback are safe. Rolling back doesn't undo access already granted or canceled. No new setting.
  - See the [Fixed entry](#billing-reconcile-rotation) and [Reconciling memberships with the provider](../memberships.md#reconciling-memberships-with-the-provider).

<a id="field-type-change-upgrade"></a>

- **Wait until the rollout is finished before you change a custom field's type (#3881).** From this release a change of type converts the stored values.
  - **During a rolling deploy.** A server on the old release changes the type and converts nothing, and a save through it can still store a value of the old type. Hold back changes on the fields page and field imports that change a type.
  - **Seeds and scripts.** One that changes a type stops with an error where stored values would be lost. See the [Breaking entry](#field-type-change-refused).
  - **Imports in CI.** `mix kiln.fields.import` no longer blocks every change of type on a field that holds values. One that loses nothing goes ahead without `--allow-data-loss`; one that can't be counted is refused even with it.
  - **Large sites.** A change of type can take minutes, and ten at most. Saves of documents that use the field may wait or fail until it is done, and can be sent again.
  - **Fields changed before this release are not repaired.** Their old values stay as they are until each record is saved again.
  - **Rolling back** is safe: there is no migration and no new setting. Values already converted or removed stay that way.

<a id="media-outage-recovery-upgrade"></a>

- **A deployment that sets its own Oban `queues:` list must add `media_maintenance: 1`, or media interrupted by a storage outage is never retried (#3295).** With the list in `config/config.exs` there is nothing to add. Without the queue one sweep job waits for ever; see *Your own Oban `queues:` list* in [deploy.md](../deploy.md).
  - **Media from before the upgrade.** The sweep retries only items recorded as unfinished, and recording starts with this release. If storage was ever unavailable while files were uploaded, run `mix kiln.media.reprocess_av` (audio and video) and `mix kiln.media.regenerate_variants` (images) once every node runs this release. Both take `--org <uuid>` for a site other than the default one. On a release, use `bin/kiln_cms rpc 'KilnCMS.Release.reprocess_av()'`, and **Regenerate variants** on `/media` for images ([Process media again by hand](../media-pipeline.md#process-media-again-by-hand)).
  - **Migrations.** Two, both expand-only: three columns on `media_items` (`derive_pending_since`, `derive_attempted_at`, `derive_attempts`) and one partial index, built concurrently.
  - **New setting.** [`KILN_MEDIA_DERIVE_SWEEP_CRON`](../environment-variables.md), default `35 * * * *`. `false` turns the sweep off.
  - **Pool size.** The default queue limits now add up to 61, one more than before.
  - **Rollback** is safe. The previous release ignores the columns and does not run the sweep, so unfinished items wait until you upgrade again. See the [Fixed entry](#media-outage-recovery).

<a id="sign-up-site-upgrade"></a>

- **A sign-up now belongs to the site it was made on, so check each site's approval setting before you upgrade.** On a deployment with one site little changes: a sign-up is a viewer there, as before, but now has a membership. The reasons are in the [Changed entry](#sign-up-site).
  - **Sign-ups on site B are viewers of B only.** They hold nothing on the default site, where they used to be viewers. If the default site requires approval they can't apply there with that account either; an admin invites them.
  - **The default site's approval no longer covers other sites.** If you turned it on there to catch sign-ups everywhere, tick **New registrations wait for an administrator's approval** under **Registrations** on every site that should have it, before the upgrade. Registrations already waiting on the default site stay there and are decided as before.
  - **Go through 1.18 first, or don't roll.** On a node older than 1.18, a site's own single sign-on refuses anyone who holds one of the new memberships on another site. Upgrade every node to 1.18 before this release, or stop the old nodes before the new ones start.
  - **During a rolling deploy, don't change members' tiers.** A site admin's invitation can now raise someone who signed up by themselves, until an admin changes their tier. A change made on an older node isn't recorded as one, so a later invitation could undo it. Accounts that sign up through an older node get no membership, and keep working as existing accounts do.
  - **The *Editor* and *Viewer* platform roles do nothing for an account that has a membership,** and every new sign-up has one. That includes a temporary *Editor*. Change the tier on the site's **Team** page instead, and check scripts that call `manage_user_access` with `role: :editor`. The *Admin* platform role works as before.
  - **A site's own single sign-on now adds existing accounts to the site.** Someone it admits who has no membership there becomes a viewer, or waits if **People who join through this site's single sign-on wait for approval too** is on, though its label speaks of new accounts. With the switch on, a reader of the default site who has no membership yet waits there at their next sign-in through its provider, and can't start a paid membership until approved. If the setting can't be read, such a sign-in is refused.
  - **Someone you remove from a site can come back through that site's own single sign-on,** as a viewer. A member can't be rejected, only removed. Take them off at the provider, or turn that switch on and reject them when they come back: a rejected registration stays rejected ([Remove someone and keep them out](../account-administration.md#remove-someone-and-keep-them-out)).
  - **Removing a last membership can leave a rejected registration.** When the default site requires approval, the person is listed under **Rejected** on the site you removed them from, and holds nothing anywhere. They can't pay on that site until an admin approves them, and nobody can be approved before their email address is confirmed; a password reset confirms it.
  - **Migration.** One, expand-only: `org_memberships.self_registered`, `false` for every existing row. No new setting. Existing accounts are not changed.
  - **Rollback** to 1.18 is safe. It reads the new memberships as ordinary viewers, and shows the new `member_registered` events as "Unrecognized event". Sign-ups made after the upgrade keep their membership.

<a id="operator-sso-pkce-upgrade"></a>

- **A sign-in through the operator's single sign-on that is under way during the deploy may have to be started again.** Only where `config :kiln_cms, :sso_oidc, enabled: true` is compiled in.
  - **Why.** The sign-in now carries a PKCE verifier in the browser's session ([Security entry](#operator-sso-pkce)). One begun on the previous release has none, so finishing it on the new one is a server error; one begun on the new release and finished on a node still running the old one is refused by a provider that checks PKCE. Starting again from the sign-in page works in both cases, and only the minutes around the deploy are affected.
  - **At the provider** there is nothing to change. If you want it to *require* PKCE for Kiln's client, turn that on after every node runs this release, and off again before rolling back.
  - No migration, no required setting. Rolling back is safe.

## Breaking

<a id="field-type-change-refused"></a>

- **`KilnCMS.CMS.update_field_definition` refuses a type change that would lose stored values (#3881).** It used to change the type and leave the values as they were. The next save of each record then refused them, and pages and the API served values of the wrong type.

  Before, this succeeded whatever the field held:

  ```elixir
  CMS.update_field_definition!(field, %{field_type: :integer}, actor: admin)
  ```

  Now, if records hold `"five"` and `"007"`, it returns `KilnCMS.CMS.Errors.FieldValuesWouldBeLost` with `removed: 1, rewritten: 1`, and changes nothing. To go ahead, pass the numbers you accept:

  ```elixir
  CMS.update_field_definition!(
    field,
    %{field_type: :integer, remove_at_most: 1, rewrite_at_most: 1},
    actor: admin
  )
  ```

  - **Both default to none.** A change that loses nothing (`"5"` to `5`) needs neither.
  - **Check the numbers before you pass them.** A large number passed to get past the error removes values you haven't looked at.
  - **Inside your own transaction**, wrap it in `KilnCMS.Repo.with_timeout(SyncFieldValues.retype_timeout(), …)`, or it has the default 15 seconds.
  - **Plugin field types.** `cast/2` now runs on every stored value when a field is changed to the type. One that raises refuses the change.
  - **Why a minor release.** The old change left data that later saves refused, which [ADR 0084](../decisions/0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md) allows a minor release to refuse.
  - See [Change a type from code](../extending-content.md#change-a-type-from-code).

## Added

<a id="media-reprocess-av"></a>

- **`mix kiln.media.reprocess_av` processes audio and video again (#3295).** It queues every audio or video item with no duration, and every public video with no poster, at the lowest priority on the `:media` queue. Until now only images had such a command.
  - Use it for items uploaded before this release, items the sweep gave up on, and after installing ffmpeg on a server that ran without it.
  - `--org <uuid>` picks a site other than the default one. On a release run `bin/kiln_cms rpc 'KilnCMS.Release.reprocess_av()'`, or `reprocess_av(org: "<uuid>")`; under `eval` it refuses.
  - A poster an item already has is kept, and an item with a job already waiting is not queued twice. A file that never yields a duration or a poster is queued again on every run.

<a id="operator-sso-label"></a>

- **`OIDC_LABEL` puts the provider's name on the operator's single sign-on button.** `OIDC_LABEL="Acme ID"` reads "Sign in with Acme ID". Unset or blank, the button reads "Sign in with single sign-on".
  - It used to read "Sign in with Sso", which the auth library builds from the strategy's internal name and has no setting for. A script or browser test that finds the button by that text must be updated.
  - The words around the name are translated, and are the ones a site's own provider already uses. Where a site shows both buttons, set the label so they can be told apart.
  - Read at startup, so a change needs a restart and no rebuild. See *Button label* in [sso.md](../sso.md).

<a id="operator-sso-ml-dsa-65"></a>

- **The operator's single sign-on can expect ID tokens signed with ML-DSA-65, the post-quantum signature standard (RFC 9964).** Set `OIDC_ID_TOKEN_ALG=ML-DSA-65` when your provider signs with it. Unset or blank is `RS256`, and sign-in then works exactly as before.
  - **Who it is for.** An organisation whose policy allows no new signature that is classical only. `RS256` is not broken today, and nobody else needs to change anything.
  - **One algorithm at a time.** Kiln expects the one you set and refuses a token signed with any other, so there is no overlap: change the provider and Kiln together, and expect single sign-on to refuse people in between. The setting is read at startup, so it needs a restart and no rebuild.
  - **It never falls back.** A value other than the two exact names stops the boot and `bin/kiln_cms eval` commands. `ML-DSA-65` on a runtime that can't verify it stops the application from starting; that needs Erlang/OTP compiled against OpenSSL 3.5 or later, as the official image is. The image build now fails without it.
  - **Rolling back.** An older release ignores the variable and expects `RS256`, so set the provider back to `RS256` first. No migration.
  - **Not covered.** A site's own provider (`/editor/site-sso`) stays `RS256` only. The setting does nothing unless SSO is compiled in.
  - **Not yet tried:** a sign-in against a real provider, or from the release image. The tests run the whole sign-in against a stub provider. Try it with your provider before you depend on it, and keep another way for an admin to sign in.
  - Steps, the key your provider must publish and what each log line means: [Accept ID tokens signed with ML-DSA-65](../sso.md#accept-id-tokens-signed-with-ml-dsa-65). Why ML-DSA-65 alone is acceptable here: [ADR 0109](../decisions/0109-key-exchange-goes-hybrid-post-quantum-first-on-otps-own-crypto-and-refusing-classical-is-opt-in.md), amendment of 2026-12-22.

<a id="backup-setup-encryption-step"></a>

- **Backup setup has an Encryption step (#3824).** Encrypting backups arrived in 1.18 with only environment variables and a guide. The setup page (`/editor/backups/setup`, platform admins) now helps you get a key and says what to do with it. It is the fourth of five steps, before **First backup**, so the first backup can already be encrypted.
  - **Two ways to a key.** Make one offline with `age-keygen -pq` and paste its public `age1pq1…` recipient into **Check a recipient** (recommended: the secret never reaches the server). Or click **Generate a key here**: the key is shown once, to download or copy, and the page goes on only after you confirm you saved it. Kiln doesn't keep it.
  - **Then what to set.** The page shows the variable and value to set on every node, by the mode the node is already in, and reminds you that cron's `scripts/backup.sh` needs the same variable. It sets nothing itself: the step reads **Done** after you set the variable and restart. It reports only the node serving the page.
  - **Recommended, not required.** With encryption off, setup still finishes and the overview shows no reminder. A finished setup says "They aren't encrypted: encrypting them is recommended."
  - **When it won't generate.** Generating is off while the console shares its address with your organizations' sites (`KILN_CONSOLE_HOST` unset and more than one organization), and on a server whose OpenSSL has no ML-KEM-768, where a backup key would stop the boot.
  - **Losing the key loses the backups encrypted to it.** Keep it somewhere that doesn't depend on the server.
  - No migration and no new setting. Rolling back removes the step and leaves your encryption settings as they are.
  - Steps: [Make a backup key on the setup page](../backups.md#make-a-backup-key-on-the-setup-page). Changing a key, routinely or after a leak: [Backup encryption keys](../secrets-rotation.md#backup-encryption-keys).

## Changed

<a id="sign-up-site"></a>

- **Everyone who signs up with a password belongs to the site they signed up on (#2515).** Until now a sign-up on a site that needs no approval got no membership, and an account without one is a viewer on the default site. So site B's admins couldn't see who had signed up on B, B's rules (a required second factor, say) didn't reach its own readers, and the default site collected readers it never asked for. The reasoning is in [ADR 0118](../decisions/0118-a-self-registration-belongs-to-the-site-it-was-made-on.md).
  - **A membership from the start.** The sign-up writes a viewer membership on its own site, in the same transaction as the account, or a waiting one if that site requires approval. Only that site's setting is read. The people who signed up are listed under **Readers** on the site's **Team** page.
  - **No detour through the default site.** A sign-up on an open site used to wait in the default site's queue when the default site required approval. It no longer does.
  - **Who reads what is unchanged.** A viewer reads what any visitor reads, and neither path gives audiences.
  - **Single sign-on of a site's own.** An existing account it admits, with no membership there, gets one the same way. On the default site, an account from before memberships keeps the tier and audiences it held.
  - **Not covered:** accounts made by the deployment's own provider (`OIDC_*`), which signs in to the whole installation, and accounts that exist already.
  - **Invitations.** A site admin's invitation now raises someone who signed up by themselves to the invited tier, as long as no admin has changed their tier since. It used to raise nobody.
  - **Removals.** When the default site requires approval, removing someone's last membership leaves a rejected registration, so the removal doesn't let them in on the default site without review. While the console shares an origin, a reader's last membership can now be removed.
  - **Security log.** A new event, *Signed up on this site* (`member_registered`, with `method` `password` or `site_sso`), raises no alert. New accounts from a site's own single sign-on that don't wait are recorded as this; they used to be `role_granted`.
  - **Accounts page.** It says when an *Editor* or *Viewer* platform role would do nothing. `mix kiln.beta.round` gives an adopted tester their tier on the default site too, and stops if their registration there isn't approved.
  - **From code.** `Accounts.register_member/2` and `Accounts.keep_removed_membership/2` are system-only.
  - See the [upgrade note](#sign-up-site-upgrade) and [Which site a sign-up belongs to](../account-administration.md#which-site-a-sign-up-belongs-to).

<a id="sign-in-returns"></a>

- **Signing in goes back to the console page you asked for.** Opening `/editor/content/page/…?focus=…` while signed out, from a notification email say, used to land on the overview after sign-in. It now opens that page with its query string.
  - **Every way of signing in:** a password, an authenticator code, a passkey, an emailed link opened in the same browser, the operator's single sign-on and a site's own. A visitor whose "Remember me" cookie signs them in goes straight on too; they used to be left on the sign-in page, already signed in.
  - **What is kept.** The last gated console page asked for with a `GET`, in the encrypted session cookie, until the sign-in that uses it. Not downloads, form posts, `/setup` or `/account`; never an address on another site; and an address over 512 bytes loses its query, because a session cookie holds 4096 bytes in all.
  - **What it can't do.** The page still decides who may open it, and an account that must set up a second factor does that first.
  - **Public pages are unchanged.** The address is written by a plug on the console's own scope (`KilnCMSWeb.Plugs.ReturnTo`), never on the pipeline that serves the public site, so those pages still set no cookie and a shared cache may store them.
  - Signing out always goes to `/`.
  - See *Going back to the page asked for* in [sso.md](../sso.md).

## Fixed

<a id="presentation-only-variant"></a>

- **The Presentation console opens a slug's only language version, and asks when there are several (#3886).** `/editor/presentation/:type/:slug` without `?locale=` looked only for the default locale's variant. A page that existed only in French said "No such content to edit.", though the in-context editor opened it. Both now follow one rule (`KilnCMSWeb.VariantLookup`): with one variant you can read, it opens, whatever its language.
  - **With several, it asks.** You go back to `/editor` with "This content exists in more than one language (en, fr). Add the one you want to the end of the Presentation address, for example ?locale=fr." Before, the default locale's variant opened. The variants of a document can share block ids, so a guess could save an edit into the wrong language. **Add `?locale=` to bookmarks and to links your front end builds.**
  - **A second site's own content types open.** The console looked types up without the site, so on another site's host a type defined only there was "No such content to edit."
  - **A database outage says so.** Presentation and the in-context editor now answer "Couldn't open this content just now. Please try again in a moment." instead of "No such content to edit."
  - See [Which language the console opens](../visual-editing-bridge.md#which-language-the-console-opens).

<a id="closed-form-rename-warning"></a>

- **Renaming an inactive form that has a closed message warns about the links it breaks (#3894).** Such a form answers at `/forms/<slug>` with its message (#2264), so changing its slug breaks links and embed code as it does for an active form. The save went only by whether the form was active, and said "Saved.".
  - The message now goes by whether the old address answered before the save. It names the new address only if that one answers afterwards: a save that also turns the form off, with no closed message, names only the old one.
  - An inactive form with no closed message had no public address, so its save still says "Saved.".
  - Kiln still leaves no redirect behind. Update the links before you change the slug of a form you have shared ([forms guide](../forms.md)).

<a id="indexnow-dropped-reasons"></a>

- **The IndexNow page's Dropped count gives both reasons a URL is dropped (#3895).** The count takes in URLs that waited more than a week and URLs whose host is no longer the site's, but the page said they all "waited more than a week". After a change of domain, that sent an admin looking for an engine that refused for a week.
  - It now reads "2 URLs were dropped: they waited more than a week, or their host is no longer this site's.", with a proper singular, in English, French and Spanish.
  - The page can't say which reason applies to which URL: one number is stored for both. What is counted has not changed, and there is no migration.

<a id="plugin-field-kind-fails"></a>

- **A plugin field type that raises no longer breaks API filters on its fields ([#3884](https://github.com/The-Verscienta/kiln_cms/issues/3884)).** Kiln calls a plugin type's `graphql_kind/1` on filters, typed GraphQL reads, schema exports and the console's content list, but only the content list was ready for it to raise. Now a raise, a throw or an exit is caught everywhere.
  - **Comparing the value is refused.** `eq`, `not_eq`, `in`, `gt`, `gte`, `lt` and `lte` are a `400` over JSON:API and an error in GraphQL: `custom field "score" can't be compared by value: its field type failed to say what kind of value it holds`. Kiln can't tell whether the stored value is a number, and a number compared as text would silently match the wrong records. `null`, `contains`, `starts_with`, `ilike` and `custom_sort` still work.
  - **A list field still matches** the operands the type's `cast/2` accepts. An operand `cast/2` itself raises or throws on, or answers with something other than `{:ok, value}` or `{:error, message}`, is refused: `custom field "tags" can't be compared with this value: its field type failed to read it`.
  - **Typed reads and exports serve the field as JSON**, as they do for a type that names no kind.
  - **The log has one warning per module on each node** for a failing `graphql_kind/1`. It names the module and the exception, never the exception's message.
  - Writes are unchanged: a `cast/2` that raises still fails the save.
  - No migration and no setting. If you see the warning, update or fix the plugin. See [When `graphql_kind/1` or `cast/2` fails](../extending-content.md#when-graphql_kind1-or-cast2-fails).

<a id="field-refusals-translated"></a>

- **Custom field refusals follow the editor's language ([#3882](https://github.com/The-Verscienta/kiln_cms/issues/3882)).** The 14 built-in field types (email, telephone, color, slug, time, JSON, geolocation, computed, date range, recurrence, range, key/value, link and address) answered in English whatever the console language. *must be a hex colour such as #ff8800* now reads *doit être une couleur hexadécimale comme #ff8800* in French, and is translated in Spanish too.
  - **Counts agree with the limit.** A limit of 1 used to read "can have at most 1 items (has 3)"; it is now "can have at most 1 item (has 3)", and the same for "needs at least 1 … item" and the editor's "At the limit of 1 item" (or "1 term"). These are the only English texts that changed, in API answers as well.
  - **APIs answer in the request's locale, as other messages already did.** That is English by default. A site whose default locale is French or Spanish, or a request under `/fr/…` or `/es/…`, now gets these messages translated where they were English. If a client matches on the text, match on `code` instead.
  - Visitors' form messages are unchanged, and a plugin type's own messages are shown as the plugin wrote them.
  - No migration and no setting. See [The language of a refusal](../json-api.md#language-of-a-refusal).

<a id="billing-reconcile-rotation"></a>

- **The membership reconcile reaches every stale membership in turn (#3878).** It took the 100 rows per site with the oldest period end, every hour. Rows the provider kept answering the same way for (a 404 after a switch from test to live keys, an unknown status) stayed at the front, and past 100 of them the rest of the site was never checked, so a lost cancellation kept granting access.
  - **Rows take turns.** Each row the sweep asks about is marked with the time and the answer, and the one checked longest ago goes first, after any never checked. An answer stands for about 6 hours, a failed check for about 1. Sites are taken in a random order.
  - **More rows are checked.** Paying memberships with no stored period end, and `incomplete` ones that hold a subscription id, were never looked at. A provider event that carries no period end also no longer clears the stored date of the same subscription.
  - **An outage doesn't use up the run.** Refused credentials (401) end it at once. Three outages in a row (a timeout, a connection error, 403, 408, 429 or 5xx) end that site's turn when they are all its own, and the run when they come from more than one site. A run that stops logs one warning with the reason and how many sites it didn't reach.
  - **Warnings mean something new.** A row warns when its answer changes, then at most every 7 days. A membership whose account was erased, and whose provider state therefore wasn't applied, is counted as `ignored` with a warning to check that the subscription is canceled; it was counted as a repair.
  - **Still not covered:** an `incomplete` membership with no subscription id, since there is nothing to ask the provider about. [Recover a paid checkout whose event was lost](../memberships.md#recover-a-paid-checkout-whose-event-was-lost) has the steps to find and resend the event.
  - See the [upgrade note](#billing-reconcile-rotation-upgrade).

<a id="field-type-change-converts"></a>

- **Changing a custom field's type converts its stored values (#3881).** Before, only the definition changed. Records kept values of the old type, delivery served them, and the next save of each record refused them.
  - **Everywhere the field is stored.** Published records, drafts, unpublished changes and the trash; groups, flexible items and link fields. Each value goes through the check a save would use, and the definition and its values change together or not at all.
  - **Nothing is lost without a yes.** If values can't be converted (`five` as a whole number) or can't be converted back (`02134` as a number, formatted text as plain text), the fields page shows how many, on how many documents, with examples, and asks. If the numbers change before you confirm, it asks again.
  - **What can't be counted is refused**, with no way past it: a plugin's field type that fails on a value, say.
  - **You can leave the page** once you have confirmed. The change, or an import, carries on. Leaving the page stops an import's preview.
  - **Imports.** The preview and the dry run give the same numbers. `--allow-data-loss` allows the numbers planned and no more. A failed check for stored values now counts as "holds values"; it used to count as none.
  - **Removed values** that were saved on a document can still be looked up in its version history, but an older version that holds one can't be restored. Values that were only in unpublished changes are gone.
  - **JSON in a text field** is not read. Use `mix kiln.fields.convert` to copy it into a list or a group.
  - **Not updated by the change:** stored computed values and titles that read the field, until the next save, and the next date of events when a field becomes or stops being a date range or a recurrence (`mix kiln.occurrences.backfill`).
  - See [Change the type of a field](../extending-content.md#change-the-type-of-a-field), [A file that changes the type of a field](../field-sync.md#a-file-that-changes-the-type-of-a-field) and the [upgrade note](#field-type-change-upgrade).

<a id="media-files-follow-row"></a>

- **Media files stay in step with their item.** Image sizes, video posters and audience changes each write an item and its stored files. They now decide what to store and what to delete from the item as it is at the moment of the write, with its row locked, instead of from a copy read when the job or the page started.
  - Files that a job, an audience change or a purge replaces are deleted, and so is the copy left by a change that fails partway. A file the store refuses to delete is logged with its key and the item, so you can delete it by hand.
  - Changing the audience of an upload that is still being processed is refused with "the upload is still being processed; try again once it is ready". If the item's file moved during the change, the message asks you to try again.
  - Published pages that show the item are built again when its audience changes.
  - No migration and no setting to change. See [the media pipeline guide](../media-pipeline.md).

<a id="media-outage-recovery"></a>

- **Posters, durations and image variants that a storage outage interrupted are now made once storage is back (#3295).** The jobs that make them try three times in about a minute and are then discarded. Nothing asked again, so after a longer outage an image needed a bulk run, and an audio or video file had to be uploaded again.
  - **How it recovers.** Kiln now records on the item that its processing is unfinished. An hourly sweep checks that each store answers, then queues up to 50 items per site, those waiting longest first. An item that keeps failing is tried after 1 hour, then less often, down to once a day.
  - **When it stops.** After an attempt made 32 days or more after the item was asked for. An item whose store doesn't answer keeps waiting. One error in the log names the item, its store and the command to run ([After a storage outage](../media-pipeline.md#after-a-storage-outage)).
  - **A missing store is no longer taken for a missing file.** A bucket that doesn't exist, or a Local media directory that is missing or empty because its volume isn't mounted, used to end the job as if the file had been deleted. It is now retried. One case still can't be told apart: a mount point that was written to while its volume was away.
  - **A full disk no longer counts as an image that can't be encoded.** It used to be recorded as a refusal by the encoder, so later runs skipped that format. The whole run is now retried.
  - **Interrupted runs clean up.** A run that can't store all its variants deletes the ones it had stored, and the sweep deletes downloads that a killed job left in the temp directory.
  - **Log lines about a file to delete by hand now name the store it is in,** so a deployment with per-site buckets no longer has to check each one.

## Security

<a id="operator-sso-pkce"></a>

- **The operator's OpenID Connect sign-in uses PKCE.** Each sign-in through the `OIDC_*` provider sends an `S256` code challenge and proves it at the token endpoint, so an authorization code that leaks on the way back can't be redeemed from another browser. `state` and `nonce` are sent and checked as before. A site's own provider already did this.
  - There is nothing to configure, and a provider that doesn't support PKCE ignores it. See the [upgrade note](#operator-sso-pkce-upgrade) for sign-ins under way during the deploy.
