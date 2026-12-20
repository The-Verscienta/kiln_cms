# 0120. A save that gives a custom field its first value shares a lock with that field's rename, and is refused, not moved

- **Status**: accepted (2026-12-20)
- **References**: [#3875](https://github.com/The-Verscienta/kiln_cms/issues/3875),
  [#3876](https://github.com/The-Verscienta/kiln_cms/issues/3876), follow-ups of
  [#3372](https://github.com/The-Verscienta/kiln_cms/issues/3372);
  [ADR 0065](0065-a-flexible-field-keeps-its-mixed-items-inline-and-its-item-types-are-field-definitions.md)
  (the item-type window this closes).
- **Changelog**: the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Fixed.

## The problem

Renaming, reshaping (flipping `multiple`) or deleting a custom field rewrites
the records that hold a value under its key, in the field change's own
transaction (`KilnCMS.CMS.Changes.SyncFieldValues`). A record that already holds
the key is safe: the rewrite locks it and moves its `lock_version`, so a save
built from the older record is refused.

A record that does **not** hold the key is invisible to the rewrite. A save that
stored the field's first value there while the rename ran committed it under a
key no field declares, and the next write dropped it. Nobody was told.

The same gap let a save add an item of a flexible field's item type while that
type was being deleted.

## Decision

**1. Only a save that introduces a value takes the lock.**
`KilnCMS.CMS.FieldValueLock` compares what the write stores with what the record
and its pending draft hold. A field introduces a value when it had none, or when
it is a group, a flexible field or a reference with link fields whose value
changed, since a first sub-field value is a new key inside an old one. Creating
a record introduces every field it stores.

**2. Saves share the lock, and a field change takes it alone.** It is a Postgres
advisory lock per field. Saves never wait for each other. A save that meets a
field change waits for it. A field change that meets a save waits for the save,
then moves its value with the rest.

**3. The definition is read again in a later statement.** Under READ COMMITTED a
statement sees what had committed when it started, and the lock may be granted
after that. The write goes on only if the field still has the name, the parent
and the `multiple` it was built from. A new label, or a new field beside it,
doesn't matter.

**4. A mismatch is refused.** An update fails as a stale record, the conflict the
editor already keeps its text through. A create fails with an error on
`custom_fields` that asks to save again. So does a write that has waited ten
seconds in all, however many fields it introduces.

**5. A publish, an unpublish and an archive are not refused for this.** They have
to happen. They lock the record, take its custom fields as they are now, and
read the definitions after that (`Changes.RefreshCustomFields`,
`Changes.FoldWorkingCopy`). The only values they introduce are computed ones and
defaults; one whose field is being changed right then is left out, and the next
save fills it in.

**6. A write that may already hold a record only tries the lock.** That is a
version restore, a write of several records at once, and any write inside a
transaction its caller opened. Waiting there could make two writers wait for
each other, so a field change in progress refuses the write at once, or for a
transition leaves the value out.

**7. There is one lock order**: definition rows, field locks, locks on unique
values, content rows, edges. A transaction that changes several fields calls
`FieldValueLock.lock_fields/2` before its first write, as the field import and
`JoinGraduation.retire/2` do.

## What it costs

A save that introduces nothing (a title edit, an edit to a value that is already
set) runs no extra query. One that introduces values runs two, however many
fields are new, and more only when it has to wait.

Someone who types a field's first value while an admin renames that field has to
reload and enter it again. #3875 named the value surviving, or moving to the new
key, as the outcome to aim for; for a save that arrives during the rename this
record settles for a refusal the person sees.

Two rings remain, and Postgres ends them by aborting one side:

- `JoinGraduation.retire/2` locks the whole `content_links` table after the field
  locks. A save that changes references a record already holds locks the record
  first and writes its edges after. Whichever is aborted has written nothing and
  can be run again.
- An unpublish or archive that folds a pending draft in takes the locks on unique
  values with its record already locked, so it can meet a save of the same unique
  value to the same record.

The lock works only between nodes that take it. During a rolling deploy, a node
on the previous release neither takes it nor waits for it.

A new action that builds `custom_fields` in its changes has to declare
`Changes.GuardNewFieldValues` after the change that builds them. A test in
`test/kiln_cms/cms/field_value_lock_test.exs` checks core's content actions.

## Rejected

- **Moving the value to the new key instead of refusing.** The write was checked
  against the old definition: its type, rules and conditions. Moving it means
  checking the whole write again against fields its author never saw, and after a
  delete there is nowhere to move it.
- **One lock per content type.** Every save with custom fields would take it, and
  a rename would hold up saves that have nothing to do with the renamed field.
- **Lock and check in one statement.** The check would read the definitions as
  they were before the wait, which is the case it exists to catch.
- **A `lock_timeout` for the limit.** It starts again at every lock, so a save of
  several fields could wait ten seconds for each.
- **Documenting the gap as accepted.** The loss was silent, and the person who
  typed the value had no way to notice.
