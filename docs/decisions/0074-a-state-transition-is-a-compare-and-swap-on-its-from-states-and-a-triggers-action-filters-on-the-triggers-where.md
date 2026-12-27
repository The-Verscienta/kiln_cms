# 0074. A state transition is a compare-and-swap on its from-states, and an action a trigger runs filters on the trigger's `where`

- **Status** — accepted (2026-11-19).
- **References** — [#3076](https://github.com/The-Verscienta/kiln_cms/issues/3076)
  (this record), written from three changes that each rediscovered the rule:
  [#879](https://github.com/The-Verscienta/kiln_cms/issues/879) (the manual
  content transitions), [#2745](https://github.com/The-Verscienta/kiln_cms/issues/2745)
  (every `ContentRelease` transition, with the cron's `:start_scheduled`) and
  [#2746](https://github.com/The-Verscienta/kiln_cms/issues/2746) (the
  scheduled content actions), with
  [#2740](https://github.com/The-Verscienta/kiln_cms/issues/2740) (release
  items written during a go-live) alongside. Related:
  [#923](https://github.com/The-Verscienta/kiln_cms/issues/923) (the 409 for
  a lost race), [#2532](https://github.com/The-Verscienta/kiln_cms/issues/2532)
  (why `lock_version` is not enough).
- **Changelog** — #879 shipped in
  [v0.6.0](../changelog/v0.6.0.md#a-losing-workflow-transition-race-now-returns-a-409-not-an-opaque-400-plus-a);
  #2745 and #2740 in v1.11.0
  ([release transitions](../changelog/v1.11.0.md#release-transitions-on-the-row),
  [release items](../changelog/v1.11.0.md#release-items-during-go-live));
  #2746 in v1.11.0
  ([scheduled content](../changelog/v1.11.0.md#scheduled-content-on-the-row)).
  This record adds no behavior.
- **Amended** — 2026-12-24
  ([#3132](https://github.com/The-Verscienta/kiln_cms/issues/3132)): the
  nightly purge and the untitled sweep run actions of their own, so the
  trigger half of the rule now holds for every trigger on
  `KilnCMS.CMS.Content`, and a test enforces it. The description of AshOban's
  worker is updated to 0.10.3. The same day
  ([#4030](https://github.com/The-Verscienta/kiln_cms/issues/4030)): what an API
  client is told when the row moves during its request.

## The problem

`AshStateMachine` decides whether a transition is allowed by looking at the
struct the caller holds. `AshStateMachine.transition_state/2` reads
`changeset.data.state` and finds a transition whose `from` contains it. That
is a check against a copy. Between the caller's read and the `UPDATE`, the
row can have moved: a colleague approved, the minute cron claimed a release,
an admin unscheduled it. The held struct still says the old state, the
machine says yes, and the `UPDATE` (which names only the primary key) writes
over the move. Every one of the three changes was that bug:

- #879: two actors racing `:publish`, `:archive` and the other workflow
  transitions on `KilnCMS.CMS.Content` both passed the machine.
- #2745: a console page held open since 08:59 still said `:scheduled` at
  09:00:05, after the cron had claimed the release, so "Publish now" enqueued
  a second go-live. The cron's own claim had the mirror problem: an admin who
  unscheduled the release after the scheduler read it could not stop it.
- #2746: a scheduled publish, unpublish or archive ran after a person had
  published, archived or rescheduled the same record in the seconds between
  the worker's read and its write, and wrote over that decision.

The rule lived only in comments on the actions, so each new state machine or
trigger would have repeated it.

## The decision

**Every transition action filters its `UPDATE` on its own from-states, so the
write is a compare-and-swap on the row. An action an AshOban trigger runs
filters on that trigger's `where`, word for word.** A miss matches no row, and
Ash returns `Ash.Error.Changes.StaleRecord`.

In a resource this is `change filter(expr(^ref(:state) == :published))` (or
`in [...]`, or `!=` where the from-states are the complement) placed before
`change transition_state(...)`. The filter states the same from-states the
`transitions` block gives that action, so a reader can compare the two. For
a trigger action the filter is the trigger's `where` copied verbatim, with
`^ref(:field)` for the resource form.

### Why `lock_version` or the held struct is not enough

- **The machine checks the struct, not the row.** `transition_state/2`'s
  non-atomic `change/3` compares against `changeset.data`. These actions use
  `require_atomic? false`, so the atomic version in
  AshStateMachine's built-in `transition_state` change (which would put the
  from-state check in SQL) never runs. The filter supplies what the atomic
  path would have.
- **`optimistic_lock(:lock_version)` does not move with the state.** The
  workflow writes (`:publish`, `:publish_scheduled`, `:unpublish`,
  `:unpublish_scheduled`, `:archive`, `:unarchive`) keep `lock_version`, so a
  struct held across one of them still passes the lock while its `state` no
  longer describes the row
  (`KilnCMS.CMS.Changes.StateUnchangedSinceRead`, #2532). Where a lock is
  used (`:autosave`, `:restore_version`) it protects the text, and the state
  filter protects the transition. `:restore_version` carries both.
  *Amended 2026-12-21:* so does `:update`, whose policies and publish gates are
  judged on the held struct's `state`.
- **`ContentRelease` has no lock to lean on.** Its state is the only thing
  that matters, and the cron and a console click are the racers.
- **A validation reads the same struct.** `validate attribute_equals` sees
  what the caller loaded. Only a predicate in the `UPDATE`'s `WHERE` is
  evaluated against the row the database holds when it writes.

### A trigger action filters on the trigger's `where`

AshOban applies the trigger's `where` when the scheduler selects due rows and
again when the worker re-reads the record to run the action
(`worker_read_action`). Then the action runs, and the checkpoint, claim and
compliance checks before its write can take a long time. A change in that
window is not seen by the read.

AshOban 0.10.3 reads the record once more inside the action's transaction,
`FOR UPDATE`, through the same read action, but by primary key only: without
the trigger's `where` (`get_and_lock` in `define_schedulers.ex`). That catches
a record the read action itself no longer returns, such as a trashed one. It
does not catch one that merely stopped matching the `where`.

So the action carries the same predicate as the trigger, and the trigger and
the action are written to agree: `:go_live` and `:start_scheduled` on
`ContentRelease` (`state == :scheduled and not is_nil(scheduled_at) and
scheduled_at <= now()`), and `:publish_scheduled`, `:unpublish_scheduled` and
`:archive_scheduled` on `KilnCMS.CMS.Content`, whose `unpublish`/`archive`
pair partition on `expiry_action` in both places. `:start_scheduled` is its
own action for this reason: `:start` also serves "Publish now" and must
accept an `:open` release, so its filter is wider than the trigger's `where`
and an unscheduled release would still match it.

Where two triggers partition rows by a predicate, the filter on each action
is what keeps the partition true at write time and not just at scan time.

### What a `StaleRecord` means to AshOban

AshOban's worker treats exactly one error shape as "this record no longer
applies": an `Ash.Error.Invalid` whose `errors` list is a single
`Ash.Error.Changes.StaleRecord` (and the same for
`AshOban.Errors.TriggerNoLongerApplies`, or a read that returns nothing). It
returns `{:cancel, :trigger_no_longer_applies}`, so the job is canceled, not
retried and not raised (`deps/ash_oban`, its scheduler transformer (`define_schedulers.ex`),
version 0.10.3 here). That is the answer wanted for a scheduled action:
somebody decided differently, and re-running the job would undo their
decision. Nothing fires on a canceled job, because the side effects of these
actions (webhooks, artifacts, embedding, subscriber mail) are changes that
run on a committed write. A new date or `expiry_action` stays.

Two consequences for whoever writes the action:

- Do not let a second error ride along with the `StaleRecord`. Any other error
  in the list is raised, the job retries, and the retry hits the same wall.
- A trigger action that does not filter will not be canceled by the race: it
  will be written, which is the bug.

All of the above is AshOban's path for an action with
`require_atomic? false`, as every action named above has. For a trigger
update action whose `require_atomic?` is true (Ash's default when the action
does not set it), its worker (`deps/ash_oban` 0.10.3) runs the action as a
bulk update over a query for the row's primary key, the trigger's `where`
included, so a row that stopped matching is a zero-row `UPDATE`: the job
completes, having written nothing, and no `StaleRecord` is raised. The filter
still belongs on the action, because a direct call (a test, a console)
does not go through that query, and there it is the single `StaleRecord`
above. `KilnCMS.Billing.WebhookEvent`'s `:redrive` and `:give_up` (#3159)
are written this way, and its sweeper tests cover both paths.

### How a LiveView answers a stale result

Reload and say so. A stale result is not a failure of the request, and
retrying it as it stands would repeat it. The answer is to re-read the row,
show where it stands now, and tell the person their action did not apply:

- Content transitions: `KilnCMSWeb.WorkflowMessages.error/3` answers a
  `NoMatchingTransition` or a `StaleRecord` with "Someone else changed this
  item's status first — reload to see where it stands." It is shared by the
  list (`KilnCMSWeb.EditorLive`) and the editor
  (`KilnCMSWeb.ContentEditorLive`) so the two cannot drift.
- Releases: `KilnCMS.CMS.Releases.stale?/1` recognizes both shapes, and
  `KilnCMSWeb.ReleaseLive` and `KilnCMSWeb.CalendarLive` reload and flash
  "This release changed since you opened it. It's been reloaded."
- Headless clients: `KilnCMSWeb.AshStateMachineErrors` gives
  `NoMatchingTransition` and `StaleRecord` a 409 with the stable code
  `invalid_state_transition` (#923), not the opaque 400 and logged
  stacktrace the missing protocol implementation produced. *Amended
  2026-12-24 (#4030):* on a content update or transition the `StaleRecord`
  never got that far, because both APIs run it as a bulk update, which drops
  it, and the client was told not-found. A row that moves during such a request
  is now a 409 with code `conflict`
  (`KilnCMS.CMS.Changes.ReportWriteConflict`). *Amended 2026-12-26 (#4070):*
  an MCP tool answers both with a tool error that says what happened, not
  "unexpected error occurred" or "could not be found".

`NoMatchingTransition` and `StaleRecord` are the same race seen at two
moments: the first when the held struct was already out of date at request
time, the second when the row moved during the request. Both get the same
answer in a LiveView, and a caller should not tell them apart. Over the APIs
both are a 409 that says to read the record again; only the code differs
(`invalid_state_transition` and `conflict`, #4030).

## Where the rule holds, and where it does not

`AshStateMachine` is used by three resources. The other files `rg "AshStateMachine" lib`
returns are error and message modules, helper modules and comments:

- **`KilnCMS.CMS.Content`** (the `state_machine` block is in the macro that
  every content type is built from). Holds. All ten transition actions
  carry a state filter: `:submit_for_review`, `:return_to_draft`, `:publish`,
  `:publish_scheduled`, `:unpublish`, `:unpublish_scheduled`,
  `:archive_scheduled`, `:archive`, `:unarchive` and
  `:restore_imported_state` (the ten in the `transitions` block), plus `:autosave`, which is not a transition but
  refuses a published row by the same filter. The triggers' filters match
  their `where` as above. **The two triggers that delete hold since
  [#3132](https://github.com/The-Verscienta/kiln_cms/issues/3132).** When this
  record was written `:purge_trashed` ran `:purge`, which checks only that the
  row is still trashed, so a record restored and trashed again as the job ran
  was deleted for good with a new retention window ahead of it.
  `:sweep_untitled` ran `:destroy`, which takes any live row, so a draft
  edited or published as the job ran was trashed. Neither `where` could go on
  the shared action: "Empty trash" ignores the window on purpose, and people
  trash drafts that have titles. Each trigger now runs its own action,
  `:purge_expired` and `:sweep_untitled`, with the shared action's changes and
  the trigger's `where` as a filter. The macro writes each of the two
  predicates once and puts it in both places.
- **`KilnCMS.CMS.ContentRelease`**. Holds. Every transition, and `:destroy`,
  filters on its from-states (#2745), including the system actions
  `:mark_published`, `:mark_failed`, `:reopen`, `:start_rollback`,
  `:mark_rolled_back`, `:mark_rollback_failed` and `:abandon`. `KilnCMS.CMS.ReleaseItem`
  is not a state machine (it has a `status` attribute) but its
  `:mark_applied` and `:mark_skipped` filter on `status == :pending`, and its
  add, cancel and set-action writes check the release inside their own
  transaction with the row locked `FOR SHARE`
  (`KilnCMS.CMS.Validations.ReleaseOpenForEdit`, #2740). That is the same idea
  by a different mechanism: the claim's row lock and the item write
  serialize, so an add either lands before the claim and ships with the
  release or is refused.
- **`KilnCMS.Experiments.Experiment`**. **Holds since
  [#3122](https://github.com/The-Verscienta/kiln_cms/issues/3122).** When this
  record was written `:start`, `:conclude` and `:archive` had no filter: a
  second `:conclude` from a struct loaded before the first had the machine's
  yes and nothing in the `UPDATE` refused it, so it overwrote
  `winner_variant_id` and ran `KilnCMS.Experiments.Changes.NotifyConcluded`
  again (`:start` was protected from its worst race only by the partial unique
  index `content_experiments_one_running_per_document`). #3122 added the
  filters and the console reloads on the stale result. It has no trigger.
- **`KilnCMS.CMS.VersionFields`** only mentions `AshStateMachine` in a comment
  about why a restore must not write `state`. It is not a state machine.
  `KilnCMS.CMS.Releases` is a module of release logic, not a resource; it
  carries `stale?/1`.

## Rejected alternatives

- **Rely on `optimistic_lock(:lock_version)`.** It does not move with the
  state, as above. Bumping `lock_version` on every workflow write would make
  an editor's open form stale on every publish, which is a behavior change
  for people typing, not a fix for the race.
- **Run the transitions atomically (`require_atomic? true`).** The atomic path
  would check the from-state in SQL, but these actions set
  `require_atomic? false`: their changes (working-copy fold, artifact fire,
  webhooks, embedding, claim gates) run in Elixir around the write.
- **Re-read the record inside the action and compare.** It narrows the window
  without closing it, and costs a query. A `WHERE` predicate on the write is
  one statement and cannot be skipped by a later edit to the action's body.
- **`SELECT ... FOR UPDATE` around every transition.** AshOban can lock on
  read (`lock_for_update?`) but the manual transitions have no transaction
  around the read. Holding row locks across the console would serialize
  editors. A filter costs nothing when nobody races. (Locks are used where a
  second table is involved: release items, #2740.)
- **Let a scheduled action write and undo it.** A canceled job that never
  fires is simpler than a webhook that has to be retracted.
- **Retry the job on `StaleRecord`.** The row moved because someone decided
  something; retrying re-asserts the old decision.

## What is accepted

- **The filter is written by hand, twice.** The `transitions` block and the
  filter state the same from-states in two places, and a trigger's `where`
  and its action's filter in two more. Nothing here derives one from the
  other, and a hand-written copy can drift. Comments on the actions name the
  other half. On the content types a trigger's copy cannot drift unnoticed:
  `test/kiln_cms/cms/trigger_action_filter_test.exs` (#3132) fails unless
  every trigger's action carries a filter equal to the trigger's `where`.
- **`StaleRecord` does not say what the row is now.** It carries only the
  resource, so a caller that wants the current state must re-read, which the
  LiveViews do.
- **A test enforces the existence of the filter, not its content.**
  `test/kiln_cms/state_transition_filter_test.exs` (#3122) fails when a
  transition action has no filter change. It cannot tell a filter that
  matches the `transitions` block from a wrong one; review does that.
- **The trigger half is enforced on the content types only.** Triggers on
  other resources are not walked by that test.
