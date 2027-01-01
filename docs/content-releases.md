# Content releases

A **release** is a named bundle of publishes and unpublishes that goes live as
one coordinated change
([#500](https://github.com/The-Verscienta/kiln_cms/issues/500)). A campaign that
touches a landing page, three posts, a menu fragment and a retired announcement
ships as a single unit at a single moment — or, if any one piece can't ship,
none of it does.

Before this, coordination meant lining up N identical `scheduled_at` timestamps
and hoping. This is the same idea Contentful calls Launch and Sanity calls
Releases.

> Not to be confused with [Releasing](releasing.md), which is about cutting a
> version of KilnCMS itself.

## Using it

**Releases** in the editor sidebar (`/editor/releases`) lists releases in three
groups: **Planned** (open, scheduled, publishing, failed), **Published**, and
**Closed** (rolled back, archived).

1. **Create a release** from the form at the top of the list — a name and
   optional notes.
2. **Add content to it**, from either end:
   - In the content list (`/editor`), tick the records you want and use **Add to
     release** — the bulk path, for assembling a campaign in one pass.
   - In the content editor's **Settings** tab, the **Release** panel queues the
     record you are editing, shows which release it is already in, and takes it
     back out again — the path for "this one piece belongs in Friday's launch",
     without leaving the editor.

   Either way you choose the release and whether it should **Publish** or
   **Unpublish** that record when the release goes live. You can flip that
   choice later from the release page — click the value in the **Change**
   column. It is an edit in place rather than a remove-and-re-add, which
   matters: removing frees the content's reservation, so between the two steps
   another release can legitimately claim the record and the re-add fails.
3. **Review it.** The release page lists everything in the bundle with its title
   resolved, and badges any item that couldn't ship as it stands (e.g. *"cannot
   be published from archived"*) or that would be a no-op (*"already in that
   state — will be skipped"*). Those verdicts are also **totalled next to the
   ship controls**, because one blocked item means the whole release fails —
   on a large release, a single red badge in a long list is not a warning
   anybody reliably sees.
   A draft the release puts up that already has a **Scheduled unpublish at**
   date shows it under its title, and the ship controls total them (*1 draft
   in this release has a scheduled unpublish date, shown in the item list.*).
   Shipping the release approves those dates too
   ([#2892](https://github.com/The-Verscienta/kiln_cms/issues/2892)).
4. **Preview it.** **Create preview link** mints a short-lived, shareable URL
   showing every document as the release would publish it, plus everything the
   release takes down. No editor account needed to open it — useful for
   sign-off with people outside the CMS. A shared block embedded with a
   fragment shows as the release leaves it: if the release also publishes or
   changes the shared document, the pages that embed it show its new body, and
   if the release takes it down they show nothing in its place
   ([#3289](https://github.com/The-Verscienta/kiln_cms/issues/3289)).
5. **Ship it.** Either set a **Go live at** datetime (a minute-resolution cron
   fires it, same cadence as per-item scheduling) or hit **Publish now**.

   You type **Go live at** in your browser's local time zone; Kiln stores it
   in UTC. Everywhere a release time is shown afterwards (the **Go-live**
   panel's **Scheduled**, **Published** and **Rolled back**, and the releases
   list's **Go-live** and **Published** columns) it is in UTC and says so:
   `2026-11-25 14:00 UTC`. Before 1.13 those times carried no zone, so a
   release scheduled for 09:00 in New York read as `14:00` (#2764).

   **Publish now is withheld** while any item is blocked, or while the release
   is empty — the go-live could only abort, and the page already knows it.
   **Scheduling only warns.** With a blocked item, pressing **Schedule** asks
   first (*1 item can't ship as it stands. Schedule anyway? Unless it is
   fixed first, the release will fail and nothing will go live.*); choose
   **Schedule anyway**, or **Cancel** and fix the item. The question comes with
   the button, not the date field, so picking a date never triggers it. The
   difference is deliberate: a readiness verdict
   is about *right now*, and the entire point of a go-live date is that the
   blocking record gets fixed before it arrives. Refusing to schedule would
   forbid the normal way of working; scheduling over a known blocker in silence
   is how you get a 09:00 launch that was never going to ship.
6. **Undo it.** A published release offers **Roll back**: every item it changed
   returns to the state it was in before. Kiln asks first; choose **Roll back**
   again. If the rollback can't go through, the release stays **Published** and
   its page says why ([Rollback](#rollback)).

### Who can do what

Composing a release is editor work; shipping one is admin work.

| Action | Editor | Admin |
| --- | --- | --- |
| Create and rename a release | ✅ | ✅ |
| Add / remove content | ✅ | ✅ |
| Reopen a failed release | ✅ | ✅ |
| Archive or delete a release that never shipped | ✅ | ✅ |
| Archive or delete a **scheduled** or **published** release | ❌ | ✅ |
| Schedule, **Publish now**, **Roll back** | ❌ | ✅ |

This mirrors Kiln's existing rule that publishing is an admin approval step: a
release must not become a way for an editor to publish content they otherwise
couldn't, or to take it down: unpublishing needs the same permission as
publishing (#2134), so an editor may queue an **Unpublish** item, and an admin
decides when it happens. The go-live worker necessarily runs unauthorized (it publishes across
types on behalf of the bundle), so the gate is at the release, and the admin who
scheduled or started it is recorded and used as the acting user for every item —
version history and the audit chain name a person, not "system".

Closing out follows the same logic. Archiving is one-way, so archiving a
published release permanently ends its group rollback, and archiving or deleting
a scheduled one silently cancels a launch somebody else planned. Both are admin
calls; an editor can still close out a release nobody has committed to.

Adding content to a release also respects the **granular-RBAC type scope**
(#332): an editor restricted to `post` cannot put a `page` in a release. That
matters more here than elsewhere, because the preview link below renders every
item's unpublished body to whoever holds it — so a release can only ever expose
what the editor who filled it was already allowed to see.

### How large a release can get

A release is capped at **500 items** by default. The console shows how many
slots are used, warns at 80%, and the add is refused once the cap is reached.

The cap exists because the single go-live transaction — the thing that makes the
whole feature's guarantee true — holds row locks on every item for its duration,
and the console recomputes readiness across every item on each render. Both
scale with item count. The default is deliberately generous (a site-wide
migration release is a real use); it is there to stop unbounded *accidental*
growth from a bulk "select all", not to impose an editorial style.

### How long a release may run

`transaction_timeout_ms` (two minutes by default) is a **wall-clock budget**,
checked between items. A go-live that runs out of it rolls back like any other
failure — nothing ships, and the release lands in **Failed** naming the item it
stopped at, with a reason telling you to split the release or raise the budget.

Between items is the only safe place to stop. One item is a publish plus its
version, audit-chain and webhook writes; interrupting it halfway would produce
exactly the inconsistency the transaction exists to prevent. So the budget
bounds how long the release may keep *starting* work, and the true worst case is
one item's overrun past it.

Worth stating plainly, because the name invites the wrong assumption: this bound
is Kiln's, not Postgres's. The `:timeout` option on `Repo.transaction/2` reaches
only the `BEGIN`, `COMMIT` and `ROLLBACK` statements —
`DBConnection` invokes the callback as a bare `fun.(conn)`
with no timer, and queries inside carry the repo's own default rather than
inheriting it. Relying on that option alone, as this page previously described,
would have let a release hold row locks on every one of its items indefinitely.

Both bounds are configurable:

```elixir
config :kiln_cms, KilnCMS.CMS.Releases,
  max_items: 500,
  transaction_timeout_ms: 120_000
```

The cap is exact, even for two editors adding at once or a bulk **Add to
release** running beside a single add
([#3073](https://github.com/The-Verscienta/kiln_cms/issues/3073)). Each add
locks the release row `FOR UPDATE` inside its own transaction and counts the
release's items under that lock, so adds to one release take turns and each
sees every earlier add committed. The add that would go over is refused with
*release is full (500 items); ship or split it*. Adds to different releases
don't wait on each other. (Before this, two adds at one below the cap could
both pass and leave the release one over.)

### Add a selection to a release that may fill up

A bulk add stops at the cap and says so, apart from records refused for
another reason
([#3299](https://github.com/The-Verscienta/kiln_cms/issues/3299)). You need
the editor or admin role.

1. In the content list (`/editor`), tick the records you want. The list's
   header shows *N selected* and the bulk actions beside it.
2. Click **Add to release**. It appears once a release you can still change
   exists: one that is open, scheduled or failed. A form opens under the
   header.
3. Pick the release under **Release** and what it should do under **On
   go-live** (**Publish** or **Unpublish**), then click **Add N item(s)**.
4. Read the message at the top of the page:
   - *Added 12 item(s) to the release*: every record went in.
   - *Added 10 item(s); 2 skipped — already in another open release, or not
     addable*: the release had room, but two records were refused, usually
     because another open release already holds them, or because they are
     outside your content-type scope.
   - *Added 2 item(s). Release is full: 2 not added.*: the release reached
     its cap. The first refusal for a full release ends the run: that record
     and every record not tried yet count as not added. When other records were refused
     before that, the message goes on with *N skipped — already in another
     open release, or not addable*.

When the release is full, ship it, add the rest to another release, or remove
items it doesn't need on the release page and add the rest again. Records that
were not added are not reserved, so another release can take them. The
[cap](#how-large-a-release-can-get) is set per install.

The content editor's **Release** panel adds one record at a time; a full
release refuses it with *Couldn't add it to that release: release is full (500
items); ship or split it*.

Code that calls `KilnCMS.CMS.add_release_item/2` (an overlay or a plugin) can
tell a full release apart by its error struct: the refusal is a
`KilnCMS.CMS.Errors.ReleaseFull` (class `:invalid`, with the cap in its `cap`
field) inside the usual `Ash.Error.Invalid`. The other refusals stay
`Ash.Error.Changes.InvalidChanges` errors on `:release_id`; before 1.15.0 a
full release was one of those too. This is the match the content list uses:

```elixir
case KilnCMS.CMS.add_release_item(attrs, actor: actor, tenant: org) do
  {:ok, _item} ->
    :added

  {:error, %Ash.Error.Invalid{errors: errors}} ->
    if Enum.any?(errors, &match?(%KilnCMS.CMS.Errors.ReleaseFull{}, &1)),
      do: :full,
      else: :skipped

  {:error, _error} ->
    :skipped
end
```

### One record, one open release

A given piece of content can sit in **at most one** release that hasn't shipped.
Adding it to a second one is refused. This is enforced by a partial unique index
in Postgres, not by an application check, because two editors adding the same
page to two different releases at the same moment is precisely the race a
check-then-insert loses.

Removing the item, or archiving the release, frees the record again.

### Free content held by a release that already went live

Before 1.11.0, an item added just as its release started going live could be
left `pending` on the published release
([#2740](https://github.com/The-Verscienta/kiln_cms/issues/2740)). Such an
item never ships, and it keeps its record out of every other release: adding
the record elsewhere is refused, and the release page offers no way to remove
it, because a published release takes no more edits. Archiving the release
would free it, but also ends its group rollback.

You don't need to do anything about it. About ten minutes after each start, a
job (`KilnCMS.CMS.StrandedReleaseItemSweep`) cancels every `pending` item on a
**Published**, **Rolled back** or **Archived** release, on every site
([#3072](https://github.com/The-Verscienta/kiln_cms/issues/3072)). The boot
job runs at most once a day however often the node restarts, and a second
run, by hand or otherwise, finds nothing to cancel. **Failed** releases
are left alone: reopening one retries its pending items. So are releases a
go-live or rollback is working on right now; the next run takes anything they
leave behind. Each cancelled item is logged at info, with its site, release
and that release's state, the record's type and id, and its action:

```text
stranded release item sweep cancelled item 9b2e… (publish page 4f1c…) of published release 7a0d… in org 0c5f…: it never shipped with that release; add the record to a release again if it should still go live
```

The record itself is unchanged. If it should still go live, add it to a
release again. No webhook, audit entry or notification announces the cancel;
the log line is the only record of it.

To run it now, for example after a rolling deploy from 1.10.x or earlier that
took longer than ten minutes, or after restoring a backup taken before 1.11.0,
you need shell access to the running release:

1. List what it would cancel:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.cancel_stranded_release_items(dry_run: true)'
   ```

   You see one line per item, then a summary:

   ```text
   Would cancel item 9b2e… (publish page 4f1c…) of published release 7a0d… in org 0c5f…
   Stranded release items: would cancel 1, 0 failed
   ```

   Add `org_id: "<uuid>"` to look at one site only.
2. Cancel them:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.cancel_stranded_release_items()'
   ```

   The lines now start with `Cancelled item`, and the summary reads
   `Stranded release items: 1 cancelled, 0 failed`. The record can now join
   another release.

What can go wrong:

- **`org_id is not a UUID: "acme"`.** The `org_id:` you passed is not a site
  id. Nothing was read or cancelled.
- **This needs the running application (its job queue, media fetching and
  caches), and this node has not started it.** You used `bin/kiln_cms eval`.
  Run the same call with `bin/kiln_cms rpc` against the running node.
- **A summary with `1 failed`.** A release's items could not be read, or one
  of them could not be cancelled. The log has a warning naming the release
  and site (`stranded release item sweep could not cancel the items of
  release ...`). What was cancelled before the failure stays cancelled, and
  the other releases are still swept. The boot job retries a failed run up to
  three times.

To turn the boot job off, set `config :kiln_cms,
:stranded_release_item_sweep_on_boot, false`. The test and e2e builds do.

### When the page is out of date

The release page and the calendar show the release as it was when they
loaded. Meanwhile the minute cron may have claimed it, the go-live worker may
have published or failed it, or another admin may have rescheduled or
archived it. Every change you make is checked against the release as it is
in the database at that moment, not as your page shows it
([#2745](https://github.com/The-Verscienta/kiln_cms/issues/2745)), so a page
left open cannot undo what happened since.

| You pressed | And the release had since | What you see |
| --- | --- | --- |
| **Schedule**, **Remove schedule**, **Publish now**, **Roll back**, **Reopen for editing**, **Release a stuck claim**, **Archive** or **Delete** | moved to a state that action doesn't start from | *This release changed since you opened it. It's been reloaded.* The page now shows the release as it is; nothing was changed. |
| **Remove from release**, or a new value in the **Change** column | been claimed by a go-live, or otherwise left the open, scheduled or failed states | The same message and reload. |
| One of the buttons in the first row | been deleted by someone else | *That release no longer exists.*, and you are back on the list of releases. |
| A drag of its *Release go-live* chip on the calendar | started going live, gone live, failed, or been archived | The same *This release changed…* message, and the calendar redraws. |

Read the reloaded page before you press again. Before this check, pressing
**Schedule** on a release the cron had already published set it back to
scheduled, and the cron then published it a second time.

Your change wins over the cron right up to the minute. If you press
**Remove schedule**, or move **Go live at** to a later time, while the cron is
picking the release up, the cron's claim is refused and nothing ships.

Adding content follows the same rule
([#2740](https://github.com/The-Verscienta/kiln_cms/issues/2740)). Once a
go-live has claimed the release, an add from the content editor's **Release**
panel is refused with *Couldn't add it to that release: release is no longer
open for changes*, and the panel redraws to show the release as it is now. The content
list's bulk **Add to release** counts that record as skipped. An add that
lands before the claim is published with the release.

The four refusals an add can hit (*release is no longer open for changes*,
*release was not found*, *release is full (N items); ship or split it* and
*release size could not be checked*) are translated in the content editor and
the content list, in the editor's own language (English, Spanish, French).
Adding to a release is a console action: the JSON:API serves releases and
their items read-only, and neither GraphQL nor MCP offers an add. The release
worker always uses English. Code that calls `KilnCMS.CMS.add_release_item/2`
should match on the error, not on the wording: a full release is a
`KilnCMS.CMS.Errors.ReleaseFull`, and the other three are errors on the field
`release_id`.

## What "atomic" means here

The interesting question is what happens when item 7 of 10 fails.

Publishing N items through the normal per-item actions means N state
transitions, N artifact fires and N webhook dispatches. That sounds like
something no transaction could cover — but in Kiln **every side effect of the
publish path is a database write**:

| Publish-path effect | What it actually does |
| --- | --- |
| `NotifyWebhooks` | inserts a `WebhookDelivery` row + an Oban job |
| `FireArtifacts` | inserts an Oban job |
| Automation dispatch | inserts an Oban job |
| `Governance.Chain` | inserts anchor rows |

The actual HTTP POSTs and artifact renders are performed later, by Oban workers
— and Oban shares the same repo. Nothing has left the database at the moment the
release is running.

So `KilnCMS.CMS.Releases` runs the whole bundle inside **one**
`Repo.transaction`. A failure on any item rolls back the earlier items *and* the
webhook deliveries, artifact fires and automation jobs they queued. Subscribers
never see a partial campaign; the site is untouched; the release lands in
**Failed** with the offending item and the reason recorded on it.

The honest cost: one long transaction holding row locks on every item for its
duration — bounded by `transaction_timeout_ms` (two minutes by default) and, at
the other end, by the item cap above.

### Skipped, not failed

If somebody publishes one of the pages by hand before the release fires, that
item's desired end state already holds. Failing the entire launch over a no-op
would be pedantic, so such items are marked **Skipped** — recorded, visible, and
deliberately untouched by a later rollback, because the release didn't put them
there.

A genuinely impossible transition — an archived record, a trashed one, a content
type that no longer exists — is a real failure and aborts the release.

### Retrying a failed release

**Reopen for editing** returns a failed release to open with its items intact
and still pending, so you can fix the offending record and publish again. The
go-live job does not retry itself: a release that aborted needs an editorial
decision, not another attempt against the same broken item. Scheduling and
**Publish now** are deliberately not offered on a failed release — reopening is
the first step, and those transitions don't exist from `failed`.

One failure reason is about the release itself rather than an item:
*N item(s) were added after this go-live read its list; nothing was changed.
Reopen the release and publish it again.* The go-live reads its item list
once, before it starts, and checks again just before it marks the release
published. An item it finds `pending` that it never read means the list
changed under it, so it fails rather than publish the release without that
item. Adding content waits for a go-live claim in progress, so this should not
happen; it is the backstop. Reopen and publish again, and the item ships with
the rest.

### A stuck claim

`publishing` and `rolling_back` mean "a worker owns this release right now".
If that worker dies — a node restart, a job discarded — nobody is left to say
otherwise, and the release would sit there forever with its items still
reserving their content against every other release.

**Release a stuck claim** (admin only) is the way out: it returns a stuck
go-live to `failed` and a stuck rollback to `published`, after which the normal
reopen-and-retry path works. Only use it when you know no publish is actually
running — that is the one thing the system can't determine for you, which is why
it is a button and not automatic. Kiln asks first; **Release claim** goes ahead.

If you press it while a go-live is in fact still running, your choice stands:
the worker's own transaction rolls back when it tries to mark the release
published, nothing ships, the release stays **Failed**, and `release.failed`
is sent once. (A running rollback is treated the same way and the release
stays **Published**.)

**What the logs show.** An abandon that wins against a running go-live or
rollback is an outcome an admin asked for, so it is logged at `info` only: the
release logs "...the release was abandoned while the worker ran" and the worker
logs "...stopped: abandoned while the worker ran". Neither writes an
error-level line, so error-level log alerts no longer fire on it. Every other
abort (an item that failed, a timeout, a failure that could not be recorded)
still logs "Release <id> go-live aborted: ..." or "Release <id> rollback
aborted: ..." at `error`. `release.failed` is sent once in both cases. If you
alert on those error lines, an abandon is now visible only in the info log and
in the release's own history.

### A release in a state from a newer version

After Kiln itself is rolled back to an older version, a release can be in a
state that version doesn't know (#3508). It is listed under **Planned** with the
stored name as its state. Nothing ships it, rolls it back, archives or deletes
it, its items can't be changed, and they still hold their records. Going back to
the newer version of Kiln is the way out. A go-live or rollback that was under
way may still need an admin there to
[release the stuck claim](#a-stuck-claim), because its job gives up after ten
minutes.

## Preview as of a release

`/preview/release/:token` renders the site as the release would leave it: each
publishing document through the same block components and public layout the live
site uses, and a list of everything coming down.

Unlike [point-in-time](point-in-time.md) delivery — which has to replay
`:changes_only` version history because the state it wants no longer exists
anywhere — a release's *future* state is simply the live draft row. In Kiln a
document's editable record **is** its next published state, with the fired
artifact as the frozen public copy alongside it. So the overlay is a read, not a
replay.

Preview links are signed with `Phoenix.Token`, stateless, and valid for **one
hour** — wider than the 15-minute single-record draft preview, because a release
review is a sign-off pass over several documents rather than a glance at one. A
link opened on a different site's host is refused rather than rendered under the
wrong tenant's branding.

## Rollback

Rolling back walks the applied items in reverse and restores what each one
replaced, using the `prior_state` and `prior_version_id` captured **before** the
item's transition ran — the only moment those are knowable.

- An item the release **published** goes back down, returning to `draft`, or to
  `in_review` if that's where it was (a plain unpublish always lands in `draft`,
  which would quietly lose a review in flight).
- An item the release **unpublished** goes back up. If the record was edited
  while it was dark, its captured version is restored first, so rollback brings
  back the body that was actually live rather than whatever it drifted into. An
  untouched record is simply republished — no needless extra version.

An item whose content has since been **deleted** is recorded as undone and
skipped. Failing on it would wedge the group: the release would return to
`published`, the item would stay applied, and every retry would hit the same
missing record — so one purged page would strand every *other* item of the
release live, with no way to take the group down.

An item whose `prior_state` this release of Kiln **doesn't know** refuses the
whole rollback, and nothing moves. That happens only after Kiln itself was rolled
back to an older release: a newer one recorded a workflow state this one doesn't
have, so it can't tell whether the document was live before. The release's page
says why and names the document. Update Kiln again and roll the release back
there, or unpublish and republish its documents by hand.

A document that **could not be read**, because of a database error for example,
refuses the rollback too. Try again once the cause is gone. Before 1.20 such an
item was recorded as undone while its document stayed as the release had left it.

Rollback runs in one transaction with the same all-or-nothing guarantee: if any
item can't be restored, the release stays **Published** and nothing moves. Its
page then says *The last rollback did not go through. It changed nothing.*, with
the reason, and the document it stopped at if there is one. The notice goes away when you choose
**Roll back** again.

A custom field value its field no longer takes doesn't stop a rollback. The item
goes back without it ([what a restore leaves
out](working-copy.md#what-a-restore-leaves-out)), and a warning in the server log
names the item and the fields, not the values. There is one exception: an item
the release unpublished has to be published again, which needs every required
field filled in. If a value left out was a required one, the rollback fails as
above. Restore that document by hand, fill in the field, then roll back again.

## Calendar and events

Scheduled, shipped and **failed** releases appear on the editorial calendar
(`/editor/calendar`) alongside per-item schedules, with their own chip colors.
A scheduled release's *Release go-live* chip can be dragged, or moved with the
arrow keys, to another day, but only by an admin, since scheduling a release
is admin work. For an editor it is a plain link to the release
([Rescheduling from the grid](content-lifecycles.md#rescheduling-from-the-grid)).

A failed release keeps the `scheduled_at` it was meant to fire at, so its chip
stays on the day the launch was planned for rather than the day somebody
noticed. It is its own lane (*Release failed*, in the error colour) and is not
draggable — there is no `schedule` transition out of `failed`, so reopening the
release is the first step and rescheduling comes after.

Three events dispatch through the standard [webhook](webhooks.md) and
[automation](automation.md) funnel:

- `release.published`
- `release.rolled_back`
- `release.failed`

All three carry the release's id, name and item list, and are subscribable on any
webhook endpoint exactly like `page.published`. Because they go through the same
funnel, an automation rule scoped to content type `release` with trigger
`published` fires on them too. A rule for *any* content type does not: a
release is not a document, so "any content type, on published" means the
documents a release publishes (each fires its own `<type>.published`), not the
release itself.

`release.published` and `release.rolled_back` are dispatched **inside** their
transaction, so a release that aborts never emits one.

`release.failed` is necessarily the other way round — the transaction it would
report on has already rolled back, so the dispatch happens after it, on its own.
It additionally carries `mode` (`"publish"` or `"rollback"`), `failure_reason`
and `failed_item_id`.

Subscribe to it. A release that aborts changes nothing on the site, which means
nothing else about the system tells anybody it was supposed to: an unattended
09:00 launch that fails leaves the site exactly as it was, and without this
event the first sign is somebody noticing the campaign never went out.

## Under the hood

| Module | Role |
| --- | --- |
| `KilnCMS.CMS.ContentRelease` | the release: state machine, schedule, failure record |
| `KilnCMS.CMS.ReleaseItem` | one pending change; the partial unique index lives here |
| `KilnCMS.CMS.Releases` | go-live and rollback — the transaction |
| `KilnCMS.CMS.Workers.ReleaseWorker` | runs one go-live or rollback off-request |
| `KilnCMS.CMS.ReleasePreview` | the overlay and its signed share token |
| `KilnCMS.CMS.StrandedReleaseItemSweep` | the boot job that cancels `pending` items left on published, rolled-back or archived releases |

States: `open ⇄ scheduled → publishing → published | failed`, with
`failed → open` (reopen), `published → rolling_back → rolled_back`,
`publishing | rolling_back → failed | published` (abandon), and `archived` as
the close-out from anywhere that isn't mid-flight.

`publishing` and `rolling_back` are **claim** states rather than cosmetics: both
the minute cron and the Publish-now button transition into them before any work
starts. The worker's job is enqueued *inside* the claim's transaction, so a
claim can never commit without one.

Every transition is a compare-and-**swap**, not a compare-and-hope, and not
only the claim ([#2745](https://github.com/The-Verscienta/kiln_cms/issues/2745)).
AshStateMachine judges only the struct it is handed, so each action also
carries its from-states in the `UPDATE`'s own `WHERE` clause
(`change filter(expr(state in [...]))`). A console page held open since 08:59,
still showing `scheduled` after the 09:00 cron claimed the release, gets a
stale-record error rather than rescheduling a release that has shipped. The
same holds for the worker: its `mark_published`, `mark_failed`,
`mark_rolled_back` and `mark_rollback_failed` land only while the release is
still in its claim state, so an abandon during the run is not overwritten.
`destroy` lands only on a release that is not mid-flight and never published.
`KilnCMS.CMS.Releases.stale?/1` tells a caller that a refusal means "someone
else moved it": re-read the release, don't retry.
The rule, and why a held struct or a `lock_version` can't stand in for it, is
[ADR 0074](decisions/0074-a-state-transition-is-a-compare-and-swap-on-its-from-states-and-a-triggers-action-filters-on-the-triggers-where.md).

The two claims are separate actions. **Publish now** runs `start`, which
accepts an `open` or `scheduled` release. The `:go_live` AshOban trigger runs
`start_scheduled`, whose filter is the trigger's own `where`
(`scheduled`, with a `scheduled_at` that has passed). AshOban reads a due
release and claims it outside any transaction of its own, so an admin who
removes the schedule or moves it to tomorrow in between would still match
`start`. Against `start_scheduled` the claim misses, and AshOban cancels the job
as `:trigger_no_longer_applies`. No policy admits a person to
`start_scheduled`, admins included; only the scheduler runs it, through the
`AshObanInteraction` bypass.

Item writes (`ReleaseItem`'s `add`, `set_action` and `cancel`) check the release
inside their own transaction, under a row lock
([#2740](https://github.com/The-Verscienta/kiln_cms/issues/2740)): `set_action`
and `cancel` read it `FOR SHARE`, and `add` reads it `FOR UPDATE`
([#3073](https://github.com/The-Verscienta/kiln_cms/issues/3073)). Both
conflict with the row lock a claim's `UPDATE` takes, so an item write and a
claim serialize: an item that commits first is seen by the worker (its job is
enqueued in the claim's transaction), and a write checked after the claim reads
`publishing` and is refused. `FOR SHARE` does not conflict with itself, so
concurrent cancels and action changes don't wait on each other. `FOR UPDATE`
does, and that is the point: adds to one release take turns, and the size cap,
counted after the lock in the same transaction, is exact. The cost is that
adds to one release wait for each other (each holds the row for one count and
one insert, typically milliseconds), and while an add is in flight a cancel,
an action change, a rename, a schedule change, an archive or a go-live claim
on the same release waits for it. The lock order that keeps this free of
deadlocks is in `KilnCMS.CMS.Validations.ReleaseOpenForEdit`'s moduledoc.
`mark_applied`, `mark_skipped` and `mark_cancelled` land only on a
still-`pending` item. Inside the go-live transaction, `Releases` re-lists the
`pending` items before marking the release published and rolls back with the
failure reason above if any remain.
