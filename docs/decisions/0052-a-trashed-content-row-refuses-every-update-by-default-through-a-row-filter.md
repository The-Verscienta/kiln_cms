# 0052. A trashed content row refuses every update by default, through a row filter

- **Status** — accepted (2026-11-13), recording the rule #2528 shipped
  (merged 2026-11-09). It is written after the fact, so it argues against the
  code as it is now, which includes the two backfill exemptions #2533 added.
  Amended 2026-12-11 by #2530, which gave overlays an opt-out at the action,
  and 2026-12-15 by #2891, which settled `MediaItem`: its two editor writes
  refuse a trashed row too. Amended 2026-12-24 by #3900, which closed the ways
  tags still reached a trashed media item, and by #3901, which corrected what
  the APIs answer in the race and gave `TypeDefinition`'s `:restore` its
  filter, and by #4030, which made a live document that changed during an API
  request a conflict instead of not-found.
- **References** — [#2332](https://github.com/The-Verscienta/kiln_cms/issues/2332)
  and [#2528](https://github.com/The-Verscienta/kiln_cms/pull/2528), which
  built it; [#2534](https://github.com/The-Verscienta/kiln_cms/issues/2534),
  which asked for this record; #2533 for the backfill exemptions; #2621 for
  `:set_next_occurrence`; [#2530](https://github.com/The-Verscienta/kiln_cms/issues/2530)
  for the overlay opt-out; [#2891](https://github.com/The-Verscienta/kiln_cms/issues/2891)
  for media.
- **Changelog** — [1.9.0](../changelog/v1.9.0.md#trashed-row-update-actions-refuse)
  (Changed), with the [Fixed entry](../changelog/v1.9.0.md#trashed-row-updates-refused)
  for the bug.

## The problem

Trashing a page, post or entry is a soft delete. AshArchival stamps
`archived_at`, and its read preparation hides the row from every ordinary
read. It does nothing for update actions. Anything that loaded the record
before the trash still holds the struct, and an update built from that struct
wrote straight into the trashed row: a colleague's autosave, Save, Mark
reviewed, a version restore, a held oEmbed refresh. **Publish changes** on a
trashed live page fired its artifacts again and sent an `updated` webhook
after the `deleted` one, so a page in the trash was back on the site.

## Decision

Every update action on a content resource refuses a trashed row unless it is
named as an exemption. `KilnCMS.CMS.Changes.RefuseTrashed` is registered once,
`on: [:update]`, in the `changes` block that `use KilnCMS.CMS.Content`
generates. It applies to Page, Post, Entry and every dynamic or overlay type,
and to any update action added later. It adds a filter on the row,
`is_nil(archived_at)`, to the `UPDATE` (`Ash.Changeset.filter/2`), the same
compare-and-swap the workflow transitions use for their states. When the row
is trashed, the write matches nothing and raises
`Ash.Error.Changes.StaleRecord`, and nothing after it runs: no artifacts, no
webhook, no job. The editors read that error as "moved to the trash or
deleted". Over the APIs, a write caught in the race answers not-found: a
`404` with code `not_found` on JSON:API, and a null `result` with an error of
the same code on GraphQL. That is also the answer for a row trashed before the
request's own read, which finds nothing. In the race the read did find the
row, but both APIs run an update as a bulk update, and Ash's stream strategy
drops a record whose `UPDATE` matched nothing instead of raising, so the route
is left with no record (#3901; until then this record said `409`).

*Amended 2026-12-24 (#4030):* that is the answer for a trashed row only. A live
document that someone saved, or moved to another workflow state, between the
request's read and its write used to answer not-found too, because the same
bulk update dropped it. It is now a `409` with code `conflict` on JSON:API and
an error with that code on GraphQL. `KilnCMS.CMS.Changes.ReportWriteConflict`,
on `:update` and the four routed transitions, tests the action's row filter
under a lock before the `UPDATE`, and reports the conflict only when the caller
can still read the document. The archival preparation hides a trashed row from
that read, so the trash stays not-found, whatever else changed, and so does a
document the caller may no longer read. A `StaleRecord` reaches an
API client as a `409` with code `invalid_state_transition`
(`KilnCMSWeb.AshStateMachineErrors`) only where something other than that
`UPDATE` raises it. For content that is a version restore, which is not a bulk
update, and a first value for a custom field whose definition is being changed.
`KilnCMSWeb.WriteApiTest` and `KilnCMSWeb.WriteConflictTest` pin the answers.

*Amended 2026-12-26 (#4070):* the same holds over MCP. A content tool
(`update_*`, `submit_*_for_review`, `save_*_working_copy`) that loses a race on
a live document answers with a tool error that says so, and one that meets a
trashed, deleted or unreadable document answers "could not be found", as for an
unknown id. `:save_working_copy` carries `ReportWriteConflict` for this. Its
filter on the published state also misses a document that was never published,
so `KilnCMS.CMS.Validations.McpWorkingCopyPublished` refuses that one first.
`KilnCMSWeb.McpWriteConflictTest` pins these.

## Rejected

- **A validation.** A validation judges the struct the caller holds, which
  was loaded before the trash. That stale read is the race, so a validation
  would pass the very writes this exists to stop.
- **A policy.** It would judge the same held struct. It would also be skipped
  wherever policies are: `authorize?: false` callers and the AshOban bypass,
  which runs the scheduled transitions. And the refusal would be a `403`,
  which tells a client it lacks permission. The row filter gives the answer
  every other lost race gets.
- **A database trigger.** Postgres sees an `UPDATE`, not the Ash action, so a
  trigger cannot tell `:restore` from `:autosave`. It would also be SQL that
  `mix ash.codegen` does not generate, in a repository whose migrations are
  never hand-written.
- **Opt-in per action.** The next update action someone adds would write into
  the trash until somebody remembered. A default that refuses fails safe, and
  an exemption is a decision someone has to write down.

## How an action earns an exemption

An exemption is for a core action that must write trashed rows on purpose.
It is listed in `@exempt` in `KilnCMS.CMS.Changes.RefuseTrashed`, with the
reason in that module's moduledoc, and the exact list is pinned by
`test/kiln_cms/cms/trashed_row_guard_test.exs`, which also checks that every
other update action carries the filter. Today there are four
(`RefuseTrashed.exempt_actions/0`):

- `:restore`, whose purpose is to take a row out of the trash. It carries the
  opposite filter, so a second restore of a held struct is refused.
- `:clear_reference_target`, which a purge runs on every referrer of the
  purged record, trashed ones included, so that a referrer restored later
  does not name a record that no longer exists.
- `:convert_custom_field` and `:resnapshot_media`, the writes behind
  `mix kiln.fields.convert` and `mix kiln.media.resnapshot`. Both walk the
  trash too (#2533), so a row trashed before a contract step and restored
  after it comes back in the new shape.

An exempt write that can fire must not fire a trashed row, and must judge
that on a row nobody can trash in between. `:convert_custom_field` and
`:resnapshot_media` decide on the row their `UPDATE` returned:
`KilnCMS.CMS.Changes.FireArtifacts` with `skip_trashed: true` fires only a row
that is out of the trash. `:clear_reference_target` gates `FireArtifacts` and
`NotifyWebhooks` on the struct instead (`attribute_equals(:archived_at, nil)`),
which is safe only because `KilnCMS.CMS.ContentLinks.TargetDelete` read that
struct inside the purge's transaction.

Writing a trashed row is not a reason on its own. `:set_next_occurrence` is
not exempt: the value it writes is relative to the clock, so it would be
stale again by the time the row was restored. `:restore` recomputes it
instead (#2621).

## Consequences

- **Overlays opt out at the action (#2530).** An update action an overlay
  adds to its own content type is refused on a trashed row like any other,
  unless its own `change` list carries
  `KilnCMS.CMS.Changes.AllowTrashedWrites` with a `:reason`. The marker is
  read off the action definition, never off what the caller passes, so it is
  still a decision written down where the action is, not an option a caller
  can set. It is for overlays only: core's exemptions stay in `@exempt`, and
  `trashed_row_guard_test.exs` fails if a core action carries the marker.
  Rejected for it: a context key or argument (any caller could set it), and
  a `use KilnCMS.CMS.Content, trashed_writes: [...]` option (it names the
  action away from where the action is written, and cannot check at the
  `use` that the action exists).
- **One gap.** A bulk update run with the stream strategy whose changeset
  changes nothing returns the record without consulting the filter, so a
  no-op bulk write on a trashed row is not reported as refused. It writes
  none of the row's own columns, but an action that manages a relationship
  (tags) would still write that, found with #2891. No core action does: each
  one that manages a relationship always changes a column (#3900), content's
  through `optimistic_lock` and `MediaItem`'s through
  `KilnCMS.CMS.Changes.TouchOnManagedArguments`, and
  `trashed_row_guard_test.exs` checks it. An overlay's own action that manages
  a relationship needs one of the two.
- **The rule covers content, and media's editor writes.** Two other
  resources are soft-deleted with AshArchival, and neither carries the
  change:
  - `KilnCMS.CMS.TypeDefinition` need not. Only admins write it, its
    `:update` writes presentational settings and busts the type registry
    cache, and the registry stops resolving a trashed type. Nothing is fired
    or announced, and a restore brings back the row as last saved. Its
    `:restore` does carry the opposite filter, as content's and media's do
    (#3901): restoring a type that is not in the trash is a `StaleRecord`.
  - `KilnCMS.CMS.MediaItem` refuses a trashed row in its two editor writes,
    `:update` and `:update_metadata` ([#2891](https://github.com/The-Verscienta/kiln_cms/issues/2891)).
    Each carries the same row filter, `is_nil(archived_at)`, written on the
    action, as `:restore`'s opposite filter is, rather than registered for
    every media update the way `RefuseTrashed` is for content: the system
    writes below are left as they were. Before, a media
    library drawer opened before someone trashed the item still saved: it
    reported *Saved details.*, and a changed alt text fired the published
    documents that use the item again
    (`KilnCMS.CMS.Changes.RefireMediaReferrers`). Now the write is a
    `StaleRecord`, nothing after it runs, and the drawer says *This item
    was moved to the trash or deleted.* Over JSON:API (`PATCH
    /api/json/media-items/:id`) and GraphQL (`updateMediaItem`) the race
    answers not-found, as it does for content. A write that carries only
    tag arguments answers the same (#3900): both actions stamp
    `updated_at` when a tag argument is supplied, so the filtered `UPDATE`
    runs. `KilnCMS.Media.Bulk`, which writes the library's bulk tags straight
    to the join, reads and locks the live items first and counts the others
    as failed. `:restore` and `:purge` keep their opposite filter. The
    system writes (`:record_processing`, `:release_quarantine`,
    `:increment_downloads`, `:adopt_into_image_backend`) are a separate
    matter and carry no filter: the media workers load the item through the
    ordinary read, so whether a trashed item is processed at all is decided
    there.

See [Trash and restore](../trash.md) for what trashing does, and
[the overlay contract](../overlay-contract.md) for what it means for an
overlay's actions.
