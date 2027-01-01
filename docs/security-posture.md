# Security posture

**Configure → Organization → Security posture** (`/editor/security-posture`)
lists the security settings that matter most, says which are on, and puts
what to fix first at the top (#2252). The page changes nothing: each line
links to the screen that changes the setting, or names the environment
variable that does.

Nothing is stored. The checks run each time the page opens, so the page
shows the settings as they are at that moment. The one copy kept is the
[monitoring endpoint](#monitor-the-posture-from-a-script)'s: each server keeps
its last answer for a site for 30 seconds, in memory, without any line's
**Details**.

## Who sees what

- **Site administrators** see **This site**: the lines about their own site.
  These cover which of the site's administrators and editors have two-step
  sign-in, whether the site requires it and who is still in their grace
  period, the idle sign-out, the admin allowlist, the breached-password
  policy, whether the site's own human-verification keys can be used, and
  whether the site's security alerts reach anyone.
- **Platform administrators** see **This site** for the site they are on,
  and also **This installation**: lines about the whole deployment. These
  cover HTTPS, post-quantum key exchange, exposed endpoints, API keys, human
  verification, the Kiln version and its security notices, backups before
  risky operations, the installed plugins, and the platform administrators'
  own two-step sign-in. Most of
  these are set with environment variables, not in the console, so a site
  administrator could not fix them anyway.

The [JSON endpoint](#monitor-the-posture-from-a-script) follows the same
rule, by the account behind the credential: a site administrator's key gets
the site's lines only, and a platform administrator's key gets both.

Editors and viewers can't open the page, and an administrator of another
site is turned away. The page is gated twice, like the security log: by the
console's administrator check when the page opens, and by the policy on the
report itself (`KilnCMS.Security.PostureReport`). **Run checks again** checks
again that you are still an administrator, because an open page can outlive
a change of role.

## Check your site's settings

You need to be an administrator of the site.

1. In the console, open **Configure**, then **Security posture** under
   **Organization**. You can also type "security posture" or "2fa" in the
   command palette (⌘K).
   You see "Running the checks…" for a moment, then a summary box and the
   **This site** list. A platform administrator also sees **This
   installation** below it.
2. Read the summary box. Its badge is the worst line on the page, followed by
   a sentence ("Something needs fixing.", "Some settings are worth a look." or
   "Every check passed.") and a count of each kind of line, such as
   "1 to fix · 2 to review · 5 OK". Below it, a line points monitoring
   tools at the same checks as JSON ("Monitoring? The same checks are
   available as JSON at GET /api/security/posture."), with **How to set up a
   monitor** linking to the API guide.
3. Start with the lines marked **Fix now**. They are listed first, then
   **Review**, **Could not run**, **Unknown**, **OK** and **Not applicable**.
4. Open **Details** on a line to see why it matters and, where the check
   names them, who or what it is about: up to ten names, or nine and
   "and N more" when there are more.
5. Select **Fix** to go to the screen that changes the setting. Lines about
   the installation often have no **Fix** link, because the setting is an
   environment variable: Kiln's own such lines (HTTPS, exposed endpoints,
   human verification, backups before risky operations) say **Set in the
   environment** instead. Use **Learn more** to open the section of this guide
   that describes the check.
6. After changing a setting, come back and select **Run checks again**. The
   line should move to **OK**.

## Check your installed plugins

**Operations → System** shows each plugin built into this release with a
badge saying whether it still checks out against hex.pm and the security
notices feed (#2244). The **Installed plugins** line on this page is the
summary of the same check. You need to be a platform administrator.

1. In the console, open **Operations**, then **System**
   (`/editor/system`), and scroll to **Plugins**.
   Under the introduction you see "Checking plugins..." the first time the
   page asks, then "Checked 2026-11-09 14:02 UTC." (the time of the answer,
   in UTC). Each plugin's name now has a badge.
2. Read each badge:

   | Badge | Meaning | What to do |
   | --- | --- | --- |
   | **OK** | Hex publishes the checksum this build recorded, no security notice covers the installed version, Hex hasn't retired it, it had a release on Hex in the last 24 months, and its `kiln_plugin` requirement accepts this Kiln's SDK. | Nothing. |
   | **Changed on Hex since this build** (red) | The checksum hex.pm publishes for this version differs from the one in the lockfile this release was built from. The plugin row shows both, shortened: "Locked …, Hex has …". | Find out which cause applies before you rebuild: the release was replaced on Hex (or Hex's record was tampered with), your build fetched from a Hex mirror or an offline cache, or someone edited the lockfile by hand. Check the package's page on hex.pm. The running code is the code you built; this says Hex's record no longer matches it. |
   | **Security notice** (red for high, critical or unrated; amber for low or medium) | A notice covers the installed version. Each one is listed as an **Advisory *id*** link. | Read the advisory, update the plugin to a fixed version (`mix deps.update <package>`), rebuild and redeploy. |
   | **Not on Hex** (amber) | Hex has no such package or version. | Check whether it was removed from Hex, or whether the lockfile names a version that was never published there. |
   | **Retired** (red if retired for security, otherwise amber) | Hex marks the installed release as retired, and the reason is given ("security", "deprecated", "invalid", "renamed" or "other"). | Move to a release Hex hasn't retired, or to the plugin that replaced it. |
   | **No recent release** (amber) | The package has had no release on Hex for 24 months (`KILN_PLUGIN_STALE_MONTHS`). The newest release counts, not the installed one. | Decide whether you still trust an unmaintained plugin. Nothing here is broken yet. |
   | **Incompatible with this Kiln** (amber) | The plugin's `kiln_plugin` requirement doesn't accept the SDK this Kiln bundles, or can't be read. | Update the plugin. `mix kiln.plugins.doctor` reports the same problem before a deploy. |
   | **Can't verify** | A git or path plugin, or one from a private Hex repository. Hex has no checksum to compare. Its `kiln_plugin` requirement, and the notices feed when it is on, were checked and found nothing. | Nothing to fix. Review the plugin's source yourself, as for any code you build in. |
   | **Built from this project** | A plugin in `projects/`, compiled with the core. Nothing upstream to compare with. | Nothing. |
   | **Not checked** | Plugin checks are turned off ("Plugin checks are off."), so nothing was asked about this Hex, git or path plugin. Only its `kiln_plugin` requirement was read, and it is fine (a problem there shows **Incompatible with this Kiln** instead). Not checked is never OK. | Turn the checks on if you want them: `KILN_PLUGIN_HEALTH_CHECK=true` (see [the variables](environment-variables.md#plugin-health-check-2244)). |
   | **Unknown** | Hex or the notices feed did not answer. Unknown is never OK. | See the line under the introduction, and the table below. |

   Under the badge, each problem has its own line, in the same words as the
   **Installed plugins** line here. A Hex plugin also shows "Latest on Hex:
   *version*". **What these badges mean**, at the foot of the section, opens
   this table; the line under it says where a monitor reads the same answer
   ([Monitor each plugin from a script](#monitor-each-plugin-from-a-script)).
3. To ask again, select **Check plugins now**. The badges show nothing
   while it runs, then the new answer. The button is there only when the
   checks are on and some plugin comes from Hex, git or a path. Hex and the
   notices feed are asked at most once a minute by this button, a floor it
   shares with the API's
   [`POST /api/security/plugin-health/check`](api.md#start-a-plugin-health-check):
   a second press (or call) within the minute shows the answer already
   cached. A press while a
   check is already running on the server (one this page, this page in
   another administrator's browser, or Security posture started) waits for
   that check instead of starting another. If that check was not itself
   started by **Check plugins now**, the notices it reads are the cached
   ones.

A plugin row can also say **Couldn't be read** ("it took too long to
answer." or "it failed when asked.", then "What it adds is not listed."), or
**Security checks: couldn't be read** (#3846). Kiln reads each plugin's
manifest and its `security_checks/0` under a deadline, and a plugin that
blocks or raises there is shown this way instead of as one that contributes
nothing. The server log names it once per server ("Plugins: the manifest of
*plugin* could not be read ..."). `mix kiln.plugins.list` prints the same as
`contributes: couldn't be read (it took too long)` or `security checks:
couldn't be read (it failed)`, and `mix kiln.plugins.doctor` reports a
`security_checks/0` that doesn't answer. Fix or update the plugin; the rest
of the page is current.

Each server runs one plugin check at a time (#2565). System, Security
posture and a second administrator's page that need an answer together wait
for the same check, so hex.pm is asked once. Closing the page doesn't stop
the check; its answer is cached for the next visit.

The answer is cached on each server for 24 hours (15 minutes after a request
failed or the check ran out of time) and is lost when the server restarts,
so a new deploy asks again the first time a platform administrator opens
System or this page.

### Monitor each plugin from a script

`GET /api/security/plugin-health` (#2571) answers the same check as JSON, one
entry per plugin, for a monitor that should alert on the plugin rather than
on the **Installed plugins** line. The request, every field and every status
code are in the API guide:
[Plugin health (monitoring)](api.md#plugin-health-monitoring). In short:

1. Mint a **Read-only** API key under **Operations → API keys**
   (`/editor/api-keys`), owned by a **platform administrator**. A site
   administrator's key is refused, and so is a drafts-only (`draft_write`)
   key. A monitor that also starts checks (below) needs a **Read-write**
   key or a bearer JWT for that call.
2. If the site whose host you call has an [admin allowlist](admin-allowlist.md),
   add the monitor's network to it.
3. Call it:

   ```bash
   curl -s https://cms.example.com/api/security/plugin-health \
     -H "authorization: Bearer $KILN_API_KEY"
   ```

   Each plugin's `overall` is its badge in the table above: `fail` is red,
   `warn` amber, `unverifiable` **Can't verify**, `not_applicable` **Built
   from this project**. Alert at once on `counts.fail` above zero, and key
   plugins on `id`, not `name`.

The endpoint reads only what the server already has. It never asks hex.pm
or the notices feed, so on a server with nothing cached (after a deploy, or
on a server no platform administrator has visited) it answers
`"state": "not_checked"` with an empty `plugins` list. Each server has its
own cache. To fill it from the script, call
[`POST /api/security/plugin-health/check`](api.md#start-a-plugin-health-check)
(#3136) first: it starts a check on the server that answers and replies at
once, and the script then polls the `GET` on that server until `state` is
no longer `not_checked`, for up to 90 seconds. Behind a load balancer, repeat
the `POST` so every server fills its own. It is refused to a `read` key.
Opening System or this
page, or a platform administrator's call to
[`GET /api/security/posture`](#monitor-the-posture-from-a-script), also
fills that server's cache, a `read` key's call included.

### From the command line

`mix kiln.plugins.list --health` runs the same check from the project and
prints each plugin's status under its line. Without `--health` the list
makes no request. With it, the task asks hex.pm and the notices feed even
when the server's check is turned off, and says so first. It always asks
afresh and doesn't touch a server's cache. `KILN_SECURITY_NOTICES_URL=false`
keeps the notices feed out of it, as on the server.

For a project with two Hex plugins, one of them unmaintained:

```console
$ mix kiln.plugins.list --health
2 plugin(s) installed:

* ratings v0.3.1 — Ratings.Plugin
    contributes: 1 block
    health: ok
* legacy_embeds v1.0.2 — LegacyEmbeds.Plugin
    contributes: 1 block
    health: warning
      - no release on Hex since 2023-05-02

Checked against hex.pm and the security notices feed.
```

The other statuses print as `FAIL`, `unknown (not ok: a source did not
answer)`, `can't verify (git or path: no registry checksum)` and `built from
this project`.

### Turn the check off, or keep it off kilncms.dev

The check asks hex.pm about each Hex plugin, which tells hex.pm that plugin's
package name and version from your server's address. To make no request at
all:

```bash
KILN_PLUGIN_HEALTH_CHECK=false
```

`KILN_UPDATE_CHECK=false` turns it off too, unless `KILN_PLUGIN_HEALTH_CHECK`
is set. To keep the Hex comparison but not ask kilncms.dev for notices, set
`KILN_SECURITY_NOTICES_URL=false`. A fork or mirror (`KILN_UPDATE_REPO`,
`KILN_UPDATE_RELEASES_URL`, or `KILN_UPDATE_FEED_URL=false`) doesn't ask
kilncms.dev unless `KILN_SECURITY_NOTICES_URL` names it. See
[the variables](environment-variables.md#plugin-health-check-2244). Why the
check is on by default, and on what terms, is in
[ADR 0032](decisions/0032-a-default-on-check-that-tells-a-third-party-about-the-installation-follows-the-update-check-switch.md).

`KILN_PLUGIN_HEALTH_CHECK=false` stops the hex.pm requests, but not the
notices feed: [Security notices for Kiln](#security-notices-for-kiln) reads
the same feed for the core while `KILN_UPDATE_CHECK` is on. To ask no feed
at all, set `KILN_SECURITY_NOTICES_URL=false` or `KILN_UPDATE_CHECK=false`
(with `KILN_PLUGIN_HEALTH_CHECK` unset).

### When the plugin check goes wrong

| What you see | What it means |
| --- | --- |
| "Hex or the notices feed could not be reached; these results are unknown, not OK." | A request failed, or the check did not finish within its 75-second limit. A plugin whose request hadn't started by then is not asked at all. The plugins it concerns show **Unknown**; the plugins that did answer show their badge. The partial answer is kept for 15 minutes, then the first visit asks again; select **Check plugins now** to ask sooner. A server that can't reach `hex.pm` or `kilncms.dev` through its firewall always ends here. |
| "The plugin check didn't finish in time. Reload to try again." | The page waited 90 seconds for this server's plugin check, which another page or the posture check may have started, and it had stored nothing by then. Every plugin that needs a remote answer shows **Unknown**, and nothing was kept: reload System to ask again. If it keeps appearing, the check is stuck or very slow: check that the server can reach `hex.pm` and `kilncms.dev`. |
| Every plugin shows **Unknown** with the "could not be reached" line | Neither source answered, as above. A page that waited out the server's check without getting an answer says "The plugin check didn't finish in time" instead (the row above). |
| With many Hex plugins and a slow hex.pm, different plugins show **Unknown** from one check to the next | Each check asks first about the plugins that have gone longest without an answer ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165)), so the ones a check ran out of time for lead the next, and every plugin gets an answer within a few checks. Nothing to set; it clears when hex.pm answers in time. |
| "Plugin checks are off." | `KILN_PLUGIN_HEALTH_CHECK=false`, or `KILN_UPDATE_CHECK=false` with `KILN_PLUGIN_HEALTH_CHECK` unset. Hex, git and path plugins show **Not checked** (or **Incompatible with this Kiln**, which needs no request); there is no **Check plugins now**. Nothing is logged at boot. |
| "No dependency plugins to check." | Every plugin is built from this project. No request is made. |
| "The security notices feed is turned off; only Hex's own advisories were checked. Set KILN_SECURITY_NOTICES_URL to check plugins against a notices feed; a fork or mirror of the update feed has none by default." | `KILN_SECURITY_NOTICES_URL=false`, or a fork or mirror whose `KILN_UPDATE_FEED_URL` is its own site and that doesn't name a notices feed. Set `KILN_SECURITY_NOTICES_URL` to a published-entries URL to check notices, or leave it if you turned it off on purpose. After "Hex could not be reached; these results are unknown, not OK." the same two sentences follow: with the feed off, only Hex can have failed. |
| "You need admin access to do that." | Your platform administrator role ended just as you selected **Check plugins now**. Nothing was asked. Normally the page closes by itself when the role ends. |
| Every Hex, git and path plugin is **Unknown**, and the log says "KILN_SECURITY_NOTICES_URL is not an absolute http(s) URL; security notices are unknown." | Fix the value: it must be `http://` or `https://` with a host. The same value makes [Security notices for Kiln](#security-notices-for-kiln) **Unknown** too. |
| Every plugin is **Unknown** with `KILN_SECURITY_NOTICES_URL` pointing at an internal mirror | Requests go through Kiln's outbound guard, which refuses private and loopback addresses. Serve the mirror on a public address, or set `KILN_SECURITY_NOTICES_URL=false`. |
| The log says "Plugin health check failed for: *name* (*reason*)" | A check that just asked Hex found a plugin that fails. Open System for the details. Kiln sends no alert for it. |

## Reading the page

Each line has one of these labels:

| Label | Status | Meaning |
| --- | --- | --- |
| Fix now | `fail` | Something is exposed. Fix these first. |
| Review | `warn` | Worth changing, but nothing is exposed. |
| Could not run | `error` | The check crashed, took too long, gave an answer the page can't show, or the server had no room to run it. The line says which. |
| Unknown | `unknown` | The check couldn't read the setting (a database error, say), or is still waiting for an answer. |
| OK | `pass` | The setting is on. |
| Not applicable | `n_a` | The check doesn't apply here: a production-only setting on a development build, or an optional feature that isn't in use. |

There is no score. The badge at the top is the worst line on the page:

- **Fix now** if any line is `fail`;
- otherwise **Review** if any line is `warn`, `unknown` or `error`;
- otherwise **OK**. A page of only **Not applicable** lines is **OK** too.

### Unknown and "could not run" are not OK

A check that could not tell answers **Unknown**, and a check that broke is
**Could not run**. Both count as a warning in the summary, never as a pass.
A page that turns green because a check failed to run would be worse than no
page, so a setting the page cannot see is reported as unseen.

The site's settings are read through the same functions that enforce them,
so the page cannot say a setting is on when enforcement ignores it. Where
enforcement treats an unreadable setting as "off" (the idle timeout) or as
"warn" (the breached-password policy) so that sign-in keeps working, the check
uses a version of the same read that can say "I could not read it", and shows
**Unknown** instead.

## The checks

Each check has an id, used in logs, telemetry and by plugins. A check with no
**Fix** link is set in the environment.

| Check (id) | Shown in | Reads | Fix now | Review | Unknown, Not applicable | Fix |
| --- | --- | --- | --- | --- | --- | --- |
| Two-step sign-in for administrators and editors (`core.second_factor`) | This site | The site's administrators and editors, not counting platform administrators, and whether each has an authenticator app | An administrator has none | Only editors have none | N/A: the site has no administrators or editors of its own | **Your settings** (`/editor/settings`), by each person |
| Two-step sign-in required (`core.second_factor_required`) | This site | The site's two-step sign-in requirement, and the people it covers: how many have a second factor, how many are still in their grace period, and how many are past it | | Someone covered is still in their grace period | Unknown: the requirement can't be read. N/A: the site doesn't require it | **Organization → Two-step sign-in** (`/editor/two-factor`) |
| Idle sign-out (`core.idle_timeout`) | This site | The site's session policy | | Neither timeout is set | Unknown: the policy can't be read | **Sign-in & access → Sessions** (`/editor/sessions`) |
| Admin allowlist (`core.admin_allowlist`) | This site | The site's allowlist, and `KILN_ADMIN_ALLOWLIST_DISABLED` | A list is saved, but the switch turns it off | | N/A: no list. Unknown: the list can't be read | **Sign-in & access → Admin allowlist** (`/editor/admin-allowlist`) |
| Breached passwords (`core.breached_passwords`) | This site | The policy for administrators: the site's choice, else `BREACHED_PASSWORD_POLICY`, and `BREACHED_PASSWORD_CHECK` | Off, or `BREACHED_PASSWORD_CHECK=false` | Warn | Unknown: the site's policy can't be read | **Sign-in & access → Password policy** (`/editor/password-policy`) |
| Human verification on this site's forms (`core.site_human_verification`) | This site | The site's own human-verification provider and saved secret key, and whether the provider refused that key on a submission since the settings were last saved. The provider is not asked | | The provider is no longer available, the saved secret key can't be read, or the provider refused it | Unknown: the settings or the security log can't be read. N/A: the site has no keys of its own, or the check is off for its forms | **Human verification** (`/editor/human-verification`) |
| Security alerts reach someone (`core.security_alerts_reach_someone`) | This site | The site's security alert settings, its admins (or the platform administrators when it has none) and whether each muted the alert email, its active webhook endpoints subscribed to `security.*` events, and the deployment's alerts switch | | Alerts are off for the deployment; every kind is off; no admin and no webhook would get one; no admin gets them and some kind on has no webhook; or **Registration waiting** is on with no webhook for it and no one to get the registration notice | Unknown: the settings or the webhook endpoints can't be read | **Security alerts** (`/editor/security-alerts`), **Team** (`/editor/team`) or **Your settings** (`/editor/settings`), by case |
| Two-step sign-in for platform administrators (`core.operator_second_factor`) | This installation | Every platform administrator and whether each has an authenticator app | A platform administrator has none | | N/A: no platform administrators | **Your settings** (`/editor/settings`), by each person |
| HTTPS and secure cookies (`core.transport`) | This installation | What the running release was built with: `force_ssl`, HSTS, the public URL's scheme, the session cookie's `Secure` flag | Any of the four is off | | N/A: not a production build | Environment |
| Post-quantum key exchange (`core.post_quantum`) | This installation | What this node's crypto offers: ML-KEM, the TLS groups `:ssl` offers by default, the SSH key exchanges `:ssh` offers by default | | No ML-KEM, or the hybrid TLS group or SSH key exchange is not offered | | Environment (the build) |
| Exposed endpoints (`core.exposed_endpoints`) | This installation | The metrics listener's settings, `API_DOCS_ENABLED`, `GRAPHQL_INTROSPECTION_ENABLED` | Metrics on every interface with no token | The API explorer or GraphQL introspection is on | | Environment |
| API keys (`core.api_keys`) | This installation | Every unrevoked, unexpired API key on the installation and its owner | A read-write key owned by an administrator | A key not used for 90 days, expiring more than a year from now, or with a scope this release doesn't know | N/A: no valid keys, and none with an unknown scope | **Operations → API keys** (`/editor/api-keys`) |
| Human verification (`core.human_verification`) | This installation | The human-verification settings, and the thresholds of the failed sign-in count across accounts | | No usable provider, both checks off, `KILN_CHALLENGE_DISABLED`, or sign-in checked in the browser but not on `POST /api/auth/sign_in` (`CHALLENGE_API_SIGN_IN` unset, unreadable or `false`) | | Environment |
| Kiln version (`core.release`) | This installation | The cached answer of the update check | | A newer release exists | Unknown: no answer yet, or the update check failed. N/A: `KILN_UPDATE_CHECK=false` | **Operations → System** (`/editor/system`) |
| Security notices for Kiln (`core.security_notices`) | This installation | The cached security notices feed, against the running Kiln's version and the plugin SDK (`kiln_plugin`) it bundles | A notice of any severity covers this version or the SDK's | | Unknown: no answer yet, the feed didn't answer or its URL is invalid, a notice names Kiln or the SDK but can't be matched, or the version it names can't be read. N/A: `KILN_UPDATE_CHECK=false`, or the notices feed is off | **Operations → System** (`/editor/system`) |
| Backups before risky operations (`core.pre_operation_backups`) | This installation | `BACKUP_ENABLED`, `BACKUP_BEFORE_MIGRATE`, `BACKUP_BEFORE_EMPTY_TRASH`, `BACKUP_BEFORE_DELETE_FORM` and `BACKUP_BEFORE_ALLOW_FAILURE` | | `BACKUP_BEFORE_ALLOW_FAILURE` names an operation whose backup is on | N/A: `BACKUP_ENABLED=false`, or all three `BACKUP_BEFORE_*` operation settings are false | Environment |
| Malware scanner (`core.antivirus`) | This installation | The `CLAMAV_*` settings, the answer of the ClamAV daemon they name and, with no scanner set up, whether any form has a file upload field | | The settings contradict each other, the daemon doesn't answer, its signatures are more than 7 days old or undated, or no scanner is set up while a form has a file upload field | N/A: no scanner is set up and no form has a file upload field | Environment |
| File uploads on forms (`core.form_file_uploads`) | This installation | How many forms, on any site, have a file upload field, how many of those don't ask for a human check, and whether the operator's human-verification settings give forms a usable provider | | Human verification is off or not set up for forms, or a form with a file upload field asks for no human check | N/A: no form has a file upload field | Environment, or the form's **General** tab (`/editor/forms`) |
| Installed plugins (`core.plugin_health`) | This installation | The cached answer of the plugin health check: each plugin against hex.pm and the security notices feed | A plugin's package changed on Hex since this build, a high, critical or unrated security notice covers it, or Hex retired it for security | A low or medium notice, not on Hex, retired for another reason, no release on Hex for 24 months, or a `kiln_plugin` requirement this Kiln doesn't meet | Unknown: no answer yet, or Hex or the notices feed didn't answer. N/A: no plugin from Hex, git or a path, or plugin checks are off | **Operations → System** (`/editor/system`) |

One more line, **Plugin security checks** (`core.plugin_checks_unread`),
appears under **This site** only when a plugin's checks could not be read
(see [How the checks are run](#how-the-checks-are-run)). It is always
**Could not run**, and its **Details** name the plugins. It stands in for
their missing checks, so the page is never **OK** while they are missing.

Every check is **OK** when none of its other conditions hold. A check that
reads people or keys from the database (the three two-step sign-in checks and
API keys) shows **Could not run** rather than **Unknown** if that read fails.

<!-- The headings below are linked from each check's "Learn more"
     (`KilnCMS.Security.Posture.docs_url/1`). Renaming one breaks that link. -->

### Two-step sign-in

Two lines: one per site, for that site's administrators and editors, and one
for the platform administrators, under **This installation**.

- **On a site.** Any administrator without an authenticator app is **Fix
  now**; editors without one are **Review**. People are counted by the role
  they have on the site now: someone who is a viewer globally but an
  administrator of this site counts as an administrator. Erased accounts and
  registrations that are waiting or rejected are not counted.
- **Platform administrators** are counted once, under **This installation**,
  and never on a site's list, even though they can administer every site.
  Someone with a temporary administrator grant is counted while the grant
  lasts. Any platform administrator without an authenticator app is **Fix
  now**.

A passkey doesn't count. It is another way to sign in, and it does not
protect the same account's password sign-in: someone with the password can
still sign in without the passkey. The fix is for each person to turn on
**Two-factor authentication** under **Your settings**
([how it works](two-factor-auth.md)). Open **Details** to see who is missing
it, by email address.

### Two-step sign-in required

Whether the site requires two-step sign-in (**Organization → Two-step
sign-in**, [guide](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)),
and where the people it covers stand.

- **Not applicable** when the site doesn't require it. A site that never
  turned it on is not warned about it: the **Two-step sign-in for
  administrators and editors** line already says who has no authenticator
  app.
- **Review** when someone covered has no second factor and is still in their
  grace period, for example "2 people haven't set up two-step sign-in yet.
  The first deadline is 2026-12-01." Until their deadline they can still sign
  in with a password alone.
- **OK** otherwise. People past their deadline are held at sign-in until they
  set one up, so they are not exposed; they are counted in the facts
  (`overdue`), not warned about.
- **Unknown** when the requirement can't be read. It is never reported as off.

The counts are the ones the policy page shows (**Who it covers now**): a
passkey counts as a second factor here, because once the requirement is
enforced a passkey-only account must use its passkey to sign in. Platform
administrators are counted with the administrators, as the requirement holds
them. The line names nobody; the policy page does not either.

Its facts, for monitoring: `required_for` (`off`, `admins`, `editors` or
`everyone`), `grace_days`, `covered`, `enrolled`, `in_grace`, `overdue`,
`earliest_deadline` (ISO 8601, or `null`), and `admin_*`, `editor_*` and
`viewer_*` (`enrolled`, `in_grace`, `overdue`), `null` for a role the
requirement does not cover.

### Idle sign-out

Whether the site signs idle browsers out (**Sign-in & access → Sessions**,
[guide](account-administration.md#sign-people-out-when-idle)). A general or an
administrators-only timeout is **OK**; neither, or no saved setting, is
**Review**.

### Admin allowlist

Whether only listed networks can reach the console and sign-in (**Sign-in &
access → Admin allowlist**, [guide](admin-allowlist.md)). The list is
optional, so no list is **Not applicable**, not a warning.

A saved list is **Fix now** while `KILN_ADMIN_ALLOWLIST_DISABLED` is on: the
console is open to every network, though the list is still saved. The check
reads the switch on the server that runs the report, so on a deployment
where the nodes disagree, the line can differ from one page load to the next.

The line reads the list in force. One still
[waiting for confirmation](admin-allowlist.md#confirming-a-change-that-narrows-the-list)
doesn't count until an admin confirms it.

### Breached passwords

What happens when an administrator picks a password that has been in a breach
(**Sign-in & access → Password policy**,
[guide](account-administration.md#breached-passwords)). The check reads the
policy the way it is enforced for an administrator: the site's own choice, or
the operator's default (`BREACHED_PASSWORD_POLICY`) when the site has made
none. Only **Block** is **OK**; **Warn** is **Review**; **Off**, or
`BREACHED_PASSWORD_CHECK=false` for the installation, is **Fix now**.

Its facts, for monitoring: `admin_policy` (`off`, `warn` or `block`),
`deployment_enabled`, and `sign_in_check`, true when the site also checks its
administrators' passwords at sign-in
([guide](account-administration.md#check-administrator-passwords-at-sign-in)),
`BREACHED_PASSWORD_CHECK` is on, and the policy is **Block** or **Warn**. It
says what happens, not whether the box is ticked: under **Off** nothing is
looked up at sign-in, so it is false even with the box ticked. `sign_in_check`
does not change the status, and is left out when the site's row can't be
read. When it is true, the line's summary adds "Administrators are also
checked at sign-in." The line reads this
site's own policy only; an administrator who also runs another site may be held
to a stricter one ([Someone who administers several sites](account-administration.md#someone-who-administers-several-sites)).

### Site human verification

Whether the human-verification provider and keys the site saved for its own
forms ([guide](human-verification.md#a-sites-own-keys)) can be used (#4097).
While they can't, every entry to a form that asks for a check is held in Spam,
and one with a file is refused. The
[`form_check_unusable` alert](security-alerts.md#what-raises-an-alert) needs a
submission; this line doesn't. That matters most when the site's only form with
a check requires a file: with its provider gone the form is closed, so there may
never be a submission.

| Line | When | What to do |
| --- | --- | --- |
| **OK**: "The provider this site chose is available, and its saved secret key can be read." | Neither problem below that this server can see for itself, and no refusal recorded. | Nothing. It doesn't prove the provider takes the keys: click **Test the saved keys** on **Human verification** for that. |
| **Review**: "The provider this site chose is no longer available, ..." | A plugin's provider that the operator no longer names, or removed. | Choose another provider and enter its keys, or click **Remove**. |
| **Review**: "This site's saved secret key can't be read, ..." | The key doesn't decrypt, usually because `SECRET_KEY_BASE` changed. | Enter the secret key again, or have the operator [recover it](secrets-rotation.md). |
| **Review**: "The provider refused this site's saved secret key when a form was sent, ..." | The security log has a `form_check_unusable` event with the reason `secret_refused` since the settings were last saved. | Enter the right secret key and save. The line stays until the settings are saved with a change. |
| **Unknown** | The settings or the security log can't be read. | Run the checks again; the server log has the reason. |
| **Not applicable**: "This site's forms don't use human-verification keys of its own." | The site saved no keys, or turned the check off for its forms, or the operator did (`CHALLENGE_FORMS=false` or `KILN_CHALLENGE_DISABLED`). | Nothing. The operator's own keys are the [Human verification](#human-verification) line, under **This installation**. |

The check never asks the provider, so opening the page sends it nothing. A
refused key therefore shows only once a submission has run into it, and not at
all when the event recorded since the last save gives another reason. Google
answers a wrong reCAPTCHA secret key like a bad token, so that one is never seen
here.

The line shows whether or not a form on the site asks for a check: the first
one that does would have its entries held. It is never **Fix now**, because
such forms hold and refuse rather than let anything through.

Its facts, for monitoring: `own_settings` (whether forms are checked with the
site's own keys) and, when they are, `provider` and, on **Review**, `reason`
(`provider_gone`, `secret_unreadable` or `secret_refused`). Never a key.

### Security alerts

Whether the site's [security alerts](security-alerts.md) (lockouts, new
administrators, removed second factors, sign-in changes) would reach anyone:
by bell, by email or by a webhook. It reads what delivery reads, so a line
marked **OK** means an alert raised now would go somewhere.

It is **Review** when:

- alerts are turned off for the whole deployment. This is set in the
  application config (`config :kiln_cms, KilnCMS.Security.Alerts,
  enabled: false`, which the test suite uses), not by an environment
  variable or on any page, and the line has no **Fix** link;
- every alert kind is unticked on **Security alerts**;
- no one would get an alert: **Notify this site's admins by bell and email**
  is off (or the site has no admins and the installation has no platform
  administrators), and no active webhook endpoint is subscribed to an alert
  kind the site has on;
- no admin gets alerts, and some kind the site has on has no webhook
  endpoint subscribed to it. An endpoint subscribed to `security.lockout`
  does not carry `security.new_admin`, and an endpoint made before a kind
  existed does not carry that kind until it is ticked: after upgrading to
  the release that added `security.blocked_ip`, a webhook-only site reads
  **Review** until its endpoint ticks it or **Requests from blocked
  addresses** is turned off;
- **Registration waiting** (`registration_pending`) is on and reaches
  nobody: no endpoint subscribes to it, and the site has no one to get the
  [registration notice](account-administration.md#get-told-when-someone-is-waiting)
  (a standing platform admin, or a member whose standing role on the site is
  admin).

`registration_pending` is counted on its own (#2515). The alert itself goes
only by webhook, and the admins hear of a waiting registration through the
registration notice instead, so the bell and email facts say nothing about
it. It reaches someone when an endpoint subscribes to it, or when that notice
has a recipient, whatever **Notify this site's admins by bell and email**
says. A temporary admin never gets the notice. A site whose only kind on is
**Registration waiting** is not "every alert kind unticked".

It is **OK**, and says how alerts arrive, when:

- they reach the site's admins by bell and email;
- they reach them by bell only, because every one of them muted the email
  under **Your settings**. The bell still rings, so this is not a warning;
- they go to the platform administrators, because the site has no admins of
  its own ([who hears about it](security-alerts.md#who-hears-about-it));
- they go only by webhook, and every kind the site has on has an endpoint
  subscribed to it.

A site whose only kind on is **Registration waiting** reads as reaching its
administrators when the registration notice has a recipient, and as going
only by webhook otherwise.

**Unknown** means the site's alert settings or its webhook endpoints could
not be read. An unreadable setting is not the site's choice, and a refused
read of the endpoints is not "no endpoints".

The **Fix** link depends on the case: **Security alerts**
(`/editor/security-alerts`) when kinds or admin notifications are off or
webhooks are the only route, **Team** (`/editor/team`, a platform
administrator's page) when the site has no admins of its own or no one to get
the registration notice, and **Your
settings** (`/editor/settings`) when every admin muted the email: each of
them turns it back on there for themselves.

The `facts` in the [JSON](#monitor-the-posture-from-a-script) are counts and
flags only, never who the recipients are: `deployment_enabled`,
`enabled_kinds`, `notify_admins`, `member_admins`, `fallback` (alerts go to
the platform administrators), `bell_recipients`, `email_recipients`,
`subscribed_endpoints` (endpoints carrying at least one kind the site has
on), `uncovered_kinds` (kinds the site has on that no endpoint carries,
whether or not admins get them, not counting webhook-only kinds),
`webhook_only_kinds` (how many of the kinds on go only by webhook: `1` while
**Registration waiting** is on), `registration_notice_recipients` (how many
accounts get the registration notice; `0` when no webhook-only kind is on)
and `unheard_webhook_only_kinds` (webhook-only kinds on with neither an
endpoint nor a notice recipient). With alerts off for the deployment, only
`deployment_enabled: false` is given.

### HTTPS and secure cookies

On a production build, all four must hold, or the line is **Fix now**:

- plain HTTP is redirected to HTTPS (`force_ssl`);
- browsers are told to insist on HTTPS (HSTS, on with `force_ssl` unless set
  to `false`);
- the public URL is `https`;
- the session cookie is marked `Secure`.

Open **Details** to see which one is off. The check reads what the running
release was built with, not the config files. On any other build the line is
**Not applicable**, because development and test serve plain HTTP on purpose.

### Post-quantum key exchange

The line passes when every connection this installation opens offers a
hybrid post-quantum key exchange, ML-KEM-768 together with X25519:

- `:crypto` has ML-KEM;
- TLS offers the group `x25519mlkem768` by default. This covers Postgres,
  object storage, webhooks, mail and single sign-on;
- SSH offers the key exchange `mlkem768x25519-sha256` by default. This covers
  SFTP backups.

Anything less is **Review**. Open **Details** to see which part is missing.
Classical key exchange is still the standard today. But encrypted traffic
someone records now can be decrypted once a quantum computer can break it.
For health records and other data that stays sensitive for years, that is
the risk to close first.

The fix is the build, not a setting. OTP decides what its crypto supports
when it is compiled, so it needs OpenSSL 3.5 or later at that point. The
official image is built that way from #3817 on; before that, its builder had
OpenSSL 3.0 and offered none of it. If you build your own image, check the
boot log: a production node without hybrid key exchange logs a warning that
starts "This release offers no post-quantum key exchange". Every other node
logs one `Crypto:` line saying what it offers.

Postgres, mail, media storage, backups, webhooks and outbound fetches take
their TLS and SSH options from one module, `KilnCMS.Crypto.TLS`. Its default
profile adds nothing, so these defaults are what each connection offers: the
hybrid first, and classical key exchange when the other side lacks it. Its
module docs list each connection and the few that bypass it.

The line says what this node *offers*. A connection only uses the hybrid
when the other side supports it too: Postgres, your mail relay or your SFTP
server need OpenSSL 3.5 or OpenSSH 9.9 or later. Inbound HTTPS is decided by
whatever terminates TLS in front of Kiln (a proxy, a load balancer or a CDN),
and this check doesn't read it. The line is shown on every build, since a
developer's OTP can lack ML-KEM as well.

To set up the edge and Postgres for the hybrid, and for a checklist for
sites that hold health data, see [Post-quantum key exchange](post-quantum.md).

### Require post-quantum key exchange

`KILN_CRYPTO_PROFILE=pq_required` turns hybrid key exchange from an offer
into a requirement on the links that carry the most sensitive data. Run the
check below first: under this profile, any of these links whose server
can't do the hybrid stops working.

| Link | Under `pq_required` | When the server can't do the hybrid |
|---|---|---|
| Postgres | TLS 1.3, `x25519mlkem768` only | The node can't connect, so it doesn't start |
| SMTP relay, and each site's own relay | TLS 1.3, `x25519mlkem768` only | Mail isn't sent: it is held and retried, and the log names the likely cause |
| Backup destinations (S3, WebDAV, SFTP) | TLS 1.3 and `x25519mlkem768`; SSH `mlkem768x25519-sha256` | The run fails, and the failure notice says why |
| Webhooks | TLS 1.3, `x25519mlkem768` only | The delivery fails, and repeated failures disable the endpoint, which sends an alert |

When a handshake is refused, the error names the profile as the likely
cause. For Postgres, the operator's relay and SFTP destinations it points at
the check below. That check doesn't test webhooks, S3 or WebDAV
destinations, or a site's own relay, so for those, ask whoever runs the
server whether it offers `X25519MLKEM768`. A Postgres refusal shows only as
a connection error in the log, so check Postgres before you switch. Webhooks
and backups also refuse a plain `http://` URL.

The profile also changes three defaults. Under `pq_required`, a form's
notification mail holds only a link to its entries instead of the submitted
answers, unless that form is set to **The submitted answers** (#3826). Check
who receives each form's mail before you switch: only an administrator of the
site can open the link
([Choose what the notification contains](forms.md#choose-what-the-notification-contains)).
Push notifications say only that something is new, unless
`KILN_PUSH_PAYLOAD=full` ([Web Push](environment-variables.md#web-push-notifications-628), #3825).
And mail about reviews, publishing, comments and tasks holds only a link to
Kiln, with no title, name or comment, unless `KILN_WORKFLOW_MAIL_CONTENTS=full`
([What workflow and task mail says](environment-variables.md#what-workflow-and-task-mail-says)).
Automation rules' email isn't covered: it can still hold a title.

Some links stay on the default profile, because Kiln can't expect their
servers to support the hybrid:
- media storage;
- `MAIL_MODE=direct` delivery to each recipient's server;
- outside services: AI providers, oEmbed, link checks, single sign-on, and
  the update check.

Some gaps remain under this profile:
- **Unencrypted Postgres and SMTP still boot.** `DATABASE_SSL=false` and
  `SMTP_TLS=false` start with a warning, because a private network is a
  supported setup. `MAIL_MODE=direct` warns too.
- **Backup dumps negotiate their own TLS.** `pg_dump` and `pg_restore` use
  libpq, which Kiln can't restrict. To cover them, require the group on the
  server: on Postgres 18, set `ssl_groups = 'X25519MLKEM768'`
  ([Post-quantum key exchange](post-quantum.md#postgres)).
- **rclone negotiates its own TLS too.** rclone backup destinations and
  `BACKUP_RCLONE_REMOTE` run the `rclone` program, which the profile
  doesn't restrict and the check doesn't test.
- **Form answers can still leave Kiln.** A form set to **The submitted
  answers** mails them. A visitor's confirmation email carries each choice,
  number or date its subject or text names with a `[field:…]` token (never
  text the visitor typed), and the `form.submitted`
  webhook carries all of them. Kiln can't choose how a mail relay or a
  webhook's receiver passes them on
  ([Where answers are still sent](forms.md#where-answers-are-still-sent)).
- **Inbound HTTPS is outside Kiln.** Kiln can't refuse what the edge in
  front of it negotiates.

Boot refuses `pq_required` on a runtime that can't offer the hybrid, and
any value other than `pq_preferred` or `pq_required`.

### Check the other side of each link

To find out whether each link actually accepts the hybrid, run the check
from an operator's shell on a production node (#3820). Run it before go-live
and keep its output as evidence. You need a shell on the server; nothing in
the console runs it, because it opens connections to whatever the
configuration names.

1. Open a shell in the running container, for example
   `docker compose -f docker-compose.prod.yml --env-file .env.prod exec app sh`.
2. Run the check:

   ```bash
   bin/kiln_cms eval 'KilnCMS.Release.crypto_check()'
   ```

   It prints a header line with the time and the node, a table with one row
   per link, a **To fix:** list when something failed, and a last line that
   counts each result.
3. Read the first row, **This node**, before the others. It must be
   **PASS**. If it is **FAIL**, the release itself can't offer the hybrid
   ([above](#post-quantum-key-exchange)), every other link reads **SKIPPED**,
   and nothing else in the table means anything yet.
4. Fix each **FAIL** and **UNREACHABLE** row with the sentence under
   **To fix:**, then run the check again. Keep the output of the run that
   ends "Every link tested accepts hybrid post-quantum key exchange".

In a checkout, `mix kiln.crypto.check` does the same against that checkout's
configuration. Both take two options:

| Option | `mix kiln.crypto.check` | On a release | Default |
|---|---|---|---|
| The public host to test, when the configured URL isn't the one visitors reach | `--site cms.example.com` (or `host:port`) | `crypto_check(site: "cms.example.com")` | The site URL's host, on 443, when the URL is `https` |
| The bound on each probe | `--timeout 20` (seconds) | `crypto_check(timeout: 20_000)` (milliseconds) | 10 seconds |

The check makes one connection per link and offers only the hybrid
algorithm, so a server that can't use it has to refuse:

| Link | What it connects to | Passes when |
|---|---|---|
| Site (inbound) | The site's own host (`PHX_HOST`) on 443 | The edge in front of Kiln accepts `x25519mlkem768` |
| Postgres | The database host, after Postgres's TLS request | Postgres accepts `x25519mlkem768`, `DATABASE_SSL` is not `false`, and the handshake suits the TLS options of Kiln's own connection (below) |
| SMTP relay | `SMTP_HOST`, after `EHLO` and `STARTTLS` | The relay accepts `x25519mlkem768`, and `SMTP_TLS` is not `false` |
| Each enabled SFTP backup destination | The server's SSH port | The server accepts `mlkem768x25519-sha256` |

TLS 1.3 has an optional message, for old middleboxes, that some servers leave
out. The site and relay probes don't wait for it, because browsers and Kiln's
relay connection don't either. Kiln's Postgres connection does wait for it,
unless you turn that off, so the Postgres probe follows your setting and
fails when Kiln's own connection would stop there. No probe checks the
certificate, so a **PASS** doesn't cover a wrong `DATABASE_SSL_CACERTFILE`.

Each line is **PASS**, **FAIL**, **UNREACHABLE** (the probe couldn't get far
enough to tell) or **SKIPPED**. The table is followed by one fix per failure,
and the command exits 1 if any link failed or couldn't be reached, so a
go-live script can stop on it. **SKIPPED** doesn't fail the run.

This is a run of `mix kiln.crypto.check` in a development checkout: its
Postgres has TLS off, its mailer is the local preview, and its site URL is
`http`:

```console
$ mix kiln.crypto.check
Post-quantum key exchange check, 2026-12-15T20:40:05Z, node nonode@nohost

             CHECK           TARGET                    DETAIL
PASS         This node       OpenSSL 4.1.1 1 Dec 2026  offers x25519mlkem768 and mlkem768x25519-sha256
SKIPPED      Site (inbound)  -                         the site's URL is not https; name the public host with --site to test it
FAIL         Postgres        localhost:5432            the server does not offer TLS at all
SKIPPED      SMTP relay      Swoosh.Adapters.Local     the mailer is not SMTP; not covered
UNREACHABLE  SFTP backups    -                         couldn't read the backup destinations

To fix:
  Postgres (localhost:5432): Turn on ssl in postgresql.conf with OpenSSL 3.5 or later (and X25519MLKEM768 in ssl_groups on Postgres 18), then set DATABASE_SSL=true.
  SFTP backups (-): Check that this node reaches Postgres and its migrations have run (bin/migrate), then run the check again.

Not every link accepts hybrid post-quantum key exchange (1 pass, 1 fail, 1 unreachable, 2 skipped).
```

What a row's **DETAIL** says, and what to do:

| Detail | Meaning |
|---|---|
| "accepts x25519mlkem768" or "accepts mlkem768x25519-sha256" | **PASS**: that server completed the handshake with only the hybrid offered. |
| "refuses x25519mlkem768 (TLS alert …)", or "closed the connection during the handshake (likely refusing x25519mlkem768)" | **FAIL**: the server, or whatever terminates TLS in front of it, doesn't support the hybrid. For the site, turn on X25519MLKEM768 at the load balancer, CDN or reverse proxy; for Postgres, run it against OpenSSL 3.5 or later (on Postgres 18, add X25519MLKEM768 to `ssl_groups`); for the relay, ask the mail provider. |
| "accepts x25519mlkem768, but leaves out TLS 1.3's optional middlebox-compatibility message, which Kiln's Postgres connection waits for" | **FAIL**: the server is fine, but Kiln's own connection to it would fail. Usually a proxy in front of Postgres. Set `middlebox_comp_mode: false` for the database ([how](post-quantum.md#a-database-proxy-that-leaves-out-the-middlebox-message)). |
| "…; Kiln's Postgres connection leaves out TLS 1.3 (versions)" or "… x25519mlkem768 (supported_groups)" | **FAIL** even if the server accepts the hybrid: the `ssl` options your `config/project.exs` sets on `KilnCMS.Repo` keep Kiln off it. Remove the option named in brackets. |
| "…; Kiln connects without TLS (DATABASE_SSL=false)" or "(SMTP_TLS=false)" | **FAIL** even if the server accepts the hybrid: Kiln itself sends that traffic in the clear. Remove the setting. |
| "the server does not offer TLS at all" | **FAIL**: Postgres answered the TLS request with no. Turn on `ssl` in `postgresql.conf`. |
| "the relay does not offer STARTTLS" | **FAIL**: use a relay, or a port, that offers STARTTLS. |
| "refuses mlkem768x25519-sha256" | **FAIL**: the SFTP server's OpenSSH is older than 9.9. |
| "couldn't connect (…)", "the probe timed out", "no answer to the TLS request" | **UNREACHABLE**: this node can't reach the host. Check the network path and firewall, or pass a longer timeout. |
| "couldn't read the backup destinations" | **UNREACHABLE**: the node couldn't read its backup destinations from Postgres, or the migrations haven't run. |
| "not probed: this node can't offer the hybrid" | **SKIPPED**, because **This node** failed. Fix the build, then run the check again. |

- **No data is sent.** The TLS probes close the connection once the key
  exchange is done. They don't check certificates, because the key exchange
  completes before the certificate arrives. The SFTP probe refuses the
  server's host key, so it never logs in.
- **Skipped links.** A site URL that isn't `https` is skipped. To test the
  public host from a node that doesn't know it, pass it:
  `crypto_check(site: "cms.example.com")` or `--site cms.example.com`.
  Postgres over a Unix socket, `MAIL_MODE=direct`, and a mailer that isn't
  SMTP are skipped too.
- **When this node can't offer the hybrid,** every link is skipped and the
  first line fails. Fix the build first.
- **Not covered:** object storage, webhooks, single sign-on, AI providers,
  a site's own SMTP relay, and the servers `MAIL_MODE=direct` delivers to.
  Their hosts are per-site settings or third-party services.

### Exposed endpoints

- The metrics listener on every interface (`KILN_METRICS_BIND=all`) with no
  `KILN_METRICS_TOKEN` (a blank token counts as none) is **Fix now**: anyone
  who can reach the port can read it.
- The API explorer and spec (`API_DOCS_ENABLED`) or GraphQL introspection
  (`GRAPHQL_INTROSPECTION_ENABLED`) being on is **Review**. Both are off by
  default in production; turn them on only for a deployment that publishes
  its API ([variables](environment-variables.md#api-documentation-567)).

### API keys

Every key on the installation that is not revoked or expired, and whose
owner's account has not been erased:

- A **read-write** key whose owner is an administrator anywhere (a platform
  administrator, including by a temporary grant, or an active administrator
  of any site) is **Fix now**. Such a key can write anything its owner can,
  with no password or second factor.
- A key **not used for 90 days**, or expiring more than 365 days from now, is
  **Review**. A key records when it last authenticated a request, to the hour
  (the **Last used** column on **Operations → API keys**); a key never used
  since then counts from when it was created. Before #2523 the rule was a key
  created more than 180 days ago, whatever its use.
- A key whose **scope this release doesn't know** (minted by a newer release,
  met after a rollback or during a rolling deploy, #2604) is **Review**,
  never **Fix now**. It doesn't sign in on this release, but a release that
  knows the scope accepts it again, so review it and revoke it if it isn't
  wanted. When the check is **Fix now** for an administrator's read-write
  key, these keys are named in **Details** as well.
- A key with [Live writes](mcp.md#live-writes) doesn't change the result by
  itself. When the check passes or is **Review**, the line ends with how many
  such keys there are ("N of them can make live writes over MCP (rename tags
  and categories, write links): check they still need to.") and **Details**
  names them, so you can check each still needs the capability. An
  administrator's read-write key with it is **Fix now** like any other
  administrator's read-write key.

Its facts: `valid_keys` counts the keys that sign in on this release, and
`admin_read_write`, `admin_live_writes` (administrators' read-write keys with
Live writes), `live_writes_keys` (every key with Live writes),
`unused_for_90_days` and `expiring_after_365_days` count among those.
`older_than_180_days` (keys created more than 180 days ago, the rule before
#2523) is still reported for scripts that read it, but no longer changes the
result. `unrecognized_scope_keys` counts the unknown-scope keys, which
are in none of the others. An installation whose only live keys have an
unknown scope is **Review**, not N/A.

During a rolling deploy that adds a scope, the line can differ by node: a
node still on the older release warns about keys minted with the new scope,
and a node on the newer release passes them. The
[JSON endpoint](#monitor-the-posture-from-a-script) caches each node's answer
for up to 30 seconds, so a monitor behind a load balancer can see both until
every node runs the newer release.

**Details** names each key and its owner's email address. Revoke or replace
keys under **Operations → API keys**.

### Human verification

Whether suspicious sign-ins and registrations can be asked to prove they're
human ([guide](human-verification.md)). A usable provider with a check on for
sign-in or registration is **OK**, unless sign-in is checked and
`POST /api/auth/sign_in` is not. Everything else is **Review**:

- no provider (`CHALLENGE_PROVIDER` unset): "No human-verification provider
  is set up (CHALLENGE_PROVIDER). Failed sign-ins across many accounts are
  detected and alerted on, but not challenged.";
- a provider named but not usable (an unknown id or a missing key);
- both checks switched off;
- the kill switch `KILN_CHALLENGE_DISABLED`;
- a usable provider with sign-in on and `POST /api/auth/sign_in` not
  challenged. What it says depends on `CHALLENGE_API_SIGN_IN`:
  - unset: "Sign-ins through the API aren't asked to prove they're human,
    because CHALLENGE_API_SIGN_IN isn't set. A later release will ask them
    by default: set it to true to ask them now, or to false to keep today's
    behaviour." Its default is due to change
    ([For API clients](human-verification.md#for-api-clients)), so the
    check asks you to choose. The same condition logs one warning at boot;
  - set to a value Kiln cannot read as on or off: "CHALLENGE_API_SIGN_IN is
    set to a value that can't be read, so it was ignored and sign-ins
    through the API aren't asked to prove they're human. Set it to true or
    false.";
  - `false`: "Suspicious sign-ins in the browser are asked to prove they're
    human, but sign-ins through the API aren't (CHALLENGE_API_SIGN_IN=false).
    Setting it to true asks them too, per account, address and network; the
    installation-wide check stays on the browser sign-in."

  Set it to `true` when every client that signs in through the API can draw
  the widget. The API sign-in then gets the per-account (per client), the
  per-address and, for IPv6 clients, the per-network checks; the
  [installation-wide check](human-verification.md#installation-wide-pressure)
  stays on `/sign-in` either way. `false` keeps saying **Review**: it is a
  choice, but the endpoint is still unchallenged.

This check never shows **Fix now**: human verification is optional.

Its facts, while a check is on: `provider`, `sign_in`, `registration`,
`api_sign_in` (whether the endpoint is challenged) and `api_sign_in_setting`
(how `CHALLENGE_API_SIGN_IN` is set: `"true"`, `"false"`, `"unset"` or
`"unrecognized"`); with no provider set: `provider` (`null`) and `kill_switch`
(`false`). In both cases they also carry the thresholds of the failed
sign-in count across accounts: `failed_sign_in_network_threshold`,
`failed_sign_in_instance_threshold`, `failed_sign_in_instance_failures` and
`failed_sign_in_window_minutes`.

### Kiln version

Whether a newer Kiln release exists, from the same check as **Operations →
System**. A newer release is **Review**; the newest is **OK**;
`KILN_UPDATE_CHECK=false` is **Not applicable**; a failed check is
**Unknown** ("Could not tell whether a newer release exists. Open System to
check.").

The check never waits on the network. It reads only the answer the update
check has cached. When nothing is cached (after a restart, a day after the
last answer, or 15 minutes after a failed check), it starts one update check in the background and shows
**Unknown**: "Checking for updates; reopen this page in a minute." Reopen the
page or select **Run checks again** after a minute to see the answer.

This makes Security posture the second place, after **System**, that can
send the update request: the same unauthenticated request to kilncms.dev,
falling back to GitHub, carrying nothing that identifies the installation
([what is sent](data-flows.md)). It is sent only when a platform
administrator opens the page or calls the
[JSON endpoint](#monitor-the-posture-from-a-script) with nothing cached, and
at most one runs at a time on each server.
`KILN_UPDATE_CHECK=false` turns it off on both pages.

### Security notices for Kiln

Whether a security notice kilncms.dev publishes covers the Kiln version this
server runs (#2522), or the version of the plugin SDK (`kiln_plugin`) it
bundles (#2626). **Kiln version** above only says a newer release exists,
which is **Review**; this line is **Fix now** when the release you run has a
known hole. The SDK ships inside Kiln, so updating Kiln updates it.

| Line | When |
| --- | --- |
| **Fix now** | A notice covers this version, or the bundled SDK's, at any severity: "A security notice covers Kiln 1.8.0.", "A security notice covers the plugin SDK this Kiln bundles (kiln_plugin 1.7.0).", or both. **Details** lists each one: "GHSA-xxxx-xxxx-xxxx (high): fixed in 1.8.1.", "GHSA-xxxx-xxxx-xxxx (high, plugin SDK): fixed in 1.7.1.", or "... no fixed release is listed yet." |
| **Unknown** | A notice names Kiln or the SDK but can't be placed against its version (see below), the feed didn't answer ("Could not reach the security notices feed. Open System to check."), `KILN_SECURITY_NOTICES_URL` isn't a usable URL, or nothing is cached yet ("Checking security notices; reopen this page in a minute."). |
| **OK** | "No published security notice covers Kiln 1.8.0 or the plugin SDK it bundles." |
| **Not applicable** | `KILN_UPDATE_CHECK=false` ("Security notice checks are turned off (KILN_UPDATE_CHECK=false)."), even if the plugin check has the feed cached; or the feed is off: `KILN_SECURITY_NOTICES_URL=false`, or a fork or mirror of the update feed that names no notices feed. |

Plugin notices work differently: a low or medium notice on a plugin is
**Review**. A notice on the running core, or on the SDK every plugin runs on,
is a known way into the whole installation, whatever its rating, so here
every severity is **Fix now**.

The report's JSON carries the counts for both: `version`, `affected`,
`unplaceable` and `notices` for Kiln, and `sdk_version`, `sdk_affected`,
`sdk_unplaceable` and `sdk_notices` for the SDK. While a notice names a
package whose version can't be read, that version is `null`.

**How a notice is matched.** A notice concerns Kiln when one of its packages
is `kiln_cms`. The publishing script writes that name for every advisory
vulnerability that names no package, including one listed beside a named
plugin. A notice concerns the SDK when one of its packages is `kiln_plugin`;
it is placed against the `kiln_plugin` version this build loaded, which is
the one Kiln was compiled against. A notice naming both is checked against
both. Then ([ADR 0117](decisions/0117-a-security-notice-matches-on-its-affected-range-alone-and-patched-versions-are-only-displayed.md)):

- **Only the affected range decides.** A notice covers this version when the
  version falls inside its affected range (`affected_versions`, or for the
  SDK its own per-package range, below), release candidates included.
  `patched_versions` is shown ("fixed in 1.8.1") and never consulted: the
  publisher leaves out a line that has no fix yet, so reading it as a verdict
  would clear an unfixed newer line, or a version inside a range that
  reopened after a fix. Plugin notices follow the same rule.
- **An unreadable range is Unknown**: empty, malformed, or the word
  `unknown`. Details: "*id*: its affected versions can't be read."
- **For Kiln, a notice naming several packages is Unknown when this version
  is inside its ranges.** Kiln's version is checked against the ranges of
  all its packages joined, with no record of whose is whose, so the one that
  matched may be a plugin's. (The per-package `affected` field that
  [Installed plugins](#installed-plugins) reads is not used for Kiln.)
  Details: "*id* names several packages; whether it covers Kiln can't be
  told." Outside every range, the notice doesn't concern this version.
- **For the SDK, its own range decides when the notice lists one per
  package** (the `affected` field). A notice that lists ranges per package
  but none for `kiln_plugin`, or one that can't be read, is Unknown:
  "*id*: its affected versions of the plugin SDK can't be read." An older
  notice without that field is read like Kiln's: "*id* names several
  packages; whether it covers the plugin SDK can't be told."
- **A version that can't be read is Unknown** ("Could not read this Kiln's
  version.", or "A security notice names the plugin SDK (kiln_plugin), but
  the version this Kiln bundles can't be read."), but only while some notice
  names that package. A build without a version reports `0.0.0`, which
  counts as unreadable. A match on the other package still fails the line.

**What it can't tell you.**

- **A build from `main` between releases can read as affected after the fix
  merged.** Kiln's version is raised to the next release only when that
  release is cut, so a build from `main` that already has the fix still
  reports the affected version. Run a tagged release, or check the advisory
  against your commit.
- **A loose range errs on the strict side.** A notice whose affected range
  was never narrowed to exclude the fixed releases flags them as covered.

**What is sent, and when.** One request (up to five pages) to the security
notices feed, which carries nothing about this installation. It is the same
fetch and the same cache as the [Installed plugins](#installed-plugins)
line, so the two lines make at most one request between them, and the feed
is now asked even when no plugin is installed. Like the Kiln version line,
this one never waits on the network: on a cold cache (after a restart, a day
after the last answer, or 15 minutes after a failed request) it starts one
background request and shows **Unknown**. System asks too, when a platform
administrator opens it with nothing cached, and when they select **Check
now** ([data flows](data-flows.md)).

When a fresh answer shows the running Kiln covered, the server log says, once
per request: "Kiln 1.8.0 is covered by security notice(s) GHSA-xxxx-xxxx-xxxx;
update it (System, Updates)." When the bundled SDK is covered it says: "The
plugin SDK this Kiln bundles (kiln_plugin 1.7.0) is covered by security
notice(s) GHSA-xxxx-xxxx-xxxx; update Kiln (System, Updates)." It names only
the notice ids, and it is written only while `KILN_UPDATE_CHECK` is on.

#### Check whether a notice covers your Kiln

You need to be a platform administrator.

1. In the console, open **Operations**, then **System** (`/editor/system`).
   The **Updates** card has a **Security notices** line under the update
   status. It says "Checking security notices..." the first time, then the
   same sentence the Security posture line shows. The line is missing when
   `KILN_UPDATE_CHECK=false`.
2. Read it. A covered version has a red **Security notice** badge, one line
   per notice with the release that fixes it, and an **Advisory *id*** link
   to each notice. A notice on the bundled plugin SDK says "plugin SDK" in
   its line. A notice that can't be matched has an **Unknown** badge. A clean
   version has no badge. **How notices are matched** opens this section of
   the guide.

   A red **Security fix** badge beside "Update available" is a different
   thing. It repeats what the release list on kilncms.dev says about the
   newer release (**Includes security fixes** when an earlier release you
   have not taken was the fix). It does not say this installation is
   affected, and it is missing when the release list could not be read. The
   **Security notices** line is the one that answers that.
3. To ask past the cache, select **Check now**. It checks for updates and
   asks the notices feed again; a second press within a minute shows the
   answer already cached.
4. If a notice covers you, read the advisory and update Kiln to the fixed
   release ([Updating a project to a release](releasing.md#updating-a-project-to-a-release)).
   A notice on the SDK is fixed the same way: the SDK ships inside Kiln.
   After the deploy, the line reads "No published security notice covers
   Kiln *version* or the plugin SDK it bundles."

| What you see | What it means |
| --- | --- |
| "Couldn't reach the security notices feed. This says nothing about whether a notice covers this version." | The request failed or took longer than a minute. The failure is kept for 15 minutes; select **Check now** to ask sooner. A server that can't reach `kilncms.dev` through its firewall always ends here. |
| "KILN_SECURITY_NOTICES_URL is not an absolute http(s) URL, so no notice was checked." | Fix the value: it must be `http://` or `https://` with a host. |
| "The security notices feed is turned off (KILN_SECURITY_NOTICES_URL=false, or a fork or mirror of the update feed)." | Nothing is asked. A fork that publishes its own notices sets `KILN_SECURITY_NOTICES_URL` to its site. |
| "You need admin access to do that." | You selected **Check now** after losing platform administrator rights. Nothing was asked. |

<a id="pre-operation-backups"></a>

### Backups before risky operations

Whether a failed backup before a risky operation still stops it (#2228).
Each boot that has a migration pending takes a database backup first, and so
do the editor's **Empty trash** and deleting a form that has submissions; a
backup that fails stops the operation
([Backups before risky operations](backups.md#backups-before-risky-operations-2228)).
`BACKUP_BEFORE_ALLOW_FAILURE` lets an operation go ahead after its backup
failed. It is meant for one deploy, and left set it lets the next such
operation run with no backup behind it.

| Line | When |
| --- | --- |
| **OK**: "A failed backup stops the operation it was taken for." | At least one operation's backup is on, and `BACKUP_BEFORE_ALLOW_FAILURE` names none of those. |
| **Review**: "BACKUP_BEFORE_ALLOW_FAILURE lets these run after a failed backup: *operations*." | `BACKUP_BEFORE_ALLOW_FAILURE` names an operation whose backup is on (`all` names every one). It lists only those. Unset it once the deploy that needed it is done. |
| **Not applicable**: "In-app backups are off (BACKUP_ENABLED=false), so none is taken before risky operations." | `BACKUP_ENABLED=false`. |
| **Not applicable**: "No backup is taken before any risky operation (*settings*)." | `BACKUP_BEFORE_MIGRATE`, `BACKUP_BEFORE_EMPTY_TRASH` and `BACKUP_BEFORE_DELETE_FORM` are all false. |

When some operations take a backup and others don't, an **OK** or **Review**
line ends with "No backup is taken before *operations* (*settings*).", for
example `No backup is taken before delete_form (BACKUP_BEFORE_DELETE_FORM=false).`,
so it is never read as covering them.

Turning a backup off is **Not applicable** rather than **Review**: there is
then no backup for a failure to stop on, and an installation that backs its
database up another way chose that. `BACKUP_BEFORE_ALLOW_FAILURE` naming an
operation whose backup is off changes nothing, so it does not count; with
every backup off the check is **Not applicable** even with it set. The check reads the settings of the
node serving the page. A value of
`BACKUP_BEFORE_ALLOW_FAILURE` with an unknown name is refused at boot, so it
reads as unset here.

### Malware scanner

Whether the ClamAV daemon that `CLAMAV_HOST` or `CLAMAV_SOCKET` names is ready
to scan files (#2263). It scans the files visitors send through a **File
upload** field on a public form
([Take a file on a form](forms.md#take-a-file-on-a-form)), and nothing else
in Kiln uses it. When a scan can't be made the
file is refused, so none of these lines means that files got through unchecked.

| Line | When |
| --- | --- |
| **OK**: "The malware scanner answers and its signatures are up to date." | It answered, and its signatures are at most 7 days old. **Details** has its version and the date. |
| **Review**: "The malware scanner's signatures are more than 7 days old. Check that freshclam runs." | `freshclam` downloads new signatures. It has stopped, or can't reach ClamAV's servers. |
| **Review**: "The malware scanner answers, but doesn't say how old its signatures are." | Usually a daemon that has no signatures yet. |
| **Review**: "The malware scanner doesn't answer, so every file would be refused." | Nothing at that address, something that isn't `clamd`, or no answer within 3 seconds. A daemon that has just started takes a minute or more to load its signatures. |
| **Review**: "The malware scanner's settings can't be used, so it is off. ..." | `CLAMAV_HOST` and `CLAMAV_SOCKET` are both set, or the socket's path is not a full path. |
| **Review**: "No malware scanner is set up, so forms can't take files: a form with a required file upload is closed." | Neither is set, and at least one form on the installation, on any site, has a file upload field. Until a scanner is set up, those forms' optional file fields are not shown, and a form that requires a file is closed. |
| **Not applicable**: "No malware scanner is set up. No form has a file upload field, so nothing uses one." | Neither is set, and no form on any site has a file upload field. |

This check asks the daemon each time it runs, from the node serving the page.
It can't see how the daemon is configured: `clamd` has no command for that, so
check the [`clamd.conf` settings](environment-variables.md#malware-scanner-clamav-2263)
yourself.

### File uploads on forms

Whether the forms that have a **File upload** field are held to a human
check (#2263). A file a visitor sends is read only after a passed check, so
a form with a file field and no check takes no file: its optional file
fields are not shown, and a form that requires a file is closed
([When the site cannot take files](forms.md#when-the-site-cannot-take-files)).
Nothing is exposed in that state, and it is rarely what the admin who added
the field wants, so this check is **Review** at most, never **Fix now**.

| Line | When |
| --- | --- |
| **OK**: "Every form with a file upload field asks for a human check." | The operator's settings give forms a usable provider, and every form with a file upload field has **Ask visitors to complete a human-verification check** ticked. |
| **Review**: "Human verification is off or not set up for forms in this installation's settings. A form takes no files unless its site has its own verification set up, and a form with a required file upload is closed." | At least one form has a file upload field, and the operator's settings give forms no check: no usable provider (`CHALLENGE_PROVIDER`, `CHALLENGE_SITE_KEY` and a secret), `CHALLENGE_FORMS=false`, or `KILN_CHALLENGE_DISABLED`. [Turn on human verification](human-verification.md#turn-on-human-verification). |
| **Review**: "2 forms have a file upload field and ask for no human check, so they take no files. Turn on human verification for them." | The operator's settings give forms a check, and that many forms with a file upload field don't have the box ticked. Tick it on each form's **General** tab ([Ask for a check on a form](human-verification.md#ask-for-a-check-on-a-form)). |
| **Not applicable**: "No form has a file upload field." | No form on any site has one. |

The line names no form and no site. Find the forms in each site's
**Forms** list: the builder shows "File uploads are off: file uploads need a
human check on this form." on the file field.

Its facts, for monitoring: `forms_with_file_fields` (a count, across
sites), `check_available` (whether the operator's settings give forms a
check; absent when no form has a file field) and `unchecked` (how many of
those forms ask for no check; present only while `check_available` is
true).

The check counts from two things only: the operator's human-verification
settings on the node serving the page, and each form's own box. It doesn't
read a site's own settings, so:

- A site whose own verification settings are broken, or whose admin turned
  verification off for the site, is not seen here. Its forms take no files,
  and the builder says so on each form. Broken settings have a line of their
  own under **This site**:
  [Human verification on this site's forms](#site-human-verification).
- With no provider in the operator's settings, the second line is shown even
  when a site has [keys of its own](human-verification.md#a-sites-own-keys).
  That site's forms do take files when they ask for a check; open one in the
  builder to confirm that its file field carries no warning.

### Installed plugins

Whether each plugin built into this release still checks out (#2244), from
the same check as **Operations → System → Plugins**. A plugin is checked when
it comes from Hex, git or a path; a plugin built from this project
(`projects/`) has nothing upstream to compare with and is left out.

| Line | When |
| --- | --- |
| **Fix now** | Any plugin fails: its package changed on Hex since this build, a security notice of high, critical or unrated severity covers the installed version, or Hex retired the release for security. |
| **Review** | Any plugin warns: a low or medium notice, the version is not published on Hex, Hex retired it for another reason, no release on Hex for 24 months (`KILN_PLUGIN_STALE_MONTHS`), or its `kiln_plugin` requirement doesn't accept the SDK this Kiln bundles. |
| **Unknown** | "Checking plugins; reopen this page in a minute." (nothing cached yet), or "Could not reach Hex or the security notices feed. Open System to check." |
| **OK** | "Every plugin matches Hex and has no known security notice." With a git or path plugin installed, the line reads "No installed plugin has a known security notice or SDK problem." and a detail says those plugins were checked for security notices and SDK support only. With the security notices feed off (`KILN_SECURITY_NOTICES_URL=false`, or a fork or mirror that names no feed), the line says only what was checked: "Every plugin matches Hex and has no security notice on Hex." for Hex plugins alone, "No installed plugin has an SDK problem; security notices were not checked." for git or path plugins alone, and "No installed plugin has an SDK problem or a security notice on Hex; the security notices feed was not checked." for both. |
| **Not applicable** | "No plugins are installed from Hex, git or a path.", or plugin checks are turned off. With checks off, a plugin whose `kiln_plugin` requirement this Kiln doesn't meet is still **Review**: that part needs no request. |

**Details** lists up to ten reasons, one sentence each, the same sentences
System shows under each plugin. **Fix** opens System, where each plugin has
its own badge; see [Check your installed plugins](#check-your-installed-plugins).

Like the Kiln version line, this one never waits on the network. On a cold
cache (after a restart, a day after the last answer, or 15 minutes after a
check that failed) it starts one check in the background and shows
**Unknown**; reopen the page after a minute.

**What is sent, and where.** For each plugin locked from hex.pm, two
requests to hex.pm, which tell hex.pm the plugin's package name and version.
And one request (up to five pages) to the security notices feed on
kilncms.dev, which carries nothing about this installation, shared with
[Security notices for Kiln](#security-notices-for-kiln). A deployment with
no plugin from Hex, git or a path sends nothing for this line, though the
Kiln line still asks the notices feed. Turn the check
off with `KILN_PLUGIN_HEALTH_CHECK=false`; `KILN_UPDATE_CHECK=false` turns it
off too unless `KILN_PLUGIN_HEALTH_CHECK` is set
([variables](environment-variables.md#plugin-health-check-2244),
[data flows](data-flows.md)).

**What it can and can't tell you.**

- **"Changed on Hex" is about Hex, not about your server.** The check
  compares the checksum this build's lockfile recorded with the one hex.pm
  publishes for that version now. `mix deps.get` already refuses a lockfile
  whose checksum differs from Hex's, so a difference after the build means
  Hex's record changed (the release was replaced, or the registry was
  tampered with), the build used a mirror or an offline cache, or the
  lockfile was edited by hand. The check does not re-hash the compiled code
  in the running release.
- **Git and path plugins can't be verified.** Hex has no checksum for them.
  They are still checked against the notices feed and for their
  `kiln_plugin` requirement, which is why they can pass here while System shows **Can't
  verify**. A plugin from a private Hex repository is treated the same way.
- **The kilncms.dev feed lists first-party notices only**: Kiln and the
  Kiln project's own plugins. For a third-party plugin, the only notices
  checked are the ones Hex lists on the installed release.
- **A notice naming several packages** pairs each package with its own
  version range (the notice's structured `affected` field, #2566), so each
  plugin is matched against its own range alone: inside it, the plugin
  reads **Security notice**; outside it, the notice doesn't apply, even
  when the plugin's version falls inside another package's range. A plugin
  the notice names without a range of its own, or whose range can't be
  read, reads **Unknown**. A notice published before the structured field
  existed carries one joined set of ranges for all its packages: outside
  every range is still "not affected", but inside one the plugin reads
  **Unknown** rather than matched, since the range may be another
  package's.
- **Only the affected range decides.** A notice's fixed-in versions are
  shown, never used to clear a plugin; see
  [how a notice is matched](#security-notices-for-kiln).

## How the checks are run

All the checks run at once, each in its own process with its own deadline,
so the page waits at most as long as the slowest deadline.

- **Each check has a deadline.** It is one second unless the check asks for
  more, and never less than 0.1 seconds or more than five. The core's three
  two-step sign-in checks, the API key check and the security alerts check
  take three, and the malware scanner check four. A check still running at its
  deadline is stopped and shows "This check could not run: it took too
  long."
- **A broken check is one line, not a broken page.** A check that raises,
  throws or exits shows "This check could not run: it failed."; one that
  answers something that isn't a result, or a result the core can't clean
  up, shows "...it gave an answer the page
  can't show." The error is written to the server log ("Security posture
  check `<id>` (`<module>`) failed with ..."), never shown on the page.
- **The deadline holds without the page.** Each check's process stops itself
  at its deadline, even if the page that started it has been closed.
- **A plugin's names are read under a deadline too.** Each plugin's
  `security_checks/0` and its checks' titles, descriptions, scopes and
  timeouts are read in a process of their own, one per plugin, with one
  second for the lot. A plugin that blocks there, or whose reading fails or
  finds no room, is stopped and logged, and its checks are replaced by one
  **Plugin security checks** line (`core.plugin_checks_unread`) that could
  not run, naming the plugin, rather than holding up the page. The core's
  own checks are not affected. Why the checks run this way, with no actor and a
  sanitized result, is in
  [ADR 0107](decisions/0107-a-posture-check-reads-the-enforcing-resolver-and-a-plugin-check-runs-with-no-actor-under-a-deadline.md).
- **Work a check hands off is not stopped.** If a check starts another
  process or calls a long-running server, that work is not part of the
  check's process and is not stopped at the deadline.
- **Room is limited.** Checks run under their own task supervisor, at most 50
  at once on each server, so slow checks cannot crowd out the rest of Kiln.
  A check that finds no room shows "This check could not run: the server was
  busy."

Each check emits `[:kiln_cms, :security_posture, :check, :stop]` (measurement
`duration` in native units; metadata `id`, `status`, `error`), and a check
that crashed also emits `[:kiln_cms, :security_posture, :check, :exception]`
(metadata `id`, `kind`). No metric is defined for them by default.

## Running the checks again

**Run checks again** reruns every check. It is limited, because each run
starts one process per check:

- **On one page**, it is refused while the checks are still running ("The
  checks are already running.") and for five seconds after the last time you
  selected it ("The checks just ran. Try again in a few seconds.").
- **For one site**, at most three reports run at once on each server, counting
  every open page, every reload and every run for the
  [JSON endpoint](#monitor-the-posture-from-a-script). A fourth shows "The checks are already
  running for this site. Try again in a moment." Other sites are not affected.

## Monitor the posture from a script

`GET /api/security/posture` answers the same report as JSON (#2521), for an
uptime monitor or a scheduled job. The request, the credential, every field
and every status code are in the API guide:
[Security posture (monitoring)](api.md#security-posture-monitoring). In
short:

1. Mint a **Read-only** API key under **Operations → API keys**
   (`/editor/api-keys`), owned by an administrator of the site, or by a
   platform administrator to get **This installation** too. Not a read-write
   key: the **API keys** line reports a read-write key owned by an
   administrator as **Fix now**. A drafts-only (`draft_write`) key is always
   refused.
2. If the site has an [admin allowlist](admin-allowlist.md), add the
   monitor's network to it. The endpoint answers only to listed networks.
3. Call it on the site's own host:

   ```bash
   curl -s https://cms.example.com/api/security/posture \
     -H "authorization: Bearer $KILN_API_KEY"
   ```

   The answer's `status` is the page's summary badge (`pass`, `warn` or
   `fail`), `counts` has the number of lines of each kind, and `checks` has
   one entry per line, with its `id`, `status`, `summary` and `facts`. Send
   no `Accept` header, `application/json` or `*/*`: any other type, such as
   a monitor's default `text/html`, gets a `406` instead of the report
   (#2645).

What to alert on:

- **Alert at once on `"status": "fail"`**, or on `counts.fail` above zero:
  some line is **Fix now**.
- **Alert on a `warn` only when it lasts**, say across several checks over
  an hour. `warn` covers **Review**, **Unknown** and **Could not run**, and
  some of those clear by themselves. Right after a server starts or a deploy,
  the **Kiln version**, **Security notices for Kiln** and **Installed
  plugins** lines are **Unknown** with `"facts": {"pending": true}` while
  their background check runs (they are installation lines, so only a
  platform administrator's key sees them). The first answer after a deploy is
  therefore often `warn`; a later one, a minute or so on, has the real
  answer.
- **Read `counts` for the totals and `checks` by `id`** for a particular
  line. Don't match on `title` or `summary`: they are English sentences that
  may change in any release.

What the JSON leaves out, and why:

- **No Details.** The email addresses and key names under **Details** are
  never in the JSON. Open the page to see who a line is about.
- **Up to 30 seconds old.** Each server runs the checks at most once every
  30 seconds per site (and per kind of caller), whoever asks, and answers
  from that run in the meantime; `generated_at` says when it ran. A fix you
  just made shows within 30 seconds. **Run checks again** on the page is not
  cached.
- **In English**, whatever the site's language.

Calling the endpoint runs the checks like opening the page does. With a
platform administrator's key, it starts the same background update, security
notices and plugin checks the page does when nothing is cached, and so sends
the same requests ([what is sent](data-flows.md)).

## What it does not check yet

- Whether a connection actually negotiated post-quantum key exchange, and
  what the proxy in front of Kiln offers browsers. Both need calls to other
  servers, which this page doesn't make (the malware scanner check, which asks
  your own ClamAV daemon, is the one exception). Run
  [`mix kiln.crypto.check`](#check-the-other-side-of-each-link) instead.

The report is also available as JSON for monitoring; see
[Monitor the posture from a script](#monitor-the-posture-from-a-script).
There is no alert built in: Kiln does not tell anyone when a line changes.

## When something goes wrong

| What you see | What it means |
| --- | --- |
| "You don't have permission to see this site's security posture." | You are not an administrator of this site, or no longer are. Ask an administrator of the site. |
| "The checks could not be run. Try again in a moment." | The report as a whole failed. The server log has the reason. |
| "The checks are already running for this site. Try again in a moment." | Three reports of this site are already running on this server. Wait for one to finish. |
| A line says "This check could not run: ..." | That one check failed; the rest of the page is current. See [How the checks are run](#how-the-checks-are-run). |
| Kiln version says "Checking for updates; reopen this page in a minute." | Nothing was cached yet, and the update check has started in the background. |
| Security notices for Kiln says "Checking security notices; reopen this page in a minute." | Nothing was cached yet, and the notices feed is being asked in the background. |
| Security notices for Kiln says "Could not reach the security notices feed. Open System to check." | The request failed. The answer is kept for 15 minutes, then the next visit asks again. See [Security notices for Kiln](#security-notices-for-kiln). |
| Installed plugins says "Checking plugins; reopen this page in a minute." | Nothing was cached yet, and the plugin check has started in the background. |
| Installed plugins says "Could not reach Hex or the security notices feed. Open System to check." | A request failed. The answer is kept for 15 minutes, then the next visit asks again. **Details** names each plugin that could not be checked. See the System table in [Check your installed plugins](#check-your-installed-plugins). |
| A plugin's line is missing | The plugin's check doesn't meet the contract, or uses an id already taken. The server log says "Security posture: ... is not a usable check and is skipped", "... takes the reserved id ...", or "... repeats the id ..."; `mix kiln.plugins.doctor` reports the same before deploy. |

## Add a check from a plugin

A plugin can add its own lines to the page with `security_checks/0` and the
`Kiln.Security.Check` contract, new in `kiln_plugin` 1.4. It works from a
plugin shipped as a Mix dependency as well as from an overlay. The lines show
"From the *plugin name* plugin" under their summary.

1. Require the SDK version that has the contract, in the plugin's `mix.exs`:

   ```elixir
   {:kiln_plugin, "~> 1.4"}
   ```

2. Write the check. A check that reads the plugin's own configuration:

   ```elixir
   defmodule MyPlugin.WebhookSecretCheck do
     use Kiln.Security.Check

     @impl Kiln.Security.Check
     def id, do: "my_plugin.webhook_secret"

     @impl Kiln.Security.Check
     def title, do: "Webhook signing secret"

     @impl Kiln.Security.Check
     def description, do: "An unsigned webhook can be sent by anyone who knows its URL."

     @impl Kiln.Security.Check
     def scope, do: :deployment

     @impl Kiln.Security.Check
     def run(_context) do
       if Application.get_env(:my_plugin, :webhook_secret) in [nil, ""],
         do: fail("Incoming webhooks are not signed.", facts: %{signed: false}),
         else: pass("Incoming webhooks are signed.", facts: %{signed: true})
     end
   end
   ```

3. List it in the plugin's entry module:

   ```elixir
   @impl Kiln.Plugin
   def security_checks, do: [MyPlugin.WebhookSecretCheck]
   ```

4. Test it in the plugin. `conformance/1` checks every callback except
   `run/1`, and `run/1` can be called with a context you build:

   ```elixir
   assert Kiln.Security.Check.conformance(MyPlugin.WebhookSecretCheck) == :ok

   context = %Kiln.Security.Check.Context{build_env: :prod, now: DateTime.utc_now()}

   assert %Kiln.Security.Check.Result{status: :fail} =
            MyPlugin.WebhookSecretCheck.run(context)
   ```

5. In the site, run `mix kiln.plugins.doctor`. It reports a check that fails
   `conformance/1`, an id under `core.`, and an id that two modules share.
   `mix kiln.plugins.list` counts each plugin's security checks.
6. Deploy, and open **Security posture**. A `:deployment` check appears under
   **This installation**, for platform administrators; a `:site` check under
   **This site**.

### The rules a check follows

**Callbacks.** `id/0`, `title/0`, `scope/0` and `run/1` are required;
`description/0` and `timeout/0` are optional. The core calls `id/0`,
`title/0`, `scope/0`, `description/0` and `timeout/0` every time the page
runs its checks, before any check starts. They must return constants and
must not block. They are read in the reader's locale (`Gettext.get_locale/0`
answers it, so a plugin's own `gettext` translates the title), in one process
per plugin with a deadline of one second for all of that plugin's checks
together. A plugin whose callbacks take longer has all its checks replaced, in that
report, by one **Plugin security checks** line that could not run, and the
server log says "Security posture: the checks of `<plugin>` could not be
read (it took longer than 1000 ms)". `run/1` has its
own deadline, below.

**`security_checks/0`.** It must return a list of modules. One that raises,
or returns anything else, adds no checks, and the server logs it once per
plugin on each server until it restarts ("`<plugin>`.security_checks/0
raised"). `mix kiln.plugins.doctor` reports it on every run.

**Ids.** Lowercase, dotted, at most 64 characters: a letter, then letters,
digits or `_`, then at least one `.segment` (`my_plugin.webhook_secret`). Use
the plugin's name as the first segment. Ids that start with `core.` belong to
Kiln, and a plugin check that uses one is never shown. If two plugins'
checks share an id, the one from the plugin registered first is shown and
the other is skipped.

**Scope.** `:site` when the answer depends on the site being looked at (its
settings, its people). The check gets the site's id in `context.org_id` and
is shown to that site's administrators. `:deployment` when it is about the
whole installation. `context.org_id` is then `nil`, and the line is shown
only to platform administrators. If the answer would tell one site's
administrators about another site, it is a `:deployment` check.

**No actor.** The context carries the site, the build environment
(`build_env`), the time the report started (`now`; use it instead of the
clock, so tests can move it) and the reader's locale. It does not carry the
person reading the page. A check is not run as anyone: it reads what it needs
itself, and must reveal no more than its summary, details and facts say.

**Answers.** Build the result with `pass/2`, `warn/2`, `fail/2`, `unknown/2`
or `n_a/2`. Answer `unknown/2` when the check cannot tell, never `pass/2`.
Each takes a one-sentence summary and these options. The core trims a result
to these limits rather than refusing it:

| Field | Limit | What the core does past it |
| --- | --- | --- |
| summary | 300 characters | Cut, with "…" |
| `:details` | 10 strings of up to 300 characters each, shown only on the page | Strings past ten dropped, long ones cut, non-strings dropped |
| `:fix_path` | A console path: starts with `/editor/`, with no `//`, backslash, whitespace or control characters, at most 300 characters | Dropped: no **Fix** link |
| `:docs_url` | An `https://` URL with a host, no user or password, none of `"`, `'`, `<`, `>`, `\` or whitespace, at most 500 characters | Dropped: no **Learn more** link |
| `:facts` | 20 entries; keys are strings or atoms of up to 64 characters; values are `nil`, a boolean, a number or a string of up to 300 characters | Other values dropped; long strings cut; the first 20 by key kept |

A `title/0` of up to 120 characters and a `description/0` of up to 1000 are
checked by `conformance/1`; longer ones make the check unusable.

**Facts never carry a secret.** No token, key, password or person's address
in `facts`. They are machine-readable values, published as they are to
monitoring tools at
[`GET /api/security/posture`](api.md#security-posture-monitoring), to every
administrator who can see the line. Names and addresses belong in `details`,
which only the page shows, and only when the reader needs them to act. A
check's `summary` is published there too; its `details` and `description`
are not.

**Text that is not valid UTF-8** in the summary, a detail, a fact key or a
string fact value has each bad byte sequence replaced with U+FFFD before it
is trimmed. A `fix_path` or `docs_url` that is not valid UTF-8 is dropped.
A title or description that is not valid UTF-8 is repaired the same way by
the core, so the line still shows; a plugin name that is not valid UTF-8 is
replaced by the plugin's module name.

**Locale.** The page shows the summary and details exactly as written. To
translate them, use `context.locale` with the plugin's own Gettext backend.
For the [JSON endpoint](#monitor-the-posture-from-a-script) the locale is
always `"en"`. The core sets the locale only for its own backend:

```elixir
def run(%Kiln.Security.Check.Context{locale: locale}) do
  Gettext.with_locale(MyPlugin.Gettext, locale, fn ->
    pass(gettext("Incoming webhooks are signed."))
  end)
end
```

**Deadline.** `timeout/0` is in milliseconds: 1000 if the check does not
define it, and held to 100–5000. Keep the work inside `run/1`, and give any
call it makes its own timeout shorter than the deadline. A `Task` it starts,
or a message it sends to a `GenServer`, is not stopped when the check is.

**Compatibility.** A plugin built against `kiln_plugin` older than 1.4 has no
`security_checks/0` and adds no lines. `use Kiln.Plugin` defines it as `[]`.
Within 1.x the contract's rules only loosen: a check that conforms now keeps
conforming.
