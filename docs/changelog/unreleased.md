# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="refire-change-while-running"></a>

- **A change made while a referrer's re-fire runs is no longer dropped (#3675), and the re-fire wave's bound is tested in the production report's shape (#3674).** #3360 took `:executing` out of the unique states of the workers that read the live row, and kept it on `RefireWorker` for fear of loosening the wave bound #3632 had just added. With it there, a target that changed again while one of its referrers was being re-fired queued nothing: the new job counted as a duplicate of the running one, which had read the target before the change, so the referrer kept the older expansion until something changed it again. v1.15.0 shipped this as a known issue.
  - **The new job is queued and waits.** `RefireWorker`'s unique states are now `:scheduled`, `:available`, `:retryable` and `:suspended`, and the job calls `KilnCMS.Jobs.OneAtATime.wait_turn/3` before it fires. A job for a document whose re-fire is running snoozes, costing no attempt, until that one finishes. While it waits it sits in `:scheduled`, so it absorbs every further enqueue: one re-fire runs and at most one waits per document.
  - **Pass-through and must-fire jobs take turns as well.** They stay apart in the unique key (`"through"`, from #3632), but both write the document's artifacts, so they wait for each other by `[:org_id, :type, :id]`. `OneAtATime.wait_turn/3` takes a `keys:` option for that; every other worker keeps its unique keys.
  - **The wave stays bounded.** The extra job exists only because a target fired while the document ran, so it adds at most one fire per target fire. A second fire of a document nothing changed for comes out the same and stops there, and the hop cap still applies, since the job carries the path it came by. A new test runs a complete graph of eight pages that reference each other, every artifact stale, the queue an hour behind, and a target changing under each document's first re-fire. Every document runs again after that change, and the wave ends after 23 runs, none of a document more than three times (the test allows twice the page count, where the routes of up to four hops between two pages number in the hundreds).
  - **Upgrade.** No migration, no API change; rolling the pin back is safe. Jobs queued by an older release run unchanged.

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.
