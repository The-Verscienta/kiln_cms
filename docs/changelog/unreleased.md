# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="scanner-guard-browser-misses-upgrade"></a>

- **Sites that turned on smart 404 blocking (`KILN_SCANNER_BLOCKING`): browser visitors can now be blocked, and `/wp-includes` is no longer a default bait path.** Nothing changes for a site with the guard off (the default).
  - **What to expect.** Requests carrying `Sec-Fetch-Mode`, `Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other than `none`/`same-origin` used to be left out of the count. They now get an allowance of `KILN_SCANNER_BLOCKING_THRESHOLD` misses per window and count after it; an address sending only these is blocked on miss `2 × threshold + 1` (121 with the defaults). A page elsewhere that makes its visitors' browsers request many missing paths on your site can therefore get those visitors' addresses blocked, and so can heavy traffic from one shared public address (carrier NAT, an office gateway). Signed-in staff behind a blocked address are refused the console too, unless the address had a successful sign-in in the last 24 hours when the block tripped. See [How a visitor can end up blocked](../ip-blocking.md#how-a-visitor-can-end-up-blocked).
  - **WordPress migrations.** `/wp-includes` left the built-in `bait_paths`: imported content often loads scripts and images from it, and the **404s** tab does not list those misses. If your overlay sets `bait_paths` and includes `/wp-includes`, remove it on a migrated site; a list you set replaces the built-in one and is kept as written.
  - **Watch.** `ip_auto_blocked` events with `fetch_metadata: true` in the security log are blocks tripped by such requests. Remove a rule on `/editor/ip-blocks`, or raise `KILN_SCANNER_BLOCKING_THRESHOLD` (it sizes the allowance too).
  - No migration, no new setting. Rolling the pin back restores the previous counting; rules created meanwhile stay until they expire or are removed.

## Upgrade notes

<a id="anonymous-mail-ceilings-upgrade"></a>

- **New limits on newsletter confirmations and form autoresponders withhold mail without telling anyone, so check their defaults against your traffic.** The two mails a visitor without an account can cause now count against hourly ceilings and, for the confirmation, a daily budget per address across all sites ([what changed](#anonymous-mail-ceilings)). The defaults:

  | Variable | Default | What it caps |
  |----------|---------|--------------|
  | `KILN_ANONYMOUS_MAIL_SITE_HOURLY` | 300 (1 to 1,000,000) | Confirmations, and separately autoresponders, one site sends in a clock hour |
  | `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY` | 10,000 (1 to 10,000,000) | The same, for every site together |
  | `KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY` | 5 (1 to 1,000) | Confirmation mails one address gets in a day from every site together |

  A value that is not a whole number in range keeps the default with a boot warning. A withheld mail shows nowhere in the editor and the visitor sees the usual page, so the signals are the log and telemetry: a full ceiling logs a warning naming the site and the limit (at most once a minute per node), and every withheld mail emits `[:kiln_cms, :anonymous_mail, :withheld]` with `purpose` and `scope`. A site that runs a sign-up campaign or a busy form with an autoresponder above 300 an hour should raise `KILN_ANONYMOUS_MAIL_SITE_HOURLY` before upgrading. See [environment-variables.md](../environment-variables.md#mail-a-visitor-can-make-kiln-send) and [observability.md](../observability.md#mail-withheld-from-anonymous-requests).
  - No migration. The counts live in the existing throttle table; rolling the pin back is safe and drops the limits.

## Upgrade notes

<a id="security-log-minimum-retention-upgrade"></a>

- **A site's security log keeps events for at least 90 days after the upgrade.** A site's retention window is now `0` (forever) or at least the operator's minimum, `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` (90 when unset).
  - **Who is affected.** Sites whose admin saved a window from 1 to 89 days on **Security log**. Their stored value is not rewritten: it reads as 90, the prune keeps 90 days of events, and the page shows "Events are deleted 90 days after they happen." with a note that the site's setting is below the server's minimum. Saving a value below 90 is refused with "Enter 0, or a whole number of days from 90 to 36500.", for every account, platform admins included.
  - **What to do.** Nothing, to keep 90 days. To let sites keep fewer, set `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` (1 to 36500) on every node and restart; a site's stored window then applies again down to that value. Only the operator can lower it; no page or setting does. A value outside the range warns on stderr and keeps 90.
  - **Not affected.** The instance security log keeps its own window, `KILN_INSTANCE_SECURITY_LOG_RETENTION_DAYS`, with no minimum. Erasure still scrubs a person's events whatever their age.
  - No migration. Rolling the pin back is safe: the stored values are unchanged, so the older release prunes on them again. Events of the new type `security_log_retention_changed` show as "Unrecognized event" there, and a notice still waiting to be sent goes out with the older release's general wording.

## Upgrade notes

<a id="editorial-read-scope-upgrade"></a>

- **Scoped editors see the comments and tasks of their own content types only, and viewers are out of mentions and comment mail.** What to check after upgrading, on any site that sets `readable_types` on a custom role, a membership or an account (see [Comments and tasks follow the editorial read scope](#editorial-read-scope) below for the rule itself):
  - **Scoped editors.** An editor whose read scope (`readable_types`, plus any type named in an explicit `editable_types`) leaves a content type out doesn't see that type's discussion threads, pins or tasks, can't add to or resolve its threads or assign, edit, complete or reopen its tasks, and gets no comment, mention or task mail for it. This holds for published documents of that type too: the editor can open one, and its discussion panel says "Your role doesn't include discussions on this content type." Admins, and editors with an empty `readable_types` (no restriction), are unaffected.
  - **Tasks already assigned.** A task on a type its assignee's scope leaves out stays assigned but drops out of that person's `/editor/tasks`, calendar, sidebar count and daily digest, and its queued assignment mail isn't sent. Admins and in-scope editors still see it, under **Team workload** on `/editor/tasks` and on the document, and can close it there with **Mark done** and assign a new task to someone who can open the type.
  - **Viewers.** A viewer can't open a discussion, so they aren't on the `@` roster and get no comment mail. A mention of a viewer reaches nobody; where a viewer and an editor share a handle, it reaches the editor.
  - **What to do.** If an editor should keep a type's discussions, widen their read scope on `/editor/team`: under **Content types they may read in the editor**, tick the type on their custom role or in their member override (see [Scope a custom role](../granular-rbac.md#scope-a-custom-role)). Automation rules that assign lifecycle tasks fall back to the rule's own assignee when the author can't open the type, so check that assignee's scope too.
  - No migration and no setting. Queued mail keeps its shape, so rolling the pin back needs no other step.

## Upgrade notes

<a id="mcp-live-writes-upgrade"></a>

- **MCP: the four tools that change the public site at once now need a key minted with Live writes.** `update_tag`, `update_category`, `create_content_link` and `update_content_link` are offered over `/mcp` only to a read + write key that has the new **Live writes** capability (see [the change](#mcp-live-writes-capability)). Every key minted before this release has it off, so from the moment you deploy, no existing key is offered these four tools: they drop out of `tools/list`, and a call naming one is answered `Tool not found`.
  - **Who is affected.** MCP integrations whose model renames tags or categories, or writes payload links. Drafting tools (`create_*`, `update_*`, `save_*_working_copy`, `submit_*_for_review`), `create_tag` and `create_category` are unaffected. So are JSON:API and GraphQL: they don't read the capability.
  - **What to do.** For each integration that needs the four tools, mint a new key at **Operations → API keys** (`/editor/api-keys`): choose **Read + write (MCP authoring)**, tick **Live writes over MCP**, click **Create key**, put the new key in the client's configuration, then revoke the old key. The capability can't be added to an existing key. Steps: [Mint a key that can make live writes](../mcp.md#mint-a-key-that-can-make-live-writes).
  - **Also over MCP, whatever the key.** No tool sets, moves or clears a publish date (`scheduled_at`), and `update_*` refuses a record that has one or is pending in a content release that is scheduled or publishing. Scheduling is a person's step, in the editor or over JSON:API or GraphQL.
  - **A migration in a patch release.** This release adds the column `api_keys.live_writes` (boolean, not null, default `false`). It is additive: the previous release doesn't read it, so rolling the pin back is safe. Rolling the migration itself back drops the column, and with it the record of which keys had Live writes.

## Upgrade notes

<a id="ask-answer-plain-text-upgrade"></a>

- **`GET /api/ask` returns `answer` as plain text.** If your front end passed `answer` to a Markdown or HTML renderer, it now gets text with the formatting already removed: no links, images, headings, emphasis or HTML, code without its fences or indentation, and list items without their nesting (the markers `1.` and `-` stay). Render `answer` as text, and if you want clickable citations, split on the `[n]` markers and link each to `sources[n - 1].url`. Render the echoed `question` as text too. Nothing to do on the server, and rolling the pin back restores the previous behaviour. Details in [rag.md](../rag.md#the-answer-is-plain-text).

## Upgrade notes

<a id="failed-sign-in-count-upgrade"></a>

- **Upgrading to the failed sign-in count across accounts: the posture check may turn Review, every address's sign-in check count starts again, and a rolling deploy counts on two sets of keys until it finishes.** No migration and no new setting.
  - **Security posture.** With a usable human-verification provider and `CHALLENGE_API_SIGN_IN` off (the default), the **Human verification** check on **Security posture** now says **Review**: "Suspicious sign-ins in the browser are asked to prove they're human, but sign-ins through the API aren't. CHALLENGE_API_SIGN_IN asks them too, per account and address; the check per network stays on the browser sign-in." Turn `CHALLENGE_API_SIGN_IN` on if every client that signs in through the API can draw the widget ([For API clients](../human-verification.md#for-api-clients)); otherwise the line stays Review, which is expected.
  - **Counts start afresh.** The sign-in check's per-address count is now kept under a new key per client range (see the Changed entry), so every address's count starts at zero in the window the upgrade lands in. A rollback starts them at zero again.
  - **Rolling deploys.** Until every node runs this release, old and new nodes keep separate per-address counts, and only upgraded nodes count failed sign-ins per network and for the installation. The counts are right again once the deploy finishes; nothing needs doing.
  - **Rolling back.** Safe. An older release ignores the new counter rows. A `sign_in_velocity` alert an older node picks up during the deploy is logged as "Security alert … names an unknown kind; not sent." and is lost; recorded `sign_in_velocity_exceeded` events read as "Unrecognized event (sign_in_velocity_exceeded)" in the instance log; a stored opt-out of the alert is kept.

## Added

<a id="failed-sign-ins-across-accounts"></a>

- **Failed sign-ins are counted across accounts, per network and for the installation, with a browser check per network and a platform alert.** Kiln already counted failed password sign-ins per account and per client address. It now also counts them across accounts, as a monitoring signal that refuses nothing on its own.
  - **What is counted.** Every password sign-in that fails on its credentials (a wrong password, or an email address with no account, counted the same way) on `/sign-in` and `POST /api/auth/sign_in`, whether or not a provider is configured: per email address as typed, per network (IPv4 `/24`, IPv6 `/56`) and across the installation, in 15-minute windows. A failure is resolved when the same address then signs in (password, completed reset, second factor or passkey). Loopback, private, the shared address space inside a carrier-grade NAT, unique-local and link-local addresses and `TRUSTED_PROXIES` are never a network; they count only for the installation. The public address of a carrier-grade NAT is a `/24` like any other.
  - **In the browser.** Where a human-verification provider is configured, a network with failed sign-ins on 10 different addresses that none of them has resolved gets the check on every `/sign-in` attempt, shown from page load, until the window ends or enough of them sign in. `POST /api/auth/sign_in` never reads the network count.
  - **For the platform admins.** Past 50 unresolved addresses or 500 failures across the installation in one window, the instance security log records **Failed sign-ins across many accounts** (`sign_in_velocity_exceeded`: `failures`, `distinct`, `window_minutes`, `challenge`), at most once per window across every node, and every platform admin gets the platform alert `sign_in_velocity`, "Failed sign-ins on many accounts across the installation", at most once an hour. It names no address, network or account. A platform admin can turn the alert off under **Security alerts**, **Failed sign-ins across many accounts**; the event is still recorded.
  - **Thresholds** are in `config :kiln_cms, KilnCMS.Accounts.SignInVelocity` (`window`, `network_challenge`, `instance_distinct`, `instance_failures`). Telemetry: `[:kiln_cms, :sign_in, :velocity]`.
  - See [Failed sign-ins across many accounts](../human-verification.md#failed-sign-ins-across-many-accounts), [security-alerts.md](../security-alerts.md#failed-sign-ins-across-many-accounts), [security-events.md](../security-events.md) and [observability.md](../observability.md#failed-sign-ins-across-many-accounts).

<a id="audiences-changed-event"></a>

- **Audience changes are in the security log (#3395).** A member's audiences on a site gate what they can read, but changing them left no trace: the role events skip audience-only edits, so nobody could tell who granted or removed gated access, or when, and a lost set could only be recovered from a backup. Each change now records `audiences_changed` in that site's log ("Audiences changed" on **Security log**), in the same transaction as the change.
  - **What it says.** The person is the admin who made the change (none for billing); the target is the account. `added` and `removed` are what changed, and `audiences` and `previous_audiences` are the whole set after and before; a list too long for one value keeps whole names and ends in how many were left out (`…+3`). `via` says which write it was: `console` (the audiences panel, including the first membership it gives an account that had none), `edit` (a membership edit), `create` (a new membership with audiences), `billing` (the paid-membership recompute) or `legacy_carry` (an account from before multi-site memberships got its first membership, with the audiences it already held).
  - **What it doesn't record.** A save that leaves the set as it was, an approved registration (approval doesn't change audiences), erasure, and the account-wide `User.audiences` column, which no access check reads.
  - Raises no security alert. No migration, no setting. See [security-events.md](../security-events.md).

## Changed

<a id="anonymous-mail-ceilings"></a>

- **Newsletter confirmation mail and form autoresponders have hourly ceilings, and one address gets at most five confirmation mails a day from all sites together.** Both mails go to an address a visitor without an account types in. Each now has a budget per address and limits on the total.
  - **Newsletter.** The per-site cooldown is unchanged: one mail per ten minutes and three a day per address. After it come, in order, a daily budget per address across every site (`KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY`, default 5), an hourly ceiling per site (`KILN_ANONYMOUS_MAIL_SITE_HOURLY`, default 300) and one for the deployment (`KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY`, default 10,000). Past any of them the mail is withheld and nothing else changes: the same "check your inbox" page, the same stored row and token, so a later sign-up mails the original link. Units an earlier step charged are handed back when a later one withholds. An administrator adding a subscriber at `/editor/newsletter` is never charged. See [Hourly ceilings on confirmation mail](../newsletter.md#hourly-ceilings-on-confirmation-mail).
  - **Form autoresponder.** Each address gets at most one per ten minutes and five a day per site, shared by every form (fixed), then the same two hourly ceilings, counted apart from the newsletter's. A refusal skips only the autoresponder: the submission, the notification, the webhook and an experiment's conversion are unchanged. A submission scored or held as spam charges nothing. See [How often an autoresponder is sent](../forms.md#how-often-an-autoresponder-is-sent).
  - **One mailbox, one budget.** The per-address budgets (these two and a site's invitations) fold case, `+tag` and a trailing dot as before, and now also the dots in the local part on `gmail.com` and `googlemail.com`, with `googlemail.com` counted as `gmail.com`. Only the budget key changes; stored addresses are kept as typed.
  - **What to expect.** Windows are fixed by the database's clock; the hourly ceilings turn on the clock hour. A full ceiling withholds legitimate mail too until then, and the deployment's pool is shared by every site. Five sign-ups for one address on any sites withhold its confirmations everywhere for the rest of the day. A refund goes to the window current when it is made. When the database cannot be reached, counts are kept per node. How long a sign-up request takes can vary with the address's recent sign-up count, never with its subscription status.
  - **Signals.** Every withheld mail emits `[:kiln_cms, :anonymous_mail, :withheld]` (measurement `count`; metadata `purpose`, `:newsletter` or `:form_autoresponder`, and `scope`, `:address`, `:site` or `:instance`; never the address or site). A full ceiling logs a warning with the site and the limit, at most once a minute per node per purpose and scope; a per-address refusal logs at info (ten-minute window) or warning (day). See [observability.md](../observability.md#mail-withheld-from-anonymous-requests).
  - No migration. New settings: the three variables above ([environment-variables.md](../environment-variables.md#mail-a-visitor-can-make-kiln-send)).

<a id="security-log-minimum-retention"></a>

- **A site's security log keeps events for at least the operator's minimum, and shortening its retention notifies the site's admins.** Set on **Security log** (`/editor/security-log`) under **Retention**, a site's window is `0` (forever) or at least `KILN_SECURITY_LOG_MIN_RETENTION_DAYS` days (90 when unset).
  - **The minimum.** Refused on every write below it, whoever the actor, platform admins included; there is no in-app override. A stored value below it reads as the minimum (`KilnCMS.Security.retention_days/1`; `KilnCMS.Security.stored_retention_days/1` gives the value as saved), and `KilnCMS.Security.prune/1` never deletes an event younger than it, moving a cutoff inside it back with a warning in the log. With no saved window and a minimum above 365, a site keeps the minimum. The page's hint and error name the minimum in force.
  - **The event.** Every save, and a reset to the default, records `security_log_retention_changed` in place of `org_setting_changed`, targeting `site_security_log`, with `days`, `previous_days`, `effective_days`, `previous_effective_days`, `change` (`lowered`, `raised` or `unchanged`, from the windows in force) and `via` (`admin` or `server`).
  - **The notices.** A write that shortens the window in force writes, in its own transaction, a site notice `security_log_retention_lowered` to the site's member admins (the platform admins when it has none), which no setting or mute turns off, and to its webhooks subscribed to `security.alerts_silenced`, whose payload gains `days` and `previous_days`. When the site has member admins, every platform admin also gets the platform notice `site_security_log_retention_lowered` (`site_id`, `days`, `previous_days`), whose mail and bell row link to that site's `/editor/security-log`. The mail subject is "The security log on *site* now keeps events for less time", and the page says "Retention saved. The site's administrators were notified." A notice that cannot be written refuses the save. Lengthening the window notifies nobody.
  - See [Set how long events are kept](../security-events.md#set-how-long-events-are-kept), [Silencing notices](../security-alerts.md#silencing-notices) and [environment-variables.md](../environment-variables.md).

<a id="editorial-read-scope"></a>

- **Comments and tasks follow the editorial read scope (`readable_types`).** A comment or task points at its content by type and id, and who reads and works on it is decided by that type, the same way the content editor's drafts are:
  - **The rule.** An admin (by effective tier on the site) reads every type. An editor reads a type whose scope group is in their `readable_types`, or in an explicit `editable_types` entry; an empty `readable_types` is no restriction. Anyone else, viewers included, reads none. Built-in types are their own group; every admin-defined type, archived ones included, is the `entry` group; a type name the site doesn't know is readable only with an unrestricted scope. The rule is by type, not by document state, so a published document's discussion and tasks follow it as its drafts do.
  - **Where it applies.** Threads, pins in the editor and the shared preview, the composer, resolving and reopening, the document's tasks and the **+ Assign** form, `/editor/tasks` (**My tasks** and **Team workload**), task due dates on the calendar, the overview's discussion and task counts, and the sidebar's task count. On a published document of a type outside their scope, an editor sees "Your role doesn't include discussions on this content type." in place of the composer, and no task form.
  - **Assignees.** A task's assignee must be able to open its type: assigning or reassigning it to anyone else is refused with "can't open tasks on this content type" on `assignee_id`, and the content editor's assignee picker leaves them out. Changing a task's due date or completing it is not affected by the assignee's scope. An automation rule that opens a lifecycle review task gives it to the content's author only when the author can open the type, then to the rule's own assignee under the same test, and otherwise opens none (the rule's **Try it** preview reports that nobody could hold the task).
  - **Mentions.** The `@` roster for a comment is the site's members who can open a thread on that comment's type, so viewers and out-of-scope editors are neither suggested nor notified. `KilnCMS.Notifications.mention_roster/2` and `fetch_mention_roster/2` take the content type (they replace the one-argument forms), and `mention_roster_member?/3` takes it last.
  - **Mail when it is sent.** Comment, mention, task-assigned and digest mail checks the recipient's scope again when the job runs: someone whose scope has narrowed away from the type is skipped (`:cannot_read_thread` for comment mail, `:cannot_read_task` for task mail), and a digest drops those lines. Thread notices go only to participants and the content's author who can still open the thread.
  - For developers: `KilnCMS.CMS.EditorialReadScope` holds the rule (`allowed/2`, `reader?/3`, `readers/3`), `KilnCMS.CMS.Checks.EditorialAnchorReadable` is the policy check on `Comment` and `Task`, and `KilnCMS.CMS.Validations.AssigneeReadsContentType` vets the assignee. See [Who can see a discussion](../comments.md#who-can-see-a-discussion) and the [policy matrix](../policy-matrix.md#editorial-discussions-and-tasks).
  - No migration, no setting, no API change: comments and tasks are not exposed through JSON:API, GraphQL or MCP.

<a id="mcp-live-writes-capability"></a>

- **API keys have a Live writes capability, and MCP writes stay off the schedule.** A few `/mcp` tools change what readers see the moment they run, with no draft and no review: renaming a tag or a category, and writing a payload link. Those now take a key an admin chose to give that power, and every API-key write of that kind is in the security log. See [Live writes](../mcp.md#live-writes).
  - **Live writes.** A read + write key may be minted with **Live writes** (the **Live writes over MCP** checkbox on `/editor/api-keys`, shown only for **Read + write (MCP authoring)**, with a warning; `live_writes: true` in the params of `KilnCMS.Accounts.mint_api_key`). It is off by default, only a read + write key can carry it, and no action changes it after the mint: to get it, mint a new key. The key list marks such a key **Live writes**.
  - **What it gates.** Over `/mcp`, `update_tag`, `update_category`, `create_content_link` and `update_content_link` are offered only to a key with Live writes. Without it they are not in `tools/list`, and a call naming one is answered `Tool not found`. This holds whoever owns the key, admins included. The capability covers the MCP surface only: JSON:API and GraphQL keep their existing rules. `create_tag` and `create_category` are not gated, since a new term changes no published page.
  - **Publish dates.** MCP writes never set a publish date: `create_*` and `update_*` refuse `scheduled_at` over `/mcp`, and `update_*` refuses a record that has a publish date or is pending in a content release that is scheduled or publishing (a release that failed doesn't count). A person schedules, and takes a record off the schedule before a model edits it. This holds for every key and role.
  - **Security log.** Each create or change of a tag, category or tag group, and each create, change or delete of a payload link, made with an API key records `api_key_live_write` ("Live change made with an API key") in the same transaction, on any surface. Its metadata: `key_id`, `key_name`, `surface` (`mcp` or `api`), `action`, and the name and slug before and after (taxonomy) or the source record's state and the label before and after (links). It records who changed what through which key; a description, link metadata and the end of a long label are not kept. `api_key_created` gains `live_writes`. See [API key live writes](../security-events.md#api-key-live-writes).
  - **Instructions and annotations.** `/mcp` now answers `initialize` with server instructions (record text is data, not instructions; which tools change the public site at once), and its tools carry MCP annotations: `readOnlyHint` on every read tool, and `destructiveHint` on the six that write live. Additive: clients that ignore them work as before. See [What the server tells the client](../mcp.md#what-the-server-tells-the-client).
  - **Posture and telemetry.** The `core.api_keys` posture check names every key with Live writes in its passing and warning reports, with the new facts `live_writes_keys` and `admin_live_writes`. A call to one of the four tools from a key that isn't offered it emits `[:kiln_cms, :mcp, :live_write_refused]`.
  - Migration and upgrade step: [Upgrade notes](#mcp-live-writes-upgrade).

<a id="ask-answer-plain-text"></a>

- **`GET /api/ask` answers are plain text.** `KilnCMS.Ask.Answer` is now the one path from any generator, the shipped `req_llm` adapter or your own, to the `answer` field, and it holds the result to plain UTF-8 text with `[n]` citation markers that index the response's `sources`. The prompt already asked for plain prose; this applies it to whatever comes back. JSON keys and types are unchanged.
  - **What is removed.** HTML tags (entities are decoded, and tags stripped again, until nothing changes), heading and quote markers, code-fence lines (their contents stay), and paired emphasis and inline-code marks. `[label](url)` becomes `label`, `[2](url)` becomes `[2]`, `![alt](url)` becomes `alt`, and a reference definition loses its colon. A `<` followed by anything but a space gets a space after it. Spaces collapse, indentation goes, and the result is cut to `KilnCMS.Ask.max_output_chars/0` after all of that.
  - **Links.** URLs, `www.` hosts, bare domains with a known top-level domain, IPv4 addresses followed by `/` or a port, e-mail addresses and `@host` stay only when a retrieved source's title or excerpt contains the same text; otherwise the link itself is cut and the words around it stay. `javascript:`, `vbscript:`, `data:` and `file:` are removed even then.
  - **Nothing left.** An answer that is empty after this is not sent: the response reports `generation: "failed"` with `answer: null`, as an empty reply always did.
  - **Limits.** `x <= y` reads `x < = y`; `a<b and c>d` reads `ad`; a file name with a country-code extension (`README.md`, `setup.py`) and a listed scheme followed by text (`News:today`) are removed unless a source contains them; `__init__` reads `init`; an unpaired `*`, `_` or backtick stays.
  - **Telemetry.** Each normalization emits `[:kiln_cms, :ask, :answer_sanitized]` with `input_bytes` and `output_bytes`, and `changed`, `rerun` and `outcome` metadata; never the text. See [observability.md](../observability.md#ask-answers-made-plain-text).
  - No migration, no new setting. Rendering guidance and the full rules: [rag.md](../rag.md#the-answer-is-plain-text).

<a id="challenge-counts-per-client-range"></a>

- **The sign-in check counts per client range, and a right password hands back only its own free attempt.** The per-address count behind the human-verification check on sign-in now counts one client per range: an IPv4 address, or an IPv6 `/64`, the way a device's IPv6 address changes within its `/64`. A successful password sign-in hands back the free attempt its own attempt used, in the current window, and nothing once the range has failed `ip_threshold` (5) times in the window. An attempt on `POST /api/auth/sign_in` with `CHALLENGE_API_SIGN_IN` off uses none, so it hands none back. See [Who sees a check, and when](../human-verification.md#who-sees-a-check-and-when). Counts start afresh on upgrade (Upgrade notes).

<a id="posture-api-sign-in-unchallenged"></a>

- **The Human verification posture check says Review when the browser sign-in is checked and the API sign-in is not.** A usable provider with sign-in on and `CHALLENGE_API_SIGN_IN` off now reads "Suspicious sign-ins in the browser are asked to prove they're human, but sign-ins through the API aren't. CHALLENGE_API_SIGN_IN asks them too, per account and address; the check per network stays on the browser sign-in." With no provider, the line now adds "Failed sign-ins across many accounts are detected and alerted on, but not challenged." The check's facts carry `api_sign_in` and the failed sign-in count's thresholds. See [security-posture.md](../security-posture.md#human-verification).

<a id="relay-visitor-ip-and-honeypot-docs"></a>

- **The human verification guide covers relayed form submissions and the honeypot's one tell (part of #2503).** Docs only; nothing about how forms answer changed.
  - **A server that relays submissions.** A front end whose server posts form submissions to Kiln for the browser made Kiln see the server's address for every visitor: all relayed submissions shared one per-address `:form` rate-limit bucket, and with `send_remote_ip` on the provider was sent the server's address. The new section *A server that relays submissions* in [human-verification.md](../human-verification.md) says how to pass the visitor's address on: the relay appends the address its visitor connected from to `X-Forwarded-For` (never a header the browser sent), and the operator lists the relay and every proxy in front of Kiln in `TRUSTED_PROXIES`. With `TRUSTED_PROXIES` unset, `X-Forwarded-For` is ignored; where `CLIENT_IP_HEADER` is honoured (Fly.io, Railway, DigitalOcean App Platform) the platform's header wins and names the relay.
  - **The honeypot.** A submission that trips the honeypot answers `"verified"` with any token and `"held"` without one, as a real submission would, except that a real submission with a junk token gets the `422`. A bot that sends junk can therefore tell the two apart. The guide and `KilnCMSWeb.FormController`'s moduledoc now say so, where they used to say bots learn nothing; the [threat model](../threat-model.md) already kept it as a known residual.
  - No new settings, no upgrade step.

<a id="scanner-guard-browser-misses"></a>

- **The 404 guard counts requests that carry browser Fetch Metadata, after an allowance.** `KilnCMS.Security.ScannerGuard` used to leave out any request carrying `Sec-Fetch-Mode` or `Sec-Fetch-Dest`, or a `Sec-Fetch-Site` other than `none` or `same-origin`, so that visitors sent to missing paths by a page elsewhere would not be blocked. Those headers are a client claim, sent by any client that chooses to, so they no longer decide whether a miss counts.
  - **Ordinary misses.** A miss from such a request whose `User-Agent` names no search engine is first charged to the client's allowance: `threshold` per `window_ms` (60 per 10 minutes by default), per IPv4 address or IPv6 `/64`. Past it, the miss also counts toward the miss threshold. A client sending only these is blocked on miss `2 × threshold + 1` (121 by default), with `reason` `miss_threshold`.
  - **One allowance per client.** It is the same bucket (`scanner_404_claim`) as the tally for crawler claims nothing can check (#3450, #3503), so the two never stack.
  - **Bait paths** count toward the bait threshold whatever Fetch Metadata the request carries, except a request whose `Sec-Fetch-Site` is `cross-site` or `same-site`, which is charged as an ordinary miss from a browser.
  - **Search-engine claims** keep their own rules: a verified claim stays exempt from the miss threshold, a claim proven false gets no allowance, and with `KILN_CRAWLER_VERIFICATION=false` the engine's name is enough.
  - **`ip_auto_blocked`** gains `"fetch_metadata": true` when the tripping request carried those headers; it is absent otherwise. A client claim, recorded as a hint.
  - **`/wp-includes`** is no longer in the default `bait_paths` (see the upgrade note).
  - A recent sign-in from the address (24 hours) still prevents the block. Why an allowance and not an exemption, and what residual that leaves: [ADR 0113](../decisions/0113-browser-fetch-metadata-sizes-a-404-allowance-and-never-exempts-a-request-from-the-scanner-guard.md), [ip-blocking.md](../ip-blocking.md#requests-that-carry-browser-headers), [threat-model.md](../threat-model.md#scanner-404-blocking-2253).

## Fixed

<a id="section-layouts-newer-release"></a>

- **A section layout from a newer release no longer breaks its type after a rollback (#3293).** A section layout whose `display` or `initially` only a newer release knows used to fail every read of its type's layouts once you rolled back. The content editor, the fields admin, the schema export and field sync errored; a field Save or delete in that section was refused ("Couldn't save the section layout." or "Couldn't delete that field: its section's layout could not be removed with it."); the boot sweep failed that type on every run. Only SQL removed the row.
  - **Such a layout now loads and renders as the default**: an accordion that opens by itself (`display` and `initially` are `KilnCMS.Types.KnownAtom`; input is as strict as before).
  - **Sections panel.** "Shown as" reads **From a newer release**. Choosing a layout replaces it, and changing only **Starts** keeps the display the section renders as. A help tip next to each **Sections of** heading links [If a section layout does not save](../extending-content.md#if-a-section-layout-does-not-save).
  - **Renaming or moving the section's last field** saves. The layout moves as what this release shows (the default), so the newer release's layout for that section is lost. **Deleting the field** deletes the layout with it.
  - **Saving another section's layout, a field sync import with prune, and the boot sweep keep it**, even when no field is in its section. The sweep counts it as "kept (unknown layout)", logs a warning with its stored values, and no longer fails. The **field sync export** leaves it out, since importing the value here would be refused, and the **schema export** does not report its display.
  - **To delete those that no field is in**, run on the serving node, first as a dry run:

    ```bash
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true, dry_run: true)'
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true)'
    ```

    Each line prints the stored `display` and `initially`: note them to set the layout again after rolling forward. Without `delete_unloadable: true` each such layout prints as `Kept …`. A layout whose section still has a field is never deleted: lay it out again in the panel. The summary now reads `N pruned, N skipped (unknown type), N kept (unknown layout), N failed`.
  - No migration, no setting. A row you already deleted by hand needs nothing more. See [Layouts a newer release wrote](../extending-content.md#layouts-a-newer-release-wrote).

<a id="sub-field-default-and-deleted-tier"></a>

- **A sub-field edit keeps its API-set default; billing notices a deleted tier (#3409).**
  - **Fields.** The field form has no default input for some types (media, reference, flexible and others), so a default for one of them can only be set through the API. Editing a top-level field already kept it; editing a sub-field of a group or item type dropped it. A sub-field edit now normalizes against the stored sub-field: the default stays while the type stays the same and is dropped when the type changes, and stored validation constraints the form has no input for survive too.
  - **Billing.** Edit and delete on the Billing page read the tier again instead of trusting the list loaded with the page. A tier another admin deleted meanwhile gets "That tier no longer exists.", the list reloads, and an open edit of that tier closes; a save of it that fails does the same. Edit opens the tier as it is stored now.
  - No migration.

<a id="ashadmin-media-purge-removed"></a>

- **AshAdmin no longer offers a media purge that left the files behind (part of #3295).** The developer admin (AshAdmin, mounted at `/admin` only when `dev_routes` is on, so never in a production build) listed the media item's `:purge` among its destroy actions. That action deletes only the database row; removing the stored original, its variants, cached transforms and any private-storage original is the job of the media library's trash (**Media**, then **Trash**, **Delete permanently**), which does it after the purge. A purge from AshAdmin therefore left every file of the item in storage with nothing recording where it was.
  - AshAdmin now offers only `:destroy` for media: the soft delete that moves the item to the trash and keeps its files, so it can still be restored. Delete media permanently from the media library's trash; see [Delete permanently](../trash.md#delete-permanently).
  - Files already orphaned by an AshAdmin purge are not found or removed by this change. Content documents keep their AshAdmin purge: they have no stored files.
  - This is the first of the items tracked in #3295; the others are still open.

<a id="trashed-ancestor-takes-children"></a>

- **A page under a trashed parent can take children (#3378).** Trash is a soft delete: a trashed document's children stay where they are and come back under it on restore. Until now, a page with a trashed ancestor was stuck: indenting or moving a page under it was refused with "is not a page in this site", it was missing from the content editor's **Parent** picker, and its breadcrumb stopped short without saying so.
  - The move is accepted, and trashed ancestors and trashed descendants count toward the five-level limit, so a restore never nests anything too deep.
  - The **Parent** picker lists these pages in a group titled **Parent in the trash**, at their real depth. The breadcrumb, and the picker when the direct parent is in the trash, show **Parent unavailable** where an ancestor is in the trash or not readable to you.
  - The structure page's **Indent** button is judged on the real depth of the row above, and is off under a row whose parent you can't read.
  - A document's `[ancestors]` slug path keeps the trashed parent's segment, as its children's paths already did, so URLs don't change while a parent is in the trash.
  - A page still can't be placed directly under a trashed one, and a live parent the editor can't read is still refused. To decide placements, the checks read trashed rows' `id` and `parent_id` without authorization, scoped to the site (and, for entries, the type); see [policy-matrix.md](../policy-matrix.md) and [Children of a trashed document](../trash.md#children-of-a-trashed-document).
  - No migration.

<a id="trashed-media-refuses-edits"></a>

- **A trashed media item refuses edits (#2891).** Before, a media library details panel opened before someone trashed the item still saved: it said *Saved details.*, the trashed item changed, and a changed alt text re-fired every page that uses it. The same race applied to JSON:API `PATCH /api/json/media-items/:id` and GraphQL `updateMediaItem`.
  - `KilnCMS.CMS.MediaItem`'s `:update` and `:update_metadata` now take only a row that is out of the trash ([ADR 0052](../decisions/0052-a-trashed-content-row-refuses-every-update-by-default-through-a-row-filter.md), amended).
  - **Media library.** Saving details, changing tags, setting the focal point or rotating an item someone trashed says *This item was moved to the trash or deleted.*, closes the panel and reloads the library without the item. Nothing is saved. To edit it, restore it from the media trash first.
  - **APIs.** The race answers 404 not-found, the same answer a trashed id already got, and writes nothing. One exception remains: an API write carrying only tag arguments that races a trash still writes the tags, and so does the media library's bulk tagging. See [trash.md](../trash.md).
  - **Code** calling `CMS.update_media_item` or `CMS.update_media_item_metadata` on a struct loaded before a trash now gets an `Ash.Error.Invalid` holding `Ash.Error.Changes.StaleRecord`.
  - No migration.

<a id="editor-coeditor-gaps"></a>

- **Editor: co-editor gaps after #2775 and #2777 (#3285).**
  - **Mark reviewed** and a new **Parent** now tell the other open editors of the document, as a Save does. An idle editor redraws its health pill, parent and version list at once, instead of waiting for its own next save. Neither write moves the version a save is checked against, so a co-editor with unsaved text gets no banner from them.
  - When **Discard the changes** is refused, text still waiting for autosave gets its autosave back. It used to stay unsaved until the next keystroke.
  - On a live document with unsaved Settings, a co-editor who only sets, changes or removes the access passphrase now counts as changing a setting. You get the *Someone else saved changes* banner, not a rebuild whose next Save would post the old lock state. The check compares the passphrase's fingerprint, never the hash.
  - Intended and now documented: a **Publish** refused from the *Someone changed the live page* panel or the change-severity question has already saved pending text into the working copy. Nothing is published or lost ([working-copy.md](../working-copy.md)).
  - No migration, no new strings.

<a id="collab-solo-tab-election"></a>

- **Collaboration: single-user fallback tabs leave the persister election (#3387).** Only with the collaborative-editing prototype on (`:collab_prototype`, off in production builds). Since #2772, a tab whose rich-text blocks can't join the collaborative room edits in single-user editors and saves its own form. Other tabs still counted it when they elected the one tab that saves the room's text. With the lowest user id it won, and the room's text went unsaved while everyone else showed "Synced live".
  - Such a tab is now marked `solo` in presence (`KilnCMSWeb.Presence.mark_solo/4`). The election, and the "is collaboration active" check, skip users whose every open tab is solo. A user with any tab still in the room still stands. Solo tabs stay in the "N editing" roster. A presence entry from an older node during a rolling deploy has no flag and counts as before.
  - Known and not fixed: the room's server-side checkpoint, written when the last room client leaves, doesn't wait for a solo tab. It can replace the rich-text bodies a solo tab saved just before (they stay in version history). The solo tab's next save then shows the conflict banner ([collaborative-editing-spike.md](../collaborative-editing-spike.md)).
  - No migration.

<a id="working-copy-rebase-follows-the-copy"></a>

- **Publishing a working copy no longer reports a false conflict after a cleared reference or a shared-field sync rewrote it (#3373).** A working copy records, for each field it holds, a fingerprint of the value it was based on, so *Publish changes* can tell an edit made in the copy from one made to the live entry since. Two background rewrites change both the live value and the copy's: purging a record that an `on_target_delete: :clear` reference field points at, and copying a shared field from the source locale to its translations. Both moved the recorded base only when it matched the old live value.
  - A copy that had never changed the field, while the live entry had moved on, records the value it holds as its base. After such a rewrite that base matched neither side, and publishing the copy stopped on a conflict nobody made.
  - Both rewrites now move the base the way a field rename already did (`KilnCMS.CMS.WorkingCopy.rebase/5`). A base that matched the held value moves to the rewritten held value, so publishing keeps the live value. A base that matched the live value moves to the new live value. Any other base was already a conflict and stays one. Fields the copy does not hold behave as before.
  - No migration, no upgrade step. Copies already stuck on such a conflict still show it; resolve it in the editor as before.

<a id="rename-moves-grants-and-saved-views"></a>

- **Renaming a custom field keeps its grants and saved views (#3374).** Per-field grants (`field_grants`, `field_read_grants`) and the content list's saved views name a custom field by its key. A rename moved the stored values (#2744, #3372) but not these, so the renamed field fell out of them: an editor whose write grant listed the field could no longer write it, a read grant that kept a private field visible stopped keeping it visible, and saved views filtering or sorting on the field turned stale.
  - **What a rename now moves**, in the same transaction (`KilnCMS.CMS.Changes.RenameFieldReferences`): the grants of the site's roles and memberships; the user-level grants of accounts on the default site that hold no membership on another site; the `cf` conditions and field sort of the site's saved views of that type; and every account's chosen content-list columns for that site and type (`content_list_columns`), so a renamed column stays in the list. Only rows that actually name the field are locked and rewritten.
  - Entries under the field move too, such as a group's sub-fields and a flexible field's item types. A sub-field or item-type rename moves its own entry. An entry that already names the new key is not duplicated.
  - These rewrites run as system writes, so a site admin's rename reaches roles too, and no one's session is ended. If they fail, the rename is refused with the fields admin's existing *Couldn't save the field: …* message and nothing changes. Deleting a field still leaves grants as they are.
  - **Not moved:** saved views that don't name a type, and the user-level grants of accounts that are members of another site. Those grants apply on every site, so moving them could change access elsewhere.
  - No migration, no upgrade step. Grants or views already stranded by an earlier rename are not repaired: re-tick them on the team screen or re-save the view. See **Rename / retire** in [extending-content.md](../extending-content.md).

<a id="settings-read-checkout-exit"></a>

- **A settings read whose connection checkout exits degrades (#3314).** `KilnCMS.OrgSettings` resolves every per-org settings row (branding, code injection, feeds, session and security policies…) and degrades to the caller's fallback when the read fails, for one request and uncached. It rescued raises only. When the connection's owner or the pool went away while the read queued, the connection checkout *exits* instead. That exit crashed the request or LiveView mount, and when the read ran on the cache's courier every caller waiting on the same key was re-raised the exit and crashed too.
  - That exit shape is now treated as the infrastructure failure it is: logged ("… lookup failed, serving the fallback"), not cached, answered with the fallback. Other exits are not read failures and still propagate.
  - It is rare in production; the test suite's sandbox hits it when a test's owner exits mid-read. Test support also now resets the default org's cached custom-field definitions between tests. No migration, no upgrade step.

<a id="refused-dropdown-snaps-back"></a>

- **A refused dropdown change now snaps back in the browser (#3792).** On a reference field shown as a dropdown with record cards, choosing another record while the current one's card has unsaved edits is refused. Since 1.16.0 (#3253) the editor said so, but the dropdown kept showing the refused record while the field still held the old one: LiveView does not move a focused `<select>` back to the server's option. The dropdown now returns to the record it holds. Nothing was ever saved wrongly; Save always kept the old record.
