# Trash and restore

Deleting a page, post or entry in Kiln moves it to the **trash**: a soft
delete that takes it out of the content list, the API and the live site, but
keeps the row. An admin can bring it back from the Trash page until the
nightly purge removes it for good, 30 days after it was trashed by default.

Only an **admin** can move content to the trash, restore it or delete it
permanently. The document's state doesn't matter: a draft, a page in review
and a live page are trashed the same way. Editors and viewers are not offered
any of the controls below, and a request that bypasses the screen is refused
by the same policy.

## Move a document to the trash

There are three places to do it. All three run the same soft delete.

### From the content list

1. Open the content list (`/editor`) and find the document.
2. Click the row's **⋯** button (*More actions*, shown on hover or focus).
   The row menu opens.
3. Click **Move to trash**, the last item, below a divider and in red.
4. Kiln asks to confirm: *Move “Title” to trash? Admins can restore it
   from Trash for 30 days.* For a published document the dialog adds that it
   comes off the live site now, and that restoring it puts it back on the
   site. Click **Move to trash**, or **Cancel** to leave it where it is.
5. The row leaves the list and the flash reads *Moved “Title” to trash.* If the
   row was ticked for a bulk action, it drops out of the selection; the rest of
   the selection stays.

### From the editor

1. Open the document in the editor.
2. In the inspector rail, choose the **Settings** tab and scroll to the
   **Trash** section at the end. Its note says what trashing this document
   will do.
3. Click **Move to trash** and confirm in the same dialog as above.
4. Kiln saves any edit still waiting for autosave first, so the copy in the
   trash is the one you were looking at. It then trashes the document and
   takes you back to the content list with *Moved “Title” to trash.* If that
   save fails, nothing is trashed and you stay in the editor (see below).

