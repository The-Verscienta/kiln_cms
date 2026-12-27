# 0111. An editor operation runs in a one-attempt job that holds its backup, and a hold it won't claim ends refused

- **Status** — accepted (2026-12-12). Amends
  [ADR 0099](0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md)
  on its last revisit trigger: claims refused before their operation could
  start now end without an admin.
- **References** — [#2228](https://github.com/The-Verscienta/kiln_cms/issues/2228)
  (part 3; owner decisions 2026-12-12);
  [ADR 0099](0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md)
  (the hold and its `.keep`);
  `KilnCMS.Backups.Before.Operations`, `KilnCMS.Backups.Before.OperationWorker`,
  `KilnCMS.Backups.Before.Holds`, `KilnCMS.Backups.OperationHold`,
  `KilnCMSWeb.TrashLive`, `KilnCMSWeb.FormLive`.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added ([long form](../changelog/v1.16.0.md#backup-before-editor-operations)).

## The problem

ADR 0099 shipped the holds a release ahead of anything using them. Wiring
them into Empty trash and deleting a form that has submissions raises four
questions the hold itself doesn't answer:

- **Where the operation runs.** `claim/2` refuses inside a transaction and
  can wait 15 minutes for another node; a backup takes minutes to hours. A
  LiveView process can't wait that long, and a page closed mid-wait must not
  lose the operation or run it twice.
- **What a restore does to it.** The backup is a dump of the database that
  has the job in it. Restoring that dump must never delete again.
- **What the backup covers.** A recent backup can be reused, so it can
  predate the request; a form keeps taking submissions while its backup is
  taken, and deleting the form deletes them all.
- **What happens to a hold that is never claimed.** Under ADR 0099 a
  `:ready` hold whose claim stopped, or whose admin may not any more, became
  "outcome unknown" an hour later and waited for a platform admin, though
  its operation never ran.

## Decision

**A request queues one Oban job; the job does the rest.** The LiveView asks
`Operations.request/3,4`, which checks that the person is an admin of the
site (by effective tier, plus the form's own `can_destroy_form?`), skips the
backup when there is nothing to delete or backups aren't configured for the
operation, and otherwise inserts a job in the `backup_operations` queue. The
job opens the hold, waits for its backup, claims it, deletes as the admin,
and settles the hold. The page follows its progress on PubSub and reads
in-flight jobs on mount, so any page opened later shows the same.

**One attempt, started within 10 minutes.** `max_attempts: 1`. An attempt
above 1 deletes nothing (`:retried`); so does one that starts more than 10
minutes after it was queued (`:expired`). The job asks for its backup itself,
from that attempt, while Oban has it `executing`. Every dump that has the
hold therefore has the job `executing` with its one attempt spent: restored,
`Oban.Lifeline` discards it. A dump taken before the job started is caught
by the 10 minutes, since a request refuses while the instance is busy, so a
queued job is fetched at once. A reused backup is older than the job. And a
restored hold is never claimed: only the job claims its holds.

**The admin is asked again**, when the job starts and again just before the
claim: the account exists, isn't erased, isn't held after a restore, and is
still an admin of the site. The deletion runs as that admin, through the
resources' policies.

**What the held backup covers is checked at the claim.** The held run's
`started_at`, less a minute for clocks: Empty trash deletes nothing trashed
after it (the request's own cutoff otherwise); a form with a submission
newer than it is not covered, so that hold is refused and another backup
taken. The request closes an active form to new submissions first, and the
job opens it again if it isn't deleted.

**Bounded.** At most 3 backups per operation, counted from its saved holds
(`operation_ref`, a new nullable column), so a restart can't take a fourth.
At most 3 operations' holds waiting or running at once, instance-wide, from
the larger of the jobs and the open holds. One Empty trash per site and one
delete per form at a time (Oban `unique`); a second request is told it is
already in progress. One shared 2-hour wait for all of an operation's
backups, so the job stays inside `Oban.Lifeline`'s 3 hours with the claim
and the deletion (`timeout/1` is 150 minutes).

**A hold the job won't claim ends refused.** A new transition, `:refuse`,
moves a `:ready` hold to `:abandoned`, records `refused:<kind>` in its
`error` and queues its `.keep`'s removal, as `:abandon` does. Only the
`:backups` system actor may call it, and only this job holds a hold's
operation, so a refused hold's operation never started. It reuses
`:abandoned` rather than adding a status: the column is a `KnownAtom`, and a
release before this one would hold a row with an unknown status forever,
`.keep` included, through a rolling deploy or a rollback.

**A failed backup blocks**, with `Before.describe/1`'s sentence on the
page, unless `BACKUP_BEFORE_ALLOW_FAILURE` names the operation or is `all`.
So does a claim that couldn't make its `.keep` once its tries are spent.
`BACKUP_BEFORE_EMPTY_TRASH=false` or `BACKUP_BEFORE_DELETE_FORM=false` turns
the backup off for that operation; it then runs at once with a warning.

## Rejected

- **Waiting in the LiveView.** The page can close, and `claim/2` can't run
  there.
- **Retrying the job.** A second attempt is exactly what a restored dump
  would run.
- **A `:refused` status.** See above: older releases would hold the row and
  its `.keep` forever.
- **A 202 from the APIs.** Neither operation has an API path: the hard purge
  was never exposed, an API `DELETE` of content is a soft delete, and forms
  have no JSON:API, GraphQL or MCP surface. There is nothing to gate yet.
- **Backing up before a plugin install.** A plugin is installed by rebuilding
  and deploying, and the boot's pre-migrate backup (ADR 0098) covers that.

## Consequences

- Empty trash and deleting a form with submissions no longer happen when
  the button is pressed. The page says the operation waits for a backup,
  and says how it ended.
- A form being deleted stops taking submissions from the request until it is
  deleted or the job gives up. A job killed before its own end ran (a
  deploy, its time limit) gives up nothing itself; since #3840 the hold
  sweep finds it (every end stamps the job's meta `settled`, and each
  deletion `started` first) and reopens the form as the admin who asked,
  unless the deletion started, the form changed since, another delete of it
  is queued, or that admin no longer may. A restored dump whose job is
  `executing` therefore reopens the form only for an admin `RestoreHold`
  doesn't hold. A `:running` hold whose job was killed becomes
  `operation_failed` (`swept:killed`) at once rather than after 24 hours.
- A delete request and every reopen of its form (the job's own, the sweep's)
  take one Postgres advisory lock per form (#3852). A request that finds the
  form closed by a killed delete no sweep has handled records `was_active`
  from it, so the form still opens again if the second delete doesn't
  happen. Jobs that can't be read refuse the request and put off the reopen.
- The per-item **Purge** button and the nightly trash purge still delete
  without a backup.
- A refused hold's backup ages out like any other once its `.keep` is gone.

## When to revisit

When an operation needs more than one attempt, when either operation gets
an API path, or when a backup routinely takes longer than 2 hours.
