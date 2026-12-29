# Content lifecycles

Publishing answers *is this live?*. Lifecycles answer the two questions that
come after: **when does this stop being live**, and **when does someone need to
read it again**.

They are one axis — `health` — computed from four columns, and they are
deliberately *not* part of the state machine. A product safety guide whose annual
review lapsed is still, factually, published; a legal notice past its stated
shelf life is still being served. Making those a `state` would mean the
publishing workflow had to model editorial trust, and the two move
independently.

## The model

Every content type — compiled (`Page`, `Post`, anything from
`mix kiln.gen.content`) and dynamic (the `Entry` tier) — carries:

| Field | Type | Meaning |
|---|---|---|
| `unpublish_at` | timestamp | The embargo end. When it passes, the record expires. |
| `expiry_action` | `:unpublish` \| `:archive` \| `:flag` | What expiry *does*. Default `:unpublish`. |
| `review_after_days` | integer, 1–1095 | Freshness cadence. `nil` (the default) means none. |
| `last_reviewed_at` | timestamp | When a human last attested the content is still correct. |

and computes:

| Calculation | Meaning |
|---|---|
| `effective_review_after_days` | The cadence in force — the record's own, else its type's default. |
| `due_at` | When it next needs re-reading. `NULL` means never. |
| `health` | `:fresh` \| `:due_soon` \| `:due` \| `:overdue` \| `:expired` |

All three are **expression** calculations, computed in Postgres on every read.
That is the design decision, not an implementation detail: a stored `health`
column is wrong for every row between the moment a deadline passes and the
moment a sweep gets to it — which is precisely the window an editor is asking
the question in. Computed in SQL it is right on every read, and it filters and
sorts, so `?filter[health]=overdue` is one `WHERE`, not a table scan in Elixir.

## Expiry: one timestamp, three outcomes

There is no separate `expires_at`. `unpublish_at` is the expiry timestamp, and
`expiry_action` decides what happens when it passes:

* **`:unpublish`** (default) — back to draft, artifacts deleted, `unpublish_at`
  cleared. Recoverable; nothing is lost.
* **`:archive`** — straight to `:archived`, same teardown. For content that
  should leave the working set rather than reappear in the draft list every
  quarter.
* **`:flag`** — *nothing happens to the row*. It stays published and
  `unpublish_at` stays in the past, which is exactly what makes `health` read
  `:expired` from then on. For content that must not silently vanish from a live
  site but does need a human told its stated shelf life has run out.