The editor only saves what autosave would have saved. On a published
document, changes to anything but the title and body (the Settings tab, the
category, tags, the featured image) wait for **Save draft**. While any of them
is unsaved, **Move to trash** is refused with *Save your changes before
changing this content's state.*, nothing is trashed, and your changes stay on
screen. Click **Save draft**, then **Move to trash** again, and the trashed
copy keeps them for a restore (#2336).

An admin also sees a **Restore from Trash** link in the same **Trash**
section, under **Move to trash**. It opens the Trash page (`/editor/trash`;
see [Restore a document](#restore-a-document)). The link is drawn only for
someone the restore policy allows, which today is the same admins who may
trash (#2336).

### Several at once

1. In the content list, tick the rows to remove. The bulk bar appears in the
   list header.
2. Click **Delete**. A confirmation strip appears: *Move N selected item(s) to
   trash? Admins can restore them from Trash for 30 days.* The number of days
   is the configured retention period, as in the single-document dialog
   (#2335).
3. Click **Delete** in the strip. The flash says how many moved and how many
   were skipped, for example *Moved 3 item(s) to trash, 1 skipped*. A ticked
   row that someone else trashed or deleted after your list loaded is counted
   apart, *Moved 2 item(s) to trash, 1 no longer exists*, and the run carries
   on with the rows that remain.

## Restore a document

1. Open **Trash** (`/editor/trash`, listed under *Organization* in the
   console). Trashed documents of every content type on this site are listed,
   most recently trashed first.
2. Click **Restore** on the row. The flash reads *Restored.*

The document comes back in the state it was trashed in. A published document
goes straight back on the live site: its rendered pages are rebuilt and the
search index picks it up again. A draft comes back as a draft.

It also comes back with every field conversion (`mix kiln.fields.convert`)
and media snapshot refresh (`mix kiln.media.resnapshot`) an operator ran
while it was in the trash: both tasks process trashed documents too
(#2533), so a field deleted in the meantime does not take the document's
values with it. Two other background passes still skip the trash: the
daily refresh of date-based computed fields, which the next save or daily
run catches up, and the recompute of events' next dates
(`mix kiln.occurrences.backfill`). An event's next date doesn't wait for that
pass: restoring an event recomputes its next occurrence from its schedule and
the current time, so a published event takes its right place in the "what's on"
listing straight away (#2621).

A trashed draft is never published by its schedule. If its **Scheduled
publish at** time passed while it was in the trash, restoring it publishes it
on the scheduler's next run, within about a minute. A trashed document can't
be edited, so the date can't be cleared beforehand: if it should not go live,
unpublish it once it has.

### Children of a trashed document

Trashing a document leaves its children as they are, published or not, and
they still point at the trashed parent, so restoring the parent puts them
back underneath it. Meanwhile the structure page shows them on their own:

1. In the content list (`/editor`), pick one content type in the type filter
   and click **Structure**. The page at `/editor/structure/<type>` opens.
2. A document whose parent is in the trash (or is one you can't read) is drawn
   at the top level with a **Parent unavailable** badge. Its own children
   stay beneath it.
3. To make it top-level for good, click its **Outdent** button (the left
   arrow), or drag it to a new place at the top level. Restoring the old
   parent from the trash then no longer puts it back underneath.
4. To leave it where it is until the parent comes back, don't move it.
   Dragging other rows around it, or swapping it with the row next to it,
   changes only the order and keeps its link to the trashed parent.

Indenting a badged document nests it under the row above it, as for any
other. You can also nest a document *under* a badged one, or under anything
beneath it, with its **Indent** button or the content editor's **Parent**
picker, where these documents are listed under **Parent in the trash**. Trashed
parents still count toward the depth limit (five levels), as they would after
a restore, so the indent button is off under a badged row that already sits at
the limit. A document can't be placed directly under a trashed one. Above a
badged document the editor's breadcrumb shows **Parent unavailable**, and a
child's `[ancestors]` path keeps the trashed parent's segment, so its URL does
not change while the parent is in the trash. Before 1.13 these documents and
everything beneath them were missing from the structure page altogether
(#2760), and nothing could be nested under them until #3378.

Restoring a document doesn't check the depth limit again, and doesn't need to:
it counted while it was in the trash, so there is still room for it. Two kinds
of tree can still come back deeper than five levels: one nested that deep before
1.16.1, when trashed documents didn't count, and one where the trashed document
was changed to another type than its parent's before Kiln
[refused that](extending-content.md#change-the-type-of-an-entry) (#4028). The documents in it stay readable and editable, and moving
one of them applies the limit again (#3891).

## Delete permanently

On the Trash page, **Delete permanently** removes one document and **Empty
trash** removes everything in the list; both ask first and cannot be undone.
Without either, a nightly job (03:00 UTC) purges anything that has been in the
trash longer than the retention period. A document that a reference field set
to keep linked records from being deleted (`on_target_delete: :restrict`)
still points at is never purged; it stays in the trash until the link is
removed ([extending-content.md](extending-content.md)).

Only a document that is still in the trash can be deleted permanently. If
another admin restores it after your Trash page loaded, your **Delete
permanently** is refused and the document stays on the site, rather than
being hard-deleted while live. **Empty trash** reads the trash afresh as it
goes, so a document restored or deleted by someone else while it runs is not
counted as deleted or as skipped.

**Empty trash backs up the database first** (#2228). After you confirm, the
page says *Emptying the trash after a backup. This page updates when it's
done; you can leave it.*, and a banner shows *Empty trash is waiting for a
backup of the database…* until the backup is ready, then *The backup is
ready. Emptying the trash now…*. The list then reloads with the counts. If
the backup fails, nothing is deleted and the page says *The trash was not
emptied:* with the reason. Only what was in the trash before the backup
started is deleted. **Delete permanently** on one document and the nightly
purge take no backup. The settings, limits and what an operator sees are in
[Backups before an editor operation](backups.md#backups-before-an-editor-operation).

The media library's trash (**Media**, then **Trash**, admins only) works the
same way: **Delete permanently** removes a file that is still in the trash,
along with its stored original, variants and cached transforms. This is the
only place a media file is deleted permanently: the developer admin
(AshAdmin, `/admin` with `dev_routes` on) offers only the soft delete for
media (#3295). For a gated
file (one with an audience other than public), or an upload trashed while
Kiln still held it for its metadata strip, the original is in private
storage, and that goes too (#3067). If that last delete fails, the file is
still reported as deleted and the error log names the stored file to remove
by hand, and the store it is in ([Orphaned private blobs](media-pipeline.md#orphaned-private-blobs-no-sweep-by-design)).
If someone restored the file after your list loaded, the file and everything
stored for it stay, including a file that was trashed while its upload was still being
processed. **Restore** there likewise acts only on a file still in the
trash. Either way, a refused click says what happened (see
[What can go wrong](#what-can-go-wrong)) and the trash list reloads.

A file trashed before Kiln finished processing it is not processed while it is
in the trash. After a restore, an image without its smaller sizes, a video
without its poster, or an audio or video upload still held for its metadata
strip is picked up by the hourly sweep, not at once: see
[Trashed before it was processed](media-pipeline.md#trashed-before-it-was-processed).

## What can go wrong

- *You don't have permission to do that.* The trash was asked for by someone
  the policy refuses, usually because their role changed after the page
  loaded. Nothing was written.
- *Couldn't move that to trash. It may already be gone.* (content list) The
  document was trashed or deleted by someone else since the list loaded, or
  belongs to another site.
- *That content no longer exists. Someone else may have moved it to trash or
  deleted it.* (content list) You clicked a row action (**Publish** or
  **Approve**, **Submit for review**, **Return**, **Unpublish**, **Unarchive**
  or **Confirm date**) on
  a document someone else trashed or deleted after your list loaded. Nothing
  was written; the row drops out of your selection and the list reloads
  without it. Before 1.13 the list crashed and reloaded with no message
  (#2781).
- *Couldn't save your latest changes — fix the errors below, then try again.*
  (editor) An edit waiting for autosave failed validation, so the trash did not
  run. Fix the field it points to, or undo the edit, and try again.
- *Save your changes before changing this content's state.* (editor) The
  document has edits that autosave doesn't cover: unsaved changes outside the
  title and body of a published document, any edit to a document in review or
  archived (neither autosaves), or the editor is showing a save conflict. Save
  the edits with **Save draft** (or reload after a conflict) and try again.
  Nothing was trashed.
- *Someone else already moved this to the trash or deleted it.* (editor) You
  clicked **Move to trash** on a document someone had already trashed or
  deleted since you opened it, including from the editor's own "moved to the
  trash" state. Nothing more was done, and the editor takes you back to the
  content list.
- *This content was moved to the trash or deleted.* (any editor) Someone
  trashed or permanently deleted the document while you had it open. See
  [If someone is still editing it](#if-someone-is-still-editing-it).
- *This content was restored from the trash.* (any editor) The document came
  back while your editor still showed it as trashed. Saving stays paused until
  you reload; see
  [If it is restored while you have it open](#if-it-is-restored-while-you-have-it-open).
- *Someone else already restored that item.* (Trash page) You clicked
  **Restore** or **Delete permanently** on a document another admin restored
  after your Trash page loaded. Nothing more was done: a second restore would
  rebuild its pages and send `restored` twice, and a permanent delete would
  remove a live document. The list reloads without the row, and the
  document is back in the content list.
- *That item is no longer in the trash — someone permanently deleted it.*
  (Trash page) Another admin, or the nightly purge, deleted the document for
  good after your Trash page loaded. The list reloads without the row.
- *Couldn't restore that item.* or *Couldn't delete that item.* (Trash page)
  The action was refused for another reason, and the row stays in the list.
  Usually your role changed after the page loaded. For a restore, another
  document may now hold a value this one has in a field set to be unique.
  Delete permanently on a document that a "Don't allow it" reference field
  still links to says which field instead (see
  [Delete permanently](#delete-permanently)).
- *Someone else already restored that item.* (Media, Trash view) You
  clicked **Restore** or **Delete permanently** on a file another admin
  restored after the trash list loaded. Nothing more was done: the file is
  back in the library with all its stored files. The trash list reloads
  without the row.
- *That item is no longer in the trash — someone permanently deleted it.*
  (Media, Trash view) You clicked **Restore** or **Delete permanently** on a
  file another admin deleted for good after the trash list loaded. The trash
  list reloads without the row.
- *You don't have permission to restore media.* or *You don't have
  permission to delete media.* (Media, Trash view) The policy refused you,
  usually because you are no longer an admin of the site. Nothing was
  written, and the row stays in the list.
- *Couldn't restore that item.* or *Couldn't delete that item.* (Media,
  Trash view) The action failed for another reason. Nothing was written, and
  the row stays in the list.
- *This item was moved to the trash or deleted.* (Media, an item's details
  panel) You saved its details, changed its tags, set its focal point or
  rotated it after someone else trashed it, or saved, tagged or set the
  focal point after someone deleted it permanently (#2891). A rotate after
  a permanent delete says *Couldn't edit that image.*, since the file is
  already gone.
  Nothing was saved, the panel closes and the library reloads without the
  item. Before, the save went into the trashed item. To keep editing, an
  admin restores it from the media trash first.

## If someone is still editing it

Trashing a document does not close it in other people's editors, but nothing
they do afterwards can write into it (#2332). This holds for the content
editor, the in-context editor, the Presentation console, the API, MCP and
background jobs. A live document trashed under an open editor stays off the
site: **Publish changes** cannot put it back.

Every content editor, in-context editor and Presentation console open on the
document finds out at once, without anyone typing or saving (#2529). It
doesn't matter where the trash or permanent delete happened: another editor's
**Move to trash**, the content list's row menu or bulk **Delete**, the Trash
page, a JSON:API `DELETE` or GraphQL `delete…` mutation, an account removal
that trashes the person's content, or the background jobs that sweep untitled
drafts and purge the trash. When it happens:

1. The flash reads *This content was moved to the trash or deleted.* and a
   banner says *This content was moved to the trash or deleted, so your
   changes can't be saved. Copy anything you need before leaving.* In the
   Presentation console the same message sits above **Save** in the edit pane.
2. The text they typed stays on screen. Autosave stops and **Save** stays
   disabled. The banner offers **Back to content** (the content list) instead
   of **Reload latest**, since there is no saved version to reload.
3. They copy what they need and click **Back to content**. Clicking **Move to
   trash** instead says *Someone else already moved this to the trash or
   deleted it.* and also goes to the content list.

To get the document back, an admin restores it from Trash (see
[Restore a document](#restore-a-document)).

An editor whose notice never arrived still finds out on its next write, as
every editor used to: the document was trashed by a direct database update
rather than through Kiln, or the message was lost between two nodes. An
autosave, **Save**, a workflow button such as **Publish changes** or **Reload
latest** then shows the same message and banner.

### If a record open in a card is trashed

A reference field set to *Let editors edit the related record here* opens a
linked record in a card inside its parent's editor. That card finds out at
once too, when its record is trashed, deleted permanently or restored
somewhere else (#3582):

1. The card's status reads **Moved to the trash or deleted**, and a note in
   the card says *This record was moved to the trash or deleted, so your
   changes to it can't be saved. Copy anything you need before closing it.*
2. The card's fields turn read-only and its **Save** and **Discard changes**
   buttons go away. What was typed into it stays on screen to copy, the title
   included. The card no longer counts as unsaved, so it can be closed, and
   the parent's **Save** no longer waits on it. The parent document itself is
   not affected.
3. If an admin restores the record while the card is still open, the status
   reads **Restored from the trash** and the note says *This record was
   restored from the trash. Reload it to keep editing. Copy anything you
   typed first: Reload replaces it.* Copy what you need, then click **Reload
   this record**: the card reads the record again and can be edited.

The card checks the record again before it changes state, as the editors do,
so a notice it can't confirm does nothing. Cases that still wait for the
card's next save, which then shows **Changed by someone else** (see
[Edit related records in place](extending-content.md#edit-related-records-in-place)):

- a card in a new document that hasn't been saved yet;
- a trash made by a direct database update, or whose notice was lost between
  two nodes.

### If it is restored while you have it open

An editor that is showing the document as trashed notices a restore too, and
turns into an offer to reload:

1. The flash reads *This content was restored from the trash.* and the banner
   (in the Presentation console, the note above **Save**) says *This content
   was restored from the trash. Reload to keep editing. Copy anything you
   typed since it was trashed first: Reload replaces it.*
2. Saving stays paused: autosave doesn't run and **Save** stays disabled.
   Hovering it shows *Reload to keep editing; saving is paused after a
   restore.* The form still holds what was on screen when the document went,
   which may not be what came back, and saving it would overwrite the
   restored document.
3. Copy anything you typed since the trash, then click **Reload latest** (the
   content editor and the in-context editor) or **Reload** (the Presentation
   console). The content editor asks *Reload the latest version? Unsaved
   changes to this document are discarded. Unsaved changes to related records
   are kept.* first. The restored document loads and saving works again.
4. Paste back what you copied.

An editor that never showed the document as trashed (it missed the notice)
doesn't react to the restore.

With the collaborative-editing prototype switched on (`:collab_prototype`,
off in production builds), rich-text blocks also sync through a shared room
that saves to the document on its own, outside the form's autosave. A trash,
a permanent delete or a restore closes that room and drops what it held, so
rich text typed into an editor after the trash doesn't reach the restored
document. After **Reload latest**, the editor joins a new room that starts
from the restored document.

## For operators

- The retention period is `config :kiln_cms, :trash, retention_days: 30`,
  read at compile time: change it in `config/config.exs` and rebuild. Every
  prompt above, the bulk one included since #2335, shows the configured
  number.
- Trashing fires the `<type>.deleted` webhook with a tombstone payload, and
  restoring fires `<type>.restored` (see [webhooks.md](webhooks.md)). Between
  the two, the document sends nothing: no `updated`, `unpublished` or
  `archived` from an editor or job still holding it, no second `deleted` and
  no second `restored`.
- The "moved to the trash" and "restored" notices to open editors travel over
  `Phoenix.PubSub`, the same way collaborative editing's block updates do
  (#2529). On a multi-node deployment an editor hears a trash made on another
  node only if the nodes are clustered (`DNS_CLUSTER_QUERY`). A notice that
  doesn't arrive costs only promptness: the editor finds out on its next
  write, and nothing it writes lands on the trashed document.
- No migration or environment variable is involved.

## For developers

- `KilnCMS.CMS.ContentTypes.can_destroy?/4` asks the destroy policy for one
  record, through the type's generated `can_destroy_<type>?` helper
  (`can_destroy_entry?` for a dynamic type). Pass `tenant:` in the options.
  Use it to decide whether to draw a trash control, and check again in the
  handler that runs the write.

  ```elixir
  ContentTypes.can_destroy?(:page, page, current_user, tenant: org)
  #=> true for an admin of `org`, false for an editor
  ```

- `KilnCMSWeb.ContentTrash` holds the write (`trash/4`, a thin wrapper over
  `ContentTypes.destroy/3`) and the copy both screens use: the confirm prompt,
  the Settings-tab note, the flashes and `retention_days/0`.
- Over the API, the same soft delete is `DELETE` on the record
  ([json-api.md](json-api.md)).
- `KilnCMS.CMS.Changes.BroadcastContentLifecycle` announces
  `{:content_lifecycle, event, id}`, with `event` one of `:trashed`, `:purged`
  or `:restored`, on `KilnCMS.Collab.topic(kind, id)` (#2529). It is attached
  to the `:destroy`, `:sweep_untitled`, `:purge`, `:purge_expired` and
  `:restore` actions of every resource built with `use KilnCMS.CMS.Content`, so every surface that runs those actions
  sends it, once per record, bulk paths included. `kind` is
  `KilnCMS.Firing.Engine.public_type/1`: the compiled type's name (`"page"`),
  or a dynamic entry's type definition name, archived types included. It is
  sent from `after_transaction` through `KilnCMS.AfterCommit.run/1`, so a
  refused or rolled-back write sends nothing.

  The message carries no record. A receiver re-reads the document with its
  own actor and acts on what it finds, which also copes with a trash and a
  restore arriving out of order. To hear it from your own LiveView:

  ```elixir
  if connected?(socket), do: KilnCMS.Collab.subscribe(ct.type, record.id)

  def handle_info({:content_lifecycle, :trashed, id}, socket), do: ...
  # The topic also carries typing indicators, block ops and thread/task
  # changes, so keep a catch-all clause.
  def handle_info(_collab_traffic, socket), do: {:noreply, socket}
  ```

  The content editor (`KilnCMSWeb.ContentEditor.Session`),
  `KilnCMSWeb.InContextEditLive` and `KilnCMSWeb.PresentationLive` subscribe.
  The content editor also subscribes to the topic of each record open in an
  inline reference card while the card is open, and hands that record's
  message to the card (`KilnCMSWeb.ContentEditor.InlineLifecycle`, #3582).
  That subscription delivers only this message: a PubSub `:sender` filter
  drops the record's other collab traffic (typing, block ops, thread and task
  changes), so none of it reaches the parent editor.
  An action that trashes by some other route (raw SQL) sends nothing, and
  `KilnCMS.CMS.Changes.RefuseTrashed` remains the guarantee that no write lands.
- A trashed row takes no update. `KilnCMS.CMS.Changes.RefuseTrashed` is
  registered `on: [:update]` in the `changes` block of every resource built
  with `use KilnCMS.CMS.Content`, so it covers every update action, including
  ones an overlay adds. It filters the write on the row
  (`is_nil(archived_at)`), not on the struct the caller holds, so a struct
  loaded before the trash is refused too. A refused write raises
  `Ash.Error.Changes.StaleRecord`, and nothing after it runs: no artifacts
  fired, no webhook, no job enqueued. Why a row filter, and how an action
  earns an exemption: [ADR 0052](decisions/0052-a-trashed-content-row-refuses-every-update-by-default-through-a-row-filter.md).
- Four of core's update actions are exempt, listed by
  `KilnCMS.CMS.Changes.RefuseTrashed.exempt_actions/0`:
  - `:restore`, which instead requires the row to still be trashed (a second
    restore is refused);
  - `:clear_reference_target`, which a purge uses to clear the purged record
    out of every referrer, trashed ones included, without re-firing or
    announcing a trashed referrer;
  - `:convert_custom_field` and `:resnapshot_media`, the writes of
    `KilnCMS.CMS.FieldConversion` and `KilnCMS.Media.Resnapshot` (#2533).
    Both tasks read the live rows and then the trashed ones
    (`ContentTypes.list_trashed!/2`), so a contract step reaches every row.
    They fire artifacts only when the row the `UPDATE` returned is out of
    the trash (`KilnCMS.CMS.Changes.FireArtifacts` with
    `skip_trashed: true`), judged on that row rather than the struct read
    earlier, because a trash or restore in between bumps no
    `lock_version`.

  `:destroy` (the trash itself) also refuses a row that is already trashed.
- An update action an overlay adds to its own content type can opt out
  (#2530): `change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "…"}` in
  the action's own `change` list. `RefuseTrashed` reads the marker off the
  action definition, so no caller can switch the guard off, and
  `RefuseTrashed.exempt_actions/1` lists a resource's exempt actions, core's
  and the overlay's. See [the overlay contract](overlay-contract.md).
- `:purge` (the hard delete) takes only a row that is still trashed (#2531).
  It filters the delete on the row (`not is_nil(archived_at)`), so a struct
  loaded while the record was in the trash is refused once someone restores
  it. The refusal is an `Ash.Error.Invalid` holding an
  `Ash.Error.Changes.StaleRecord`, the same as for a row that is already
  gone, and the purge's hooks roll back with it: no chunk embeddings or
  reference edges are touched. Code that hard-deletes a live record (a test,
  an overlay's cleanup) must trash it first:

  ```elixir
  :ok = CMS.destroy_page!(page, actor: admin)
  :ok = CMS.purge_page!(page, actor: admin)
  ```

  `KilnCMS.CMS.MediaItem`'s `:purge` (`CMS.purge_media_item`) takes only a
  trashed item too, quarantined or not (#2610). The media pipeline's purge of
  an upload it refused or that never finished processing, which is never
  trashed, is a separate action, `:purge_quarantined`
  (`CMS.purge_quarantined_media_item`). It takes only a row that is still
  quarantined, and only `KilnCMS.Media.system/0` may run it: every person,
  admins included, is refused (`Ash.Error.Forbidden`), and the system actor
  may not run `:purge`. A caller that deletes stored files should do so only
  after the purge returns `:ok`, as the media library does. For an item whose
  original is in private storage (`KilnCMS.Media.private_original?/1`: gated
  or quarantined), that means `KilnCMS.Storage.delete_private/2` on its
  `storage_key` as well as the public deletes; record the key before the
  purge. Only call it for such an item: a store with no private bucket, or an
  image backend, refuses it.
- The two nightly jobs run actions of their own (#3132,
  [ADR 0074](decisions/0074-a-state-transition-is-a-compare-and-swap-on-its-from-states-and-a-triggers-action-filters-on-the-triggers-where.md)),
  which do what the shared ones do but write only while the row still matches
  the job's condition:

  | Job | Action | Takes a row only while |
  |-----|--------|------------------------|
  | `purge_trashed` | `:purge_expired` (`CMS.purge_expired_page` and the like) | it has been in the trash for the whole retention window |
  | `sweep_untitled` | `:sweep_untitled` (`CMS.sweep_untitled_page` and the like) | it is a live draft titled `Untitled …`, with no blocks and no edit for 7 days (`config :kiln_cms, :drafts, untitled_sweep_days: 7`, compile-time) |

  A record restored and trashed again, edited or published after the job read
  it is left alone, and the job ends as canceled. A direct call on any other
  row fails with a `StaleRecord` and changes nothing. Use `:purge` and
  `:destroy` in your own code. No API key may run the two actions, whatever its
  scope, and no API routes them. In version history a swept draft's action is
  `sweep_untitled`, not `destroy`; its action type is still `destroy`.
- `KilnCMS.CMS.MediaItem`'s `:restore` (`CMS.restore_media_item`) takes only
  a row that is still trashed (#2611), like content's. A struct loaded while
  the item was in the trash gets the same `StaleRecord` once someone has
  restored or purged it, instead of a restore that "succeeds" on a live item.
  The media trash tells the two apart with one ordinary read by id
  (`CMS.get_media_item`): found means restored, not found means deleted.
- `KilnCMS.CMS.TypeDefinition`'s `:restore` (`CMS.restore_type_definition`)
  takes only an archived type (#3901). A second restore of a held struct, or a
  restore of a type that was never archived, is a `StaleRecord`.
- `KilnCMS.CMS.MediaItem`'s editor writes, `:update`
  (`CMS.update_media_item`) and `:update_metadata`
  (`CMS.update_media_item_metadata`), take only a row that is out of the
  trash (#2891, [ADR 0052](decisions/0052-a-trashed-content-row-refuses-every-update-by-default-through-a-row-filter.md)).
  A struct loaded before someone trashed or purged the item gets a
  `StaleRecord`, and nothing after the write runs: no cache bust, no re-fire
  of the documents that use it, no variant job. Over JSON:API and GraphQL
  that race answers not-found, as a trashed id always did, because both run
  the write as a bulk update that drops a record whose `UPDATE` matched
  nothing. That holds for a write that carries only tag arguments too
  (#3900): both actions stamp `updated_at` when one is supplied
  (`KilnCMS.CMS.Changes.TouchOnManagedArguments`), because a bulk update
  that changes no column skips the filtered `UPDATE` and would write the
  tags anyway. The media library's bulk tagging (`KilnCMS.Media.Bulk`)
  writes the tags directly, so it first reads which of the selected items
  are still in the library and locks them until the tags are written. A
  trashed or purged one keeps the tags it had and counts as failed (*Tagged
  2; 1 couldn't be updated.*), for adding and removing alike. A rotate or
  flip (`KilnCMS.Media.Transform.apply/3`) stores the edited file before the
  write, and deletes that copy again when the write is refused. If the store
  won't delete it, a warning in the log names the file.
- `KilnCMS.CMS.ContentTypes.can_restore?/4` and
  `KilnCMS.CMS.ContentTypes.can_purge?/4` ask the `:restore` and `:purge`
  policies for one record, like `can_destroy?/4` above. The Trash page asks
  them before it re-reads the row, so a refused actor gets the generic
  message rather than one that says the row is gone.
- The API answers for a trashed id did not change: JSON:API, GraphQL and MCP
  read the record first, find nothing and answer not-found. Only a write that
  lands between that read and someone else's trash is now refused instead of
  written.
