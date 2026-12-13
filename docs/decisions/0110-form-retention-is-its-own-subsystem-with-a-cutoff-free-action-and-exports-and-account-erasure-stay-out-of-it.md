# 0110. Form retention is its own subsystem with a cutoff-free action, and neither exports nor account erasure are wired into it

- **Status** — accepted (2026-12-12).
- **References** — [#2265](https://github.com/The-Verscienta/kiln_cms/issues/2265)
  (form entry retention and erasure; what shipped is
  [#3810](https://github.com/The-Verscienta/kiln_cms/pull/3810)), and
  [#3813](https://github.com/The-Verscienta/kiln_cms/issues/3813), whose item
  10 asked for this record. The owner decided on 2026-12-12 to build neither
  an automatic export before deletion nor account-erasure wiring.
- **Changelog** — the unreleased section's form retention entries.

## The problem

Kiln deletes form entries a set number of days after they arrive: each
form's own `retention_days`, else the site default
(`KilnCMS.CMS.FormRetentionSettings`), else never
(`KilnCMS.Forms.Retention`). Three questions came up while building it,
and each has an obvious answer that is wrong for Kiln:

1. **How the deleting is wired.** Kiln already prunes spam with an AshOban
   trigger on `FormSubmission` (`:prune_spam`), and the obvious move is a
   second trigger, or an `expires_at` column the job compares with `now()`.
2. **What happens to the data before it goes.** The obvious kindness is an
   automatic CSV export, so nothing is lost by surprise.
3. **What erasing a user account does to form entries.** The obvious
   answer is to erase every entry that holds the account's address.

## Decision

1. **Retention is its own subsystem, `:form_retention`, running one generic
   action that takes no cutoff.** `FormSubmission`'s `:prune_expired` takes
   only a `form_id`. It reads the form as the caller, works out the days
   itself from the form and the site default, and deletes what is due
   (`KilnCMS.CMS.FormSubmission.PruneExpired`). `KilnCMS.Forms.RetentionWorker`
   runs it daily for every form of every site as the system actor
   `SystemActor.resolve(:form_retention)`, which the policies admit to that
   action alone, to listing and reading forms, and to reading the site
   default. It can't read, list or count an entry, and it can't delete one
   that the form's own setting doesn't make due. An admin may run the same
   action, and gets the same answer. Since #3813 the action deletes in
   batches of 1,000, each batch its own transaction, and records one
   `form_entries_deleted` event per form per run with the sum.

2. **No automatic export before deletion.** The guides and the form
   settings tell an admin to click **Export CSV** first. Kiln never writes
   one by itself.

3. **Erasing an account doesn't touch form entries.** The per-site tool,
   **Forms → Form settings → Erase a visitor's entries**
   (`FormSubmission` `:erase_by_email`), handles an erasure request, site by
   site, by an admin of that site.

## Rejected

- **A cutoff argument** (`prune(form_id, before: datetime)`). Then the
  caller decides what is due, and the system actor's grant becomes "delete
  any entry of any age". Without the argument, a stolen or misused grant can
  only do early what the form's setting would do anyway.

- **An AshOban trigger per row**, like `:prune_spam`. Its `where` has to say
  "older than this form's days, or the site's when the form has none", a
  join through `forms` and `form_retention_settings`, and the scheduler
  enqueues one job per due row. The first run after a site picks 90 days
  for years of entries would queue every one of them. A trigger also runs
  through `FormSubmission`'s `AshOban.Checks.AshObanInteraction` bypass, which
  admits any trigger to any action. A named subsystem admitted to one
  action is narrower than that bypass. `:prune_spam` keeps its trigger: its
  rule is one constant, and spam is a small fraction of entries.

- **A stored `expires_at` on each entry.** The rule would then live in two
  places, the setting and every row. Changing a form's retention, or the
  site default that many forms follow, would mean rewriting the column on
  every affected row, in the same transaction as the setting or with a
  window where the two disagree. Reading the rule at prune time makes a
  changed setting apply on the next run, and the Entries tab works the date
  out the same way (`Retention.deletes_at/2`). It would also need a
  migration, plus a backfill for every existing entry.

- **One `DELETE` per form**, as #3810 shipped it. A first run over years of
  entries could outlast the Repo timeout, roll everything back, and fail
  the same way every day with only a log warning. With batches, every
  committed batch stays deleted when a later one fails.

- **An automatic CSV export before deletion.** A stored export is one more
  copy of visitors' data, in a new place. It would need its own retention
  (or it becomes the "forever" that retention exists to end), its own
  erasure (an erasure request would have to reach into old exports), and
  its own access control (who may download a file of every entry a form
  ever lost, and from where). Mailing it out instead puts the data in
  inboxes Kiln can't erase. An admin who wants a copy exports one on
  purpose and becomes responsible for it.

- **Erasing a user's form entries with their account.** Entries aren't
  linked to accounts: a visitor fills in a form without signing in, and the
  only link is an address typed into a field. Matching an erased account's
  address across sites would delete entries other sites hold, whose admins
  never received the request. That crosses tenancy: an erasure of an
  account on one site would act on another site's visitor data. It also
  crosses authority, since whoever erases the account isn't an admin of
  every site that holds entries. Someone who typed the same address isn't
  necessarily the account holder either. The per-site tool keeps the
  decision with the site that holds the data and records it in that site's
  security log.

## Consequences

- An entry goes at the first run on or after its date, so up to a day late,
  and never while `KILN_FORM_RETENTION_CRON` is off. The console then hides
  each entry's "Deleted on" date and says the job is off (#3813).
- Batches commit before the event is written. A node that dies between
  batches, or an event that fails to write, leaves those batches deleted
  without their `form_entries_deleted` event (the second is logged as a
  warning with the count). The next run records only what it deletes
  itself.
- The first run after a retention is set deletes the whole backlog older
  than it. The guides say so and point at **Export CSV**.
- A data-subject request that spans sites is answered site by site:
  [Data flows](../data-flows.md) lists what erasure reaches and what it
  doesn't.