An action a newer release wrote, met after a rollback, acts as `:flag` (#3508):
the record stays published and reads `:expired`. The content list and the
editor show the stored name, and the calendar plots it as an expiry. Take the page down by hand if it must not be read past its date.

The first two run as AshOban triggers on the same minute cron as scheduled
publishing, partitioned in SQL by `expiry_action` so neither can pick up the
other's rows — or a `:flag` row, which belongs to neither. `:flag` needs no
worker at all: the signal is the calculation.

A change made as the minute fires wins over the schedule
([#2746](https://github.com/The-Verscienta/kiln_cms/issues/2746)). The job
reads a due record, then runs the publish checks before it writes, so there is
a moment in which someone can archive or publish the page by hand, move its
publish date, extend its `unpublish_at` or switch its `expiry_action`. Each of
the three scheduled actions (`:publish_scheduled`, `:unpublish_scheduled`,
`:archive_scheduled`) therefore writes only while the record still matches its
trigger's condition: the right state, a date that has passed and, for the two
expiry actions, the matching `expiry_action`. Otherwise AshOban cancels the job
and nothing happens. No webhook, artifact fire or email goes out, and the new
date or expiry action stays. Called directly, as an overlay or a test might,
the actions refuse a record that isn't due with a `StaleRecord`; use
`:publish`, `:unpublish` or `:archive` to act now.
Why each action repeats its trigger's condition, and why a canceled job is the
right outcome: [ADR 0074](decisions/0074-a-state-transition-is-a-compare-and-swap-on-its-from-states-and-a-triggers-action-filters-on-the-triggers-where.md).

## Freshness: the cadence and the attestation

`due_at` is the last attestation plus the cadence — or, for content published
under a cadence but never yet reviewed, the *publish* plus the cadence. Nothing
needs backfilling for that to work; a record with a cadence and no
`last_reviewed_at` starts its clock at `published_at`.

`health` then reads, for published content:

```
expired    unpublish_at has passed
overdue    due_at passed more than 7 days ago
due        due_at passed within the last 7 days
due_soon   due_at falls within the next 7 days
fresh      everything else — including all unpublished content
```

Unpublished content is always `:fresh`. Only live content can mislead a reader.

The seven days is one constant used symmetrically on both sides of the deadline,
rather than two arbitrary numbers.

### Marking reviewed

`mark_reviewed` is its own action — `CMS.mark_page_reviewed!/2`,
`CMS.mark_post_reviewed!/2`, `CMS.mark_entry_reviewed!/2`, or
`ContentTypes.transition(type, "mark_reviewed", record, opts)` for generic
dispatch. It takes no input and stamps `last_reviewed_at` to now.

`last_reviewed_at` is **not** in `default_accept`, so no ordinary save, API
client, or automation can write it. That is the whole point: the column means "a
human said this is still right", and a field an autosave could set would mean
"someone had this open". The action name lands on the PaperTrail version
(`version_action_name: :mark_reviewed`), so *who attested, and when* is
answerable from history rather than inferred.

Version restore never writes any of the four lifecycle columns. They are
reported in the diff — a cadence change is worth seeing — but restoring an old
version must not move a deadline nobody re-set, and for `last_reviewed_at` it
would forge an attestation outright. See `KilnCMS.CMS.VersionFields`.

## Per-type defaults

`TypeDefinition.default_review_after_days` lets an operator say "every buying
guide is re-read yearly" once, on the type, instead of on each of four
hundred entries. An entry that sets its own `review_after_days` overrides it;
`nil` on both means the type has no cadence.

It is resolved in `effective_review_after_days`, so raising a type's default
moves every inheriting entry's `due_at` on the next read — no backfill.

**This applies to the dynamic entry tier only.** Compiled types have no
`TypeDefinition` row to inherit from, so for a `Page` or a `Post` the effective
cadence is the per-record one. The alternative considered and rejected was a
site-wide default: a fallback that reaches across every type at once is the
shape that silently re-enables a cadence a team deliberately cleared.

## The editorial calendar

`/editor/calendar` plots everything time-bound in one org and one window:

| Lane | Comes from |
|---|---|
| Scheduled publish | a draft/in-review record's `scheduled_at` |
| Proposed publish | a draft/in-review record's `proposed_publish_at` (see below) |
| Scheduled unpublish / archive / expired | a published record's `unpublish_at`, split by `expiry_action` |
| Went live | `published_at` |
| Review due | the `due_at` calculation |
| Task due | an open `Task`'s `due_on` |
| Release go-live / shipped | a `ContentRelease`'s `scheduled_at` and `published_at` |

Nothing is stored. `KilnCMS.CMS.Calendar` derives every event from a column
that already exists, so the calendar cannot disagree with the records it draws
— and a materialized calendar table would need a write path on every one of
those columns and be wrong between the write and the sweep.

Three views share one `at` anchor, so switching keeps your place:

* **Month** — the planning grid. Chips are capped per day cell with a "+N more"
  overflow, so one busy Thursday cannot resize the row.
* **Week** — seven tall columns with times, for when two things land on the
  same afternoon.
* **List** — chronological, the accessible baseline, and the mobile view: the
  grids are `hidden md:block`, because seven columns on a phone is a horizontal
  scroll.

Filters (type, lane, health) are URL-persisted, so a filtered calendar is a
link you can send:

```
/editor/calendar?view=list&at=2026-09-01&health=overdue
```

An unknown value in any filter shows everything rather than nothing — a
hand-edited or stale URL should not render an empty calendar that looks like a
calendar with nothing in it.

The page is live. Any write that moves something plotted here broadcasts on the
org's calendar topic (`KilnCMS.CMS.Changes.BroadcastCalendar`) and every open
calendar re-queries — whether the write came from another editor's session, the
API, or a scheduler. That covers a content release being scheduled, moved,
started, published, failed, rolled back, archived, renamed or deleted, and a
page being trashed or restored. `:autosave` deliberately does not broadcast: one per
debounce would wake every open grid in the org every few seconds while one
person types.

Every query runs as the signed-in editor under their org's tenant, so the
calendar can only show what that person could already read one record at a
time.

### Rescheduling from the grid

On the month and week grids, a chip in a reschedulable lane can be dragged to
another day, or moved with the arrow keys while focused — ←/→ by a day, ↑/↓ by
a week, matching the grid's own geometry. Both paths do the same thing; the
outcome is announced in an `aria-live` region, because a chip moving is not
something a screen reader can otherwise report.

The day moves and the time of day does not: a 09:00 publish dragged to Thursday
is a 09:00 Thursday publish.

**The handle depends on who is looking.** A chip offers the drag and the
arrow keys only to someone whose move would be allowed: it has a grab cursor,
and its tooltip ends with "arrow keys move it". A publish date is a publish
and an unpublish date is a takedown, so a content chip moves for an admin, and
for an editor on a site where **Team → Publishing** lets editors publish when
their role may edit the chip's content type (`editable_types`). A release
go-live chip moves for an admin only. For anyone else the chip is a plain link
to the record (#2894, #2474 item 1).

The calendar works this out each time it loads its dates (opening it, moving
the window, changing a filter, or a requery after someone's write). A page
loaded before the switch was turned off, or before a role changed, can still
offer a drag; the move is then refused as below, and the reload that follows
the refusal takes the handle away.

| Lane | Drag moves |
|---|---|
| Scheduled publish | `scheduled_at` |
| Scheduled unpublish / archive / expired | `unpublish_at` |
| Release go-live | the release's `scheduled_at` |
| Proposed publish | — confirmed by an admin, not dragged (see below) |
| Went live, release shipped | — history; nothing to reschedule |
| Task due | — the chip carries the task's *content* id; reschedule from the task list |
| Review due | — see below |

**Review-due chips do not drag, deliberately.** `due_at` is derived from
`last_reviewed_at` and the cadence, so dragging it could only write one of
those two: moving `last_reviewed_at` forges an attestation, and changing
`review_after_days` alters the cadence permanently in order to move a single
deadline. Neither is what "give me another week" means. Those chips carry a
**Mark reviewed** button instead — which resets the clock honestly — and it
appears only when the health is `:due`, `:overdue` or `:expired`, because a
review falling due next month is not asking for anything.

Two refusals, both returning an inline error and leaving the date as it was:

* **Into the past.** Uniform across lanes: a backwards drag is nearly always a
  slip, and every lane's past date means something abrupt — a publish that
  fires within the minute, an embargo end that takes a live page down now.
* **Not in the window.** The move is looked up against the events the editor's
  calendar actually loaded. That is the authorization boundary as much as an
  ergonomic one: the window came from a policy-scoped, org-scoped read, so a
  socket cannot move a record it could not already see.

The write itself is then subject to the record's own policy, so an editor
scoped by `editable_types` to other types cannot move what they cannot edit,
and the calendar route is editor-gated, so a viewer never reaches it at all.
The handle rule above only hides moves the policy would refuse; the policy is
still what refuses them.

What a refused move says. The last four rows are what a stale page sees,
since a chip whose move the policy refuses offers no drag on a fresh one. A
refused mouse drag can currently leave the chip drawn on the day it was
dropped on, though nothing moved; reload to see where it is (#2786).

| Message | Meaning |
|---|---|
| *Can't reschedule into the past.* | The move would land before now. The chip keeps its time of day, so a 09:00 chip dropped on today in the afternoon counts too. |
| *That day is not on this calendar — nothing moved.* | The target day is outside the loaded window. |
| *That item can't be moved by dragging.* | The chip is in a lane that does not drag (see the table above). |
| *That item is no longer on the calendar — reload to see why.* | The chip is not among the events the page loaded, or the record could not be read again (deleted, trashed, or no longer yours to read). |
| *Only an admin can move a publish date on this site.* / *Only an admin can move the unpublish date of a live page on this site.* | You are an editor on a site where only admins publish (#2134). |
| *You can't edit this content type.* | Your role is scoped away from the record's type. |
| *You don't have permission to do that.* | Any other refusal by the record's policy. |
| *This release changed since you opened it. It's been reloaded.* | A release go-live chip whose release started going live, went live, failed or was archived after the calendar loaded (#2745). Nothing moved. |

## Turning staleness into work

Health tells you something has gone stale. The remediation loop is what puts it
in somebody's queue.

### The sweep

`KilnCMS.CMS.HealthSweep` runs daily (`KILN_HEALTH_SWEEP_CRON`, 07:30 by
default — before the task digest, so a task it raises is in that morning's
email rather than tomorrow's). It finds published content whose health is
`:overdue` or `:expired`, dispatches one automation event per record, and
then emits `[:kiln_cms, :lifecycle, :health_sweep]` telemetry with the counts
(`overdue` and `expired`, the full totals for the site):

```
page.health_overdue
recipe.health_expired
```

It reaches every stale record, however many there are: it reads each content
type 500 records at a time in `id` order, dispatching each page before it
reads the next. A site with thousands of overdue records of one type gets an
event, and so an automation job, for each of them every day. Before 1.13 the
sweep read at most 500 per type, the same 500 every day, and the rest never
got an event (#2738). If one content type's read fails, the sweep logs
`Health sweep failed for (type)` and goes on to the next type; that type's
records are tried again the next day.

A sweep exists at all because every other editorial trigger hangs off a write —
something was published, returned to draft, assigned. Freshness lapses because
*time passed*: nobody did anything, which is exactly the problem, so there is no
write to hang it off. Something has to come looking.

**The sweep changes nothing.** It is a read plus an event. It does not touch the
content, does not create tasks, and does not write `health` (which is a
calculation and has nothing to store). What happens next is a rule the team
configured, or nothing at all — which is the point: "overdue" means different
things to a newsroom and to a reference library, and one hard-coded reaction
would be wrong for one of them.

That also makes it safe to leave enabled everywhere. A site with no review
cadences matches nothing.

`:due` and `:due_soon` deliberately do not fire. A trigger on "falls due next
week" would send the same reminder every day for a week before the deadline,
which is how a team learns to filter the reminders out.

### The rule

`:health_overdue` and `:health_expired` are ordinary `Automation` triggers, so
they are configured in the automation builder like any other, scoped by content
type, and can be disabled. The `:create_task` reaction turns one into an
editorial `Task`:

```elixir
%{
  trigger_event: :health_overdue,
  content_type: "page",
  action: :create_task,
  config: %{
    "assignee_id" => "…",        # fallback when the author can't hold it
    "due_in_days" => 7,          # clamped to 1..365, default 7
    "note" => "Review due — {{title}}"
  }
}
```

Assignment goes to the **content's author** when they are still an editor —
"the person who wrote it should re-read it" — and falls back to the rule's
`assignee_id` otherwise, which is what makes the rule usable on imported content
with no author, or content whose author has since left. If neither can hold a
task, nothing is created and the job logs it; a scheduled job does not die
over a misconfigured rule. If Kiln can't read whether they can hold it, or
whether a review task is already open, nothing is created either and the job
tries again, so a database outage doesn't lose the task or give it to somebody
else.

**Idempotent per {content, kind}.** The sweep re-fires every day a record stays
overdue — that is what makes it a reminder rather than a one-shot notification
that can be missed — so `:create_task` first asks whether an open
`:lifecycle_review` task already exists on that content. Without that, a
guide nobody has got to in a fortnight carries fourteen identical tasks, and
the queue meant to surface the problem *is* the problem. Complete the task
without actually re-reading the piece and the next sweep raises a fresh one,
because the content is still overdue.

Lifecycle tasks are tagged `kind: :lifecycle_review` (manual ones are
`:manual`), and they opt out of #501's auto-complete-on-publish: republishing
the same stale document is exactly what the review exists to question.

### On the governance dashboard

`/editor/governance` carries a **Content health** section: counts across
`:due_soon` / `:due` / `:overdue` / `:expired`, the ten most urgent records, and
an **Export CSV** of all of them (`GET /editor/governance/health.csv`,
admin-only; each download is in the site's
[security log](security-events.md#what-is-recorded)). Most urgent means worst state first (expired, overdue, due, due
soon), then the earliest due date. Within a state, a record with no due date
(an expiry, which has no review deadline) comes first.

Both read at most **500 records per content type**. When a type reaches that
cap, the panel says *Counts are capped per content type — there may be more
than shown.*, its counts are a floor, and the export lists those 500. The 500
are that type's most urgent, in the order above: the query sorts before it
limits, so the most overdue records are never the ones left out
([#3353](https://github.com/The-Verscienta/kiln_cms/issues/3353); before
1.15.0 the 500 were whichever rows Postgres returned first). For every due or
overdue record, past the cap, use the **Review due** work queue below.

It distinguishes two things a count alone cannot. A site where nothing carries a
review cadence says so — because a panel rendering `0 overdue` for a site that
has never set one is stating something false in a reassuring voice, and "we
checked, nothing is late" is the opposite fact from "we have never asked". Only
once something *is* tracked does the panel report a clean bill.

The counts are recomputed per page load rather than stored, for the same reason
`health` is a calculation: a stored count is wrong from the moment a deadline
passes. It is cheap because the query filters on `health` in Postgres, so a site
with forty thousand fresh pages reads none of them — the result set is the
problem list, not the library.

Under the panel, **Work queues** link to the full lists in the content list,
where they can be narrowed by type and saved as views:

- **Review due** (`/editor?health=due`): due and overdue. Shown once something
  carries a cadence.
- **Never reviewed** (`/editor?reviewed=never`): `mark_reviewed` has never run
  on the record. The panel's counts cannot answer this: a record without a
  cadence is always `:fresh`, and a cadenced record that was never reviewed
  counts from `published_at`, so it reads as an ordinary re-review.
- **No *kind* consent** (`/editor?consent_missing=<kind>`), one per configured
  consent kind: records with no consent of that kind on this site. See
  [editorial consent](editorial-consent.md#finding-what-has-none).

### In the editor

The content editor's header carries a health pill next to the workflow state
badge — the two are orthogonal, and an editor needs both at a glance: this
document is Published *and* eight months past its review. A **Mark reviewed**
button appears beside it only when the health is `:due`, `:overdue` or
`:expired`.

It is a button of its own rather than something that rides on Save, for the same
reason `last_reviewed_at` is not in `default_accept`: an editor who saves a typo
fix has not re-read the piece.

Clicking it reloads the form from the saved record, so it deals with your
unsaved edits first, the way a workflow button does (#2777). Text still waiting
for autosave is saved, and then the review is recorded. Edits Kiln can't save
for you stop it instead: changes outside the title and body of a published
page (they wait for **Save draft**), any edit to a page in review or archived
(neither autosaves), or a save conflict. The flash reads *Save your changes
first.*, the review is not recorded, and your edits stay on screen. Save them
(after a conflict, choose **Reload latest**), then click **Mark reviewed**
again. If the pending text fails validation, the
flash reads *Couldn't save your latest changes — fix the errors below, then try
again.*

## Reading it

Health is a normal field on the existing reads — there is no lifecycle
endpoint.

```
GET /api/json/pages?filter[health]=overdue&sort=due_at
```

```graphql
{ pages(filter: {health: {eq: OVERDUE}}) { title health dueAt } }
```

```elixir
CMS.Page
|> Ash.Query.filter(health == :overdue)
|> Ash.Query.sort(due_at: :asc)
|> Ash.read!(actor: editor)
```

Health inherits content's own read policy, so an anonymous consumer only ever
computes it over published, unrestricted content — unpublished health never
leaks.

## Authorization

`review_after_days`, `expiry_action` and `unpublish_at` are accepted
attributes on `:create` and `:update`. `review_after_days` is editor+admin
writable, and `mark_reviewed` is an update action that follows the same
policy.

`unpublish_at` and `expiry_action` take the same permission as publishing (an
admin, or an editor on a site that lets editors publish) on an update of a
record that is **published, or has `scheduled_at` set** (#2134). There the
expiry scheduler carries them out through its bypass with nobody checked, so
changing them decides when, and whether, the record comes down. An editor without publish
rights who sends a different value gets a forbidden error, and nothing in the
update is saved. On a draft nobody has scheduled, or on a create, they do
nothing until someone publishes or schedules the record, so any editor may set,
move or clear them there. Resending the value the record already has is not a
change and is allowed. Which rule applies is settled when the update is written:
if the record was published, unpublished or scheduled after it was read, the
update is refused and nothing is saved, for admins too. In the editor,
**Scheduled unpublish at** is locked on a live or scheduled page for someone who may not publish. The
[policy matrix](policy-matrix.md) has the rows.

### Proposed publish dates

Setting `scheduled_at` takes the same permission as publishing (an admin, or
an editor on a site that lets editors publish). An editor without it can
still ask for a date: `proposed_publish_at` (#1812). The calendar's "+" on a
day sets it for them, and they can change it in the editor's schedule area.
It publishes nothing: no scheduler reads it. It is drawn on the calendar in
its own dashed "Proposed" lane, which does not drag, and shown on the
content list's row, so a reviewer sees it next to the submission. Someone
who may publish turns it into the schedule with *Confirm date* on that row
(an ordinary write of `scheduled_at`, authorized like any other), or with
*Use this date* in the editor followed by Save. Setting any `scheduled_at`,
or publishing, clears the proposal (`Changes.ClearProposedPublishAt`).

`proposed_publish_at` is `public? false`, like the body's `blocks`. No read
returns it, on the JSON:API, GraphQL or delivery surfaces. It is an accepted
input on the content write actions, so an API client without publish rights
can propose a date the same way (see the [JSON:API guide](json-api.md)). A
version restore does not restore it.
The expiry workers run under the `AshOban` interaction bypass, as scheduled
publishing does.

## Related

* `docs/content-releases.md` — coordinated multi-item go-live.
* `docs/governance-dashboard.md` — the audit chain over what shipped when.
* `docs/automation.md` — reacting to editorial events.
