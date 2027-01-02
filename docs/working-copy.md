# The working copy of a live document

A **published** page, post or entry keeps two versions of its content. The one
in the editor is the *working copy*; the one readers get is the version you
last published. Typing into a live document, and saving it, moves the working
copy alone. As soon as it runs
ahead of the published text, the state pill reads **Live · draft** and the
button beside it turns into **Publish changes**; the menu next to it offers
**Discard the changes**, which puts the published text back and keeps what you
threw away as a version.

Modelled on texttile's *Live · draft* behaviour.

## What the working copy holds

Everything a reader sees on, or about, the entry (#1815). Until 1.0 only the
title and the body split, and **Save draft** put every other field live at
once — so a release found nothing left to publish.

| Held until published | Why |
| --- | --- |
| title, body | the text |
| excerpt, SEO title / description / keywords, social image, canonical URL | the listing and search-result text |
| custom fields | a dynamic type's whole schema lives there. A held `:reference` value has no link edge until it is published, so *Linked from* and `incoming_links` show live references only (#1594) |
| category, featured image, tags, related content | what the page shows beside the body |
| slug, path alias, locale | the address; a held rename leaves its 301 when it goes live, so the old URL keeps working until the new one exists |

| Applied on Save | Why |
| --- | --- |
| audience, access passphrase | who may read the entry. A lock is a security decision; holding it back until someone also publishes text would leave the page open in the meantime |
| publish date, unpublish date, expiry action, review cadence | when the live entry changes state, not what it says; the schedulers read them off the row |
| an entry's content type | which type it is, not its content |

`KilnCMS.CMS.WorkingCopy` carries the same list, and is where it changes.

## Using it

- **Type.** On a live document the title and the body autosave into the
  working copy, exactly as a draft autosaves into its row. The save line reads
  *Saved to the working copy*; readers see nothing.
- **Change a setting.** Everything else in the form (the Settings tab, the
  category, tags, the featured image) waits for **Save draft**, and the save
  line reads *Unsaved changes* until you click it. Typing in the body
  meanwhile does not touch those edits: each text autosave saves the title and
  body only, and the settings you changed stay on screen, still unsaved, for
  the next Save to post (#2776).
- **Publish changes** hands the whole working copy over: the text, the held
  settings, the tags and related content, at once. Same `published_at`, no
  workflow email. The subscriber mail belongs to the entry
  going out, not to a correction inside it. Everything derived from the text
  moves — search, embedding, fired artifacts, the `updated` webhook — and the
  version history marks this write as the one readers have.
- **Discard the changes** restores the published text in the editor. The
  discarded words stay in history as the last `save_working_copy` version;
  restoring that version brings the working copy back.
- **Save draft** on a live document never changes what readers see. It
  flushes any text still waiting for the debounce into the working copy, saves
  the held settings into it too, and applies the operational ones (audience,
  passphrase, schedule, lifecycle) — those only when one of them changed.
- **Publish changes** wants the settings saved first: with unsaved settings on
  screen it says *Save draft first, then publish your changes.* rather than
  publishing without them. The **Publish** in the *Someone changed the live
  page* panel and in the change-severity question ask the same.
  By then any text still waiting for autosave has already been saved into the
  working copy (#3285). That is intended: the text is not lost or published,
  only saved a few seconds sooner than the autosave would have saved it.
- **Unsaved settings stop anything that would reload the form** (#2777).
  Those writes rebuild the editor from the saved record, so they used to drop
  the edits without a word. Now they refuse, change nothing, and leave your
  edits on screen. Click **Save draft**, then try again:
  - **Unpublish**, the other workflow buttons and **Move to trash** say
    *Save your changes before changing this content's state.*
  - **Mark reviewed** and a new **Parent** (in *Organization &
    relationships*) say *Save your changes first.*
    Text still waiting for autosave does not stop them: it is saved first, as
    before a workflow button.

  Two things that also rebuild the form are not refused, because they keep the
  settings: [a co-editor's save](#when-a-co-editor-saves-while-you-have-the-document-open)
  and [taking over a field](#when-you-take-over-a-field). Restoring a version
  is not refused either, and it does replace them
  ([Comparing and restoring versions](#comparing-and-restoring-versions)).
- **Discard the changes** discards unsaved settings too. It is the one
  button that means to throw edits away, so it does not ask for a Save.
  If the discard is refused, text still waiting for autosave stays in the
  form and is autosaved as usual (#3285).
- The **signed-in preview** (`/editor/preview/…`) shows the working copy with a
  strip saying so. Signed out, the site shows what was published.
- The **content list** marks a live record whose copy has run ahead with
  *edited since publishing*. To list only those, choose the **Unpublished
  changes** view above the list, or tick **Only published with unpublished
  changes** under **More filters** to combine it with the other filters
  (`/editor?unpublished_changes=1`). Like any filter it can be saved as a
  view, and the list's CSV and JSON export follows it.
- A **release** whose `:publish` item points at a live document with pending
  changes publishes those changes on go-live; the release page says
  *Live — publishes the saved changes*, or *Live, no unpublished changes —
  nothing to publish* when there are none. Rolling the release back restores
  the version that was live before (tags and related content are not in
  version history, so a rollback leaves them as the release set them).

## Say how much a published change matters

Some fields matter more than others: a dosage, a contraindication, a price. A
site can list those fields, and Kiln then records a **severity** with every
published edit that changes one: *Critical*, *Notable* or *Routine*. Sites
that mirror the content read it back to decide how loudly to surface the
change. It is stored on the version the edit wrote, so the next edit starts
with none.

**List the fields (admin).**

1. Open **Content model → Safety fields** (`/editor/safety-fields`). The page
   lists every content type of the site, built-in and custom, and says
   *Nothing is listed until you choose.*
2. For a type, tick **Every field**, or tick only some fields under **Or only
   these fields** (the type's editorial fields and its custom fields, marked
   *custom*). Computed custom fields are not offered: the daily refresh
   rewrites them, and each new value would be recorded as an edit.
3. Click **Save**. The flash reads *Safety fields saved.* Unticking every box
   of a type clears it.

**Publish a change to one (whoever may publish).**

1. Edit a published document and change a listed field, then click
   **Publish changes**. (A first **Publish** asks too, when a listed field
   is not empty.)
2. Instead of publishing, the editor shows *How much does this change
   matter?* with three cards: **Critical** (*Sites should surface this
   prominently, like a safety or legal correction.*), **Notable** and
   **Routine**. Nothing is preselected, and **Publish** stays disabled until
   you pick one.
3. Pick one and click **Publish**. The change goes live and its version
   carries the severity. **Cancel** closes the question and publishes nothing.

Saving the working copy and autosave never ask: they put nothing live. An
edit that changes no listed field is never asked about and records no
severity.

Everywhere else, nobody is asked:

- The content list's **Publish** button, row or bulk, refuses such a document
  rather than guess. A single row says *This change touches a safety field.
  Open it in the editor to publish and say how much it matters.*; a bulk
  publish adds *N of them touch a safety field — open each in the editor to
  publish and say how much the change matters.* to its count.
  The list's bulk **Publish changes** lists the record among the refused ones,
  with the same reason.
- The API, MCP, GraphQL, a release, a restore and every other automated writer
  record **notable** when they don't say, never *routine* and never nothing.
  `PATCH` and `publish` take an optional `change_severity`; see
  [Change severity](json-api.md#change-severity-how-much-an-edit-matters) for
  the request, and the `latest_edit_severity` / `latest_edit_at` fields that
  read the latest one back.

In code, the rule is `KilnCMS.CMS.Severity`, the list is
`KilnCMS.CMS.SiteSafetyFields`, and the write is
`KilnCMS.CMS.Changes.RecordChangeSeverity`.

## Publish the changes of many records at once

The content list (`/editor`) publishes the working copies of many live records
in one go, for example after
[adding a public holiday to every location](extending-content.md#add-one-special-date-to-many-locations).

1. Tick the records. The **Unpublished changes** view above the list shows only
   published content that has changes waiting.
2. Click **Publish changes**. The button is there once a ticked record is live
   with unpublished changes. **Publish**, next to it, is for drafts and leaves
   these changes alone.
3. Check the count and click **Publish changes** again to confirm, or **Cancel**.
   Everything waiting on each record goes live, including what other people saved.
4. Read the message, for example *Published the changes of 38 items. 2 items
   refused: the reasons are above the list.*

It is offered to whoever may **Publish**: admins, and editors where
**Team → Publishing** lets them. Other editors publish changes one record at a
time, in the editor.

Each record is published on its own, as you, through the same
`:publish_changes` action as in the editor, so one refusal stops none of the
others. The message counts each result:

| Result | When |
| --- | --- |
| Published | The record's changes are on the site. |
| Skipped | It has no unpublished changes, or it is not published. |
| Refused | See below. Its changes are still waiting. |
| No longer exists | Someone moved it to the trash or deleted it. |

Refused records are listed above the content list, each with a link and the
reason:

- **It was changed after you chose Publish changes.** Someone saved it while you
  were confirming. Check it, then publish again.
- **The change touches a safety field.** The list cannot ask how much the change
  matters. Open the record and publish it there.
- **The site asks why for every change to this type.** Open it and give a
  reason.
- **The live page was changed after the draft was saved.** Open it to choose
  which version to keep
  ([When the live page changes under a draft](#when-the-live-page-changes-under-a-draft)).
- **You may not change it, or something on it needs fixing first.** The message
  says which.
- **It could not be checked just now.** Kiln could not read it. Try again.

There is no bulk endpoint in the API, and the working copy is not part of it. To
publish changes together, all or nothing, use a
[content release](content-releases.md). In code, this is
`KilnCMS.CMS.BulkPublishChanges`.

## When the live page changes under a draft

An API `PATCH` or in-context editing still edits a live entry directly. If it
changes a field the saved draft also changed, *Publish changes* used to put
the draft's value over it without a word. It no longer does (#1815):

- When a field joins the draft, the draft records a fingerprint of the
  **live value it was based on** (`working_base`). The title and body are
  recorded when the draft starts.
- At publish time each held field is one of three things
  (`WorkingCopy.reconcile/1`):
  - the live value has not moved → the draft's value goes live, as before;
  - the draft never changed it (the title, carried along while only the body
    was edited) → whatever is live now stays;
  - **both moved** → a conflict.
- **In the editor**, *Publish changes* with a conflict opens a panel —
  *Someone changed the live page after you saved your draft* — listing the
  fields, each with *Keep the live version* / *Use mine* (or one choice for
  all). Nothing is published until every field has a choice. Custom fields
  are one row, *Custom fields*, with one choice for the whole map (see below).
  The editor
  needs to be looking at the current page: one opened before the API edit
  gets the usual "changed elsewhere, reload" banner first.
- **Custom fields: one conflict, per-key detail (#2294).** Custom fields are
  held, fingerprinted and resolved as a single whole-map key,
  `custom_fields`. That did not change: if both the draft and the live page
  moved *any* custom field, the panel shows one *Custom fields* row, and
  *Keep the live version* / *Use mine* applies to the entire map. There is
  no per-key merge, and a `resolve` map names `"custom_fields"`, never one
  custom key. What is new is display: beneath that row the panel lists each
  key whose draft value differs from live, with the field's label, an
  *Added* / *Removed* / *Changed* pill and the live and draft values (select
  labels, media filenames, reference titles). `WorkingCopy.custom_field_changes/1`
  computes it, draft against live only. Computed fields are left out, since the
  system writes them, not the editor, and when nothing is left (for example
  only computed values differ) no detail is drawn. Values are shown as stored,
  not masked, so an editor sees private keys here as they do in the form.
- **`:publish_changes`** takes the decisions as `resolve`
  (`%{"seo_title" => "theirs", "*" => "mine"}`); undecided conflicts refuse
  the publish with an error naming the fields.
- **A release** cannot ask anyone, so the item is **blocked**: the release
  page says *Live page changed since the draft — review before releasing*,
  counts it with the other blockers and withholds go-live. A scheduled
  go-live fails as a whole and changes nothing, the same contract as any
  other unpublishable item — it never skips the item (that would ship the
  release without the draft) and never promotes it (that would overwrite the
  newer live value). Resolve it with *Publish changes* in the editor, or
  remove the item.
- **Unpublishing or archiving** cannot ask either; a conflicting field keeps
  the live value, and the draft's value stays in history as the version that
  saved it.
- A draft saved before 1.0 recorded no bases; its fields promote as they
  always did. The fingerprint is a SHA-256 over the stored value; if it ever
  read differently after an upgrade, the result is a reported conflict, never
  a silent overwrite.
- **A field rename, delete or reshape is not a live change (#2744).** When an
  admin renames or deletes a custom field (a group sub-field, link field or
  flexible item included) or flips its `multiple`, the same rewrite is applied
  to the draft's custom fields and the live ones, and the recorded base moves
  with it. *Publish changes* then reports no conflict nobody made, and a real
  one stays reported. The record's `lock_version` moves, so an editor who had
  it open sees "This content changed elsewhere. Reload to get the latest
  before saving." once; **Reload latest** picks up the renamed field with the
  draft's value. The rewrite is part of the rename itself (#3372): if any
  record's values can't be rewritten, the rename, delete or reshape is
  refused and nothing changes, and while it runs, saves to the records it
  rewrites wait for it. A save that gives the field its **first** value while
  it is being changed is refused too (#3875), with the same message. Your text
  stays in the form, but it is not moved to the new name: copy it, click
  **Reload latest**, and enter it again in the renamed field. Publishing,
  unpublishing or archiving during the change is not refused for it and keeps
  the renamed values, a pending draft's included (#3876);
  [What a save meets while a field changes](extending-content.md#what-a-save-meets-while-a-field-changes)
  lists every case. Versions keep the old key: restoring one saved before a
  rename drops that value (`KilnCMS.CMS.Changes.SyncFieldValues`, "Working
  copies"). A draft saved before a rename on 1.12.1 or earlier still holds
  the old key, and nothing records which renames happened, so it is not
  repaired: re-enter the value under the new field, or discard the draft.

## When a co-editor saves while you have the document open

One rule holds here, when you [take over a field](#when-you-take-over-a-field)
and when [your connection drops](#when-your-connection-drops-while-you-are-editing):
text you typed is not saved over someone else's version. Where both can stand,
you keep both. Where they can't, your text stays on screen, a banner says that
saving is paused, and **Reload latest** is the way on. The few things a dropped
connection does lose are listed at the end.

Two people can have the same document open in the editor. When one of them
saves from the editor (an autosave, **Save draft**, a workflow button,
**Publish changes**, **Discard the changes**, a version restore, **Mark
reviewed** or a new **Parent**), every other
open editor of that document hears about it at once. This applies to drafts
as much as to live documents. What your editor does depends on what you have
on screen that is not saved yet (#2775):

| You have | What you see |
| --- | --- |
| Nothing unsaved | Their save, in place: the title, body and settings are redrawn from it. Your next edit builds on it. |
| An unsaved edit: on a draft, any edit still waiting for autosave or refused by validation; on a live document, the title or body in the same way; on an in-review or archived document, which does not autosave, any edit | The *Someone else saved changes to this content* banner at once. Your text stays in the form, and saving is paused. |
| On a live document, unsaved settings, and they changed only the text | Their text, in place, with your settings still on screen and unsaved. **Save draft** then saves your settings over their text, not instead of it. |
| On a live document, unsaved settings, and they changed a setting too (setting, changing or removing the access passphrase counts) | The banner at once, with your settings still on screen. |
| Something you have just typed that your browser has not sent yet, in a field they changed. A date field they changed counts as soon as the cursor is in it, half-typed or not | The banner at once, with your typing still in the field (#3877). |
| Something open that was worked out from the saved document: the Markdown view, the *Publish changes* or change-severity question, an AI proposal (asked for or on screen), the internal-links or content-intelligence panel, an inline record card with unsaved edits or still saving, or a version-restore preview | Nothing yet, so what you are reading is not closed under you. Your next save meets the banner instead. |

The banner reads *Someone else saved changes to this content. Saving is
paused so you don't overwrite their work.* Copy anything you want to keep,
then click **Reload latest**. It asks *Reload the latest version? Unsaved
changes to this document are discarded. Unsaved changes to related records are
kept.* and loads their version. Until then **Save** is disabled, and a save
that is sent anyway is refused with *This content changed elsewhere. Reload to
get the latest before saving.*

**Record cards keep their unsaved edits through the reload** (#3770), as long
as their version still lists the card's record in the same field. If it
doesn't, the reload would take the card away with the edits in it, so the page
stays as it is. You see *Save or discard the changes to the related records
first.* and a strip that names the fields:

1. Read the strip: *The latest version no longer has a related record with
   unsaved changes in “Venue”. Save or discard those changes, then reload.*
2. To keep the edits, save the card. To drop them, click **Discard those
   changes** in the strip and confirm. Only the cards the strip is about are
   discarded; it works even when their field is hidden. The strip goes away
   once none of them has unsaved edits.
3. Click **Reload latest** again.

**Dismiss** only hides the strip. The edits stay, and the next **Reload
latest** brings it back.

A few writes leave the version your next save is checked against alone: a
workflow transition, a change of parent and **Mark reviewed**. After one of
those nobody gets the banner, because nothing you save next can overwrite
them. They still tell the other open editors (#3285), so an idle editor
redraws its health pill, parent and versions from the new save.

**The field your cursor is in is brought up to date too** (#3877). If
everything in it has been saved, it takes their text like the rest of the form,
the cursor stays in it, and your next keystroke adds to their version. A screen
reader hears *Someone else changed the field you are in. It now shows their
version.* If you are typing in a field they did not change, your typing stays
and the rest is redrawn around it.

**An edit that was on its way during the redraw is not applied**, because it was
made on the old form and would bring the old values back with it. The same goes
for a **Save** clicked in that moment. You see *This content was reloaded while
your last edit was on its way, so that edit was not applied. Check the field or
text block you were editing.* (#3284). Text in the field your cursor is in is
still on screen, and your next keystroke there sends all of it. An edit in a
field you have already left has to be made again.

**A half-typed date can't be sent or saved.** It stays through a save that
leaves that date alone. If its input has to go, for example because someone
published the page and you may not change the unpublish date of a live one, you
see *A date you had only half typed was cleared, because this page was updated.
Check the dates in Settings.* **Reload latest** clears it without that message,
since it has already asked.

With the collaborative-editing prototype on (`:collab_prototype`, off in
production builds), the rich-text editors share one live document, so text
typed by any editor is persisted by one of them. A redraw keeps the
rich-text editors as they are (no remount), and an editor whose text another
editor saves for it gets no banner. The other fields and the dates follow the
rules above, so the *was not applied* message can appear here as well.

### When you take over a field

A field someone else is in is read-only for you, with a ring around it and
their name on it, until they leave it. That holds for the title, the excerpt,
the SEO and URL fields, a rich-text block, and every text and number field of a
block: a quote's citation, an image's alt text and caption, each question and
answer of an FAQ, each caption of a gallery (#4025). Each field is held by
itself, so two people can work in one block. Not held this way: a block's
choices and checkboxes, custom fields, and the fields of a block inside a
column.

Clicking a field someone else is editing opens *Take over “…” from …?*. On a
draft or a live document, what they had typed is saved first, and if you have
no unsaved text of your own your editor then loads it. Your other unsaved work
stays (#3771):

| You have | What you see after **Take over** |
| --- | --- |
| On a live document, unsaved settings, and the saved settings have not changed | Their text, with your settings still on screen and unsaved. |
| On a live document, unsaved settings, and a saved setting changed too | The banner, with your settings still on screen. |
| A record card with unsaved edits, and its record is still in the field | Their text, with the card and its edits still open. |
| A record card with unsaved edits, and its record is no longer in the field | The banner, and the strip that names the field (above). The page and the card stay as they are. |

### When your connection drops while you are editing

The page reconnects by itself, and says *Attempting to reconnect* only if the
connection stays down for a few seconds. Leave the tab open and carry on: text
you type meanwhile, in a field, a date or a rich-text block, is still there
afterwards (#3877, #3972).

| While the connection was down | What you see once it is back |
| --- | --- |
| You typed nothing new | The saved version, with anything a co-editor saved meanwhile, also in the field your cursor is in. |
| You typed, and nobody else saved | Your text, in every field and rich-text block, saved as usual. Settings of a live document, and content that does not autosave, still wait for you to save. |
| You typed in one field, your cursor is still in it, and someone changed another field | Your typing stays, with their change around it, and is normally saved. If you typed straight through the drop, the banner can appear instead. |
| You typed in one field, your cursor is still in it, and someone changed that field | The banner, with your typing still in the field, also after you leave it. Nothing is saved over theirs. |
| You typed in a rich-text block, in several fields or in a field you have since left, or changed a choice or a checkbox, and someone saved a change anywhere in the document | The banner, with the form and the rich text as you had them. Nothing is saved over theirs, and you see their changes after **Reload latest**. |
| The banner was already showing | It comes back, with your text. |

The field you are in stays yours: your colleagues go on seeing that you are
editing it, and it does not turn read-only for you when the page is back
(#3978). If someone took it over in the meantime, it is theirs. A second tab of
your own is still a second editor, and has to take the field over like anybody
else.

When the banner shows, copy what you typed, click **Reload latest**, and put
back whatever is missing. It can also appear when nobody else saved: your own
last save may have gone through just as the line dropped, and if you typed more
after it, the page can't always tell that save from someone else's.

The same holds when the server restarts, or closes your connection because your
role changed. If the server is up but can't open the page yet, the page keeps
your text and tries again by itself, at most about 30 seconds apart. If you
were signed out, or may no longer edit the content, the page takes you away and
the unsaved text goes with it.

**If the site's [admin allowlist](admin-allowlist.md#what-a-refused-visitor-sees)
refuses the connection**, for example because it comes from an address that isn't
listed, a page with unsaved text stays open. A notice says *The console can't
connect from this network*. Keep the page open: it tries again by itself, and your
text can be saved once it is let in. **Leave this page** gives up on the text, after the browser asks.

If you follow a link while the page holds text that is not saved, typed offline
or not, Kiln asks first: *You have unsaved changes. Leave without saving?* Choose
**Leave without saving**, or **Keep editing** to stay. Closing or reloading the tab
shows the browser's own question instead. A link opened in another tab or window
(⌘, Ctrl or Shift and a click) asks nothing, since this page stays.

**Some things can't be put back.** You then see *The connection dropped before
all of your changes were saved, and some could not be restored. Check your
text, and any blocks or related items you added, moved or removed.* Look for:

- blocks you added, moved or removed since the last save, inside columns too;
- unsaved edits in a related record's card, in a connection's details, or in
  the form for a new record;
- text you were editing in the Markdown view;
- a half-written comment, AI instruction or new category name;
- the note, assignee, due date and auto-complete choice of a task you have not
  created yet, and the release and action picked for a release you have not
  added the page to yet.

Text in the blocks that are still there is kept. A new order of related content
is kept as well.

Two other messages can appear. *This content was saved elsewhere while you were
offline. A text block reloaded the saved version; the edits you made to it since
were not applied.* means a rich-text block could not keep your words. *This
content was reloaded while your last edit was on its way, so that edit was not
applied.* can follow typing straight through the drop.

### When the editor cannot check your access

If you opened the document with a [temporary role](account-administration.md#temporary-roles),
Kiln checks the page again at the moment that role ends. Usually you notice
little: if your own role may still edit the document, the page stays open with
your text. If it may not, you see *Your temporary access has ended.* on the
access-denied page, without being asked about unsaved changes, and anything not
yet saved is lost.
[What happens to an open page](account-administration.md#what-happens-to-an-open-page-when-a-temporary-role-ends)
has the details.

If the check gets no answer, for example because the database is not
responding, the page waits and shows a notice:

> We can't check your access right now. Nothing is being saved until we can, so
> keep this page open.

1. Keep the tab open. You can go on typing: your text stays on screen, in the
   fields, the rich-text blocks and the open panels.
2. Don't add files yet. Choosing, dropping or pasting a picture does nothing
   while the notice is up, except show the notice again.
3. Wait for the notice to go. Kiln asks again every few seconds. Once it knows
   you may stay, the page sends everything you typed, and it is saved as usual.
   If someone else saved the document meanwhile, you get the *Someone else
   saved changes to this content* banner instead, with your text still on
   screen.

After a minute without an answer the page reconnects. From then on it behaves
as [when your connection drops](#when-your-connection-drops-while-you-are-editing):
your text is kept, except for the few things listed there. If you turn out not
to have access any more, the page takes you away and nothing typed during the
wait is saved.

The same notice appears for anyone if Kiln can't read what you may do while you
are working, even without a temporary role. The page then waits for as long as
it takes, without reconnecting. If you had pressed a button, such as **Save** or
**Publish**, Kiln doesn't press it again for you:

> We couldn't check your access for a moment, so your last action may not have
> gone through. Check whether it did before you try again.

Your text is saved by itself where autosave is on. Otherwise, press **Save**
again. If the Save had been stored before the check failed, you see *Saved.*

## Data model

Five columns on the published row itself — no shadow row, no `draft_of`:

| Column | Type | Meaning |
| --- | --- | --- |
| `working_title` | text | the draft title, `NULL` when nothing is pending |
| `working_blocks` | block union array, `[]` default | the draft body |
| `working_fields` | map, `{}` default | every other held field that differs from the live row, keyed by attribute name (`tag_ids` / `related_<type>_ids` for the links) |
| `working_base` | map, `{}` default | for each held key (`title`, `blocks`, a held field), a fingerprint of the live value the draft was based on — the lost-update guard |
| `working_copy_at` | timestamp | **the sentinel**: set exactly while a copy is pending |

Why typed columns for the title and body rather than one JSONB map: the block union's cast
sanitizes the working body on write exactly as it does the live one, and the
signed-in preview renders it. Why not a shadow row: every delivery read — the
JSON:API, the public site, search, feeds, sitemaps, the artifacts — already
reads `title` / `blocks` off the published row, and none of them had to change.
The columns are `public? false`, so no API surface can serve the draft.

`working_blocks` defaults to `[]` and is `NOT NULL`. `Ash.Type.Union`'s array
`prepare_change` walks the old value, so a nullable union array can never be
force-changed once it is `NULL`; `working_copy_at` carries the "is there one"
question instead.

**Invariant:** the columns are set only while `state == :published`.
`:save_working_copy` refuses any other state at the row (a compare-and-swap,
like `:autosave`'s `state == :draft`), `:publish_changes` and
`:discard_changes` clear them, and the retiring transitions fold them back in
(below). A draft never carries a stale shadow of itself.

**Migration and upcast.** `add_working_copy` adds the three columns;
`working_copy_every_field` (1.0) adds `working_fields` and `working_copy_base`
adds `working_base`, both `NOT NULL DEFAULT '{}'`, so a row with a pending text
copy keeps it, holds no fields, and has no recorded base (it promotes as it
always did). Existing
rows read as *nothing pending* — `NULL` stamp, `[]` body — so no data migration
and no upcast is needed; a deployment can roll the pin back and the columns
sit unused.

### What `published_version_id` becomes

It was "the PaperTrail version of the last publish". It is now **the version
whose fold is the text readers get**: the last `:publish`, `:publish_scheduled`
*or* `:publish_changes`. `Changes.RecordPublishedVersion` re-points it on each
of the three, `Changes.AnchorVersion` leaves those three to it, and the
history panel's *Live published* mark follows.

## Actions

| Action | On | Does |
| --- | --- | --- |
| `save_working_copy` | published | accepts `working_title` / `working_blocks`, and a `fields` map of held params in `:update`'s shape. `StageWorkingFields` judges `fields` with an unsubmitted `:update` changeset on the working view (custom-field coercion, slug derivation and the slug / alias / URL checks, field grants, tag merge verbs all run) plus a slug-uniqueness probe, and stores what differs from the live row; an absent key keeps what the copy held. `StampWorkingCopy` stamps `working_copy_at`, **or clears the copy when nothing in it differs from the live row** — a copy exists only while it runs ahead. Operational keys are refused. Coalesced with the draft autosave (`CoalesceAutosaveVersions`), `optimistic_lock`. |
| `publish_changes` | published + pending | `PromoteWorkingCopy` moves the whole copy into the live columns and links at changeset-build time (so the alt-text and claim gates judge it, as on `:update`; held custom fields go back through the field registry), then the slug redirect, the slug / alias / URL checks again, search text, embedding, oEmbed, `RecordPublishedVersion`, artifacts, `updated` webhook. No `published_at` change, no workflow email. `optimistic_lock` first: a stale struct fails rather than publishing yesterday's draft. A document trashed since the struct was loaded is refused too (`Changes.RefuseTrashed`, #2332): nothing goes live, nothing is fired, no `updated` follows the `deleted`. |
| `discard_changes` | published + pending | clears the five columns; its own version row marks the discard. |
| `unpublish`, `unpublish_scheduled`, `archive`, `archive_scheduled` | published | `FoldWorkingCopy` folds a pending copy — text, fields, links — into the row under a row lock, then `SetSearchText`. The author's latest version becomes the draft; what was live is still the version `published_version_id` pointed at. The `unpublished` webhook and the `archived` tombstone describe the live page, not the draft ([webhooks.md](webhooks.md)). A held slug or alias claimed since is left at the live value rather than failing the transition. |

Permissions: `publish_changes` and `discard_changes` fall under the ordinary
editor write policy. Editing a live document's text was already an editor's to
do through Save, so this publishes nothing an editor could not already ship
that way; the admin-only gate stays on the first publish.

### Guards that learned about the second tree

- `EnforceFieldGrants` reads `working_title` / `working_blocks` as the `title`
  / `blocks` grant, and judges "changed" against the text the copy runs ahead
  of (`WorkingCopy.basis/1`), not the bare column — the editor posts the whole
  text on every save.
- `EnforceBlockFieldPolicy` and `ValidateFragmentReferences` check the working
  tree too, against the previous copy or the published tree, so
  `publish_changes` (possibly under an admin's actor) never promotes a tree
  nobody checked.
- `RestoreVersion` restores the five columns — that is how a discarded copy
  comes back — but only onto a published record; onto a draft they restore as
  empty.
- `VersionFields` reports `working_title` as a diff row, hides
  `working_blocks`, `working_fields`, `working_base` and the stamp from the
  field rows, and restores all five.
- `BustContentCache` skips `save_working_copy` and `discard_changes`: they
  write nothing a delivery read serves.
- The release console's batched readiness read selects `working_copy_at`; it
  used to select it out, so every live item read as "nothing to publish" on
  the console even with changes saved.

## The editor

`@record` stays the row. The form, the block children and the rich-text bodies
are built from `WorkingCopy.view/1` — the copy laid over the row — so a live
document edits its working copy and the first autosave cannot write the
published text back over it.

- `Session.mark_dirty/2` takes a scope: `:text` (title, blocks, block ops,
  rich-text pushes) schedules the working-copy autosave; `:settings` raises
  `@settings_dirty?` and waits for Save. The scope of a `validate` event comes
  from its `_target`; an unknown target counts as text, the side that
  autosaves.
- `do_autosave/1` submits `:save_working_copy` on a live document through a
  throwaway form whose data already carries the basis text, so the block
  sub-forms bind to existing blocks by index (an update per block, as the
  draft path binds to `blocks`) and an unchanged text registers as no change.
- Save on a live document flushes pending text into the copy, then splits the
  params (`WorkingCopy.split_params/2`): the held ones go to
  `:save_working_copy` as `fields`, the operational ones to `:update`, each
  **through a throwaway form on the row** and the second only when an
  operational value changed. Not through `@form`: its data is the working
  view, and `:update`'s pipeline reads what it does not receive off
  `changeset.data` — `SetSearchText` would index the draft's words on the live
  row and the fired artifacts would carry them.
- `@record` keeps the row's attributes (the lock version and live values
  every save is judged against), but its loaded tags and related content are
  the copy's (`WorkingCopy.with_held_relationships/2`), so the pickers show
  what the copy holds.
- `assign_record/2` clears `@settings_dirty?` with the form it rebuilds. A
  caller that must not lose unsaved settings either refuses first
  (`settle_before_workflow/1` for a transition or the trash,
  `settle_before_edit/1` for Mark reviewed and Parent, the guard in
  `publish_changes/2`), or puts them back on the new form
  (`keep_settings_edits/3`: the previous form's params minus `title` and
  `blocks`, re-validated, flag set again). The working-copy autosave and an
  idle session's rebuild after a peer's save are the second kind.
- A peer's save arrives as `{:record_saved, {pid, form_nonce}}` on the
  document's presence topic (a bare pid from a node on an older release) and
  lands in `refresh_saved_record/2`, which implements the table in
  [When a co-editor saves](#when-a-co-editor-saves-while-you-have-the-document-open).
  `@record` is the optimistic lock's basis, so it moves only together with
  the form built from it: a session that holds anything of its own keeps
  both, and its next write still fails the lock. Whether a peer changed a
  setting is a compare of the `:update` action's accepted fields (minus
  `title` and `blocks`) on `WorkingCopy.view/1`, plus the held tags and
  related content, plus the access passphrase's `password_fingerprint` (the
  passphrase is an argument, not an accepted field). A read failure there is logged at warning and leaves the
  session as it was.
- After a reconnect LiveView replays the form to the new server process, through
  `phx-auto-recover`, as `recover_form` (#3972). That process knows only the
  saved record, so the page says what it holds unsaved in the hidden
  `_form_unsaved` input (`assets/js/form_unsaved.js`, read by
  `KilnCMSWeb.ContentEditor.UnsavedList`), and the hidden `_form_version`
  stamp says which saved content that was typed over. `recover_form/3` then
  ignores the replay, applies it as if typed now, or holds it in conflict;
  the table above it in the source has the cases. A `record_saved` whose nonce
  is that of the page's previous process is the session's own late save, not a
  peer's. All of this is client-sent and goes through the same checks as any
  change to the form.
- The same nonces tell whose a field lock is (#3978). The old process can live on
  for a while after the line dropped, and still holds the lock of the field the
  person is in. `KilnCMS.Collab.FieldLock` hands that lock to a process of the
  same user whose page names the holder as an earlier one
  (`FieldLock.returns_to?/2`), and never the other way round. The page says
  which field it is in as it comes back (`FormFocus` in
  `assets/js/form_focus.js`), and locks an earlier process holds elsewhere are
  freed.
- *Publish changes* flushes first too, so what goes live is what is on screen.
- *Publish changes* is also where the **change severity** is asked
  ([Say how much a published change matters](#say-how-much-a-published-change-matters)): saving
  a working copy and autosave write no live text and never prompt, but if the
  promotion would change a field the site lists as safety-relevant, the editor
  asks how much the change matters (critical / notable / routine) before it goes
  live, and the answer is stored on that publish's version.

## Comparing and restoring versions

Custom fields are first-class in the version panel (#2294): the editor shows
each key on its own. For an API client, the single-revision read names the
keys a version changed in `changed_custom_fields` (see [api.md](api.md)).

1. Open a document, open the history panel, tick two versions (or one against
   the current document) and choose *Compare selected*.
2. Under *Fields*, *Custom fields* lists each key on its own: the field's
   label (the raw key if its definition has been retired), an *Added* /
   *Removed* / *Changed* pill, and the value on each side as an editor would
   read it. A select shows its option labels, media shows the filename,
   a reference shows the target's title, rich text has its tags stripped and a
   group shows `Label: value` pairs (bounded). If you cannot read a media item
   or referenced record, the stored id is shown instead of a title.
3. Choose *Restore* on a version, either from the compare modal or from the
   history list. A **Restore this version?** dialog opens and nothing has been
   written yet. It shows what the document will look like against what is
   there now. This replaces the old browser "Restore content to this
   version?" prompt.
4. If the version stored custom keys that no definition declares any more, the
   dialog lists them under *These custom fields will be discarded*. A restore
   re-validates against today's definitions, so those values are dropped, not
   brought back. Blank values are not listed. The list can also name a field
   the type does have, when the stored value isn't that field's:

   - It was saved while the entry had another type, and a
     [change of type](extending-content.md#change-the-type-of-an-entry) would have
     dropped it.
   - It was saved before the field that has the name now was created or
     renamed, so it may be the value of a field deleted since. Into a public
     field only an admin's restore brings it back.
5. If a value can't come back, the dialog lists it under *These values can't
   be brought back*, with the field, the part of it and the reason (#3995).
   The rest of the version is restored without it, and the field is left blank
   even if it is required. See
   [What a restore leaves out](#what-a-restore-leaves-out).
6. Choose *Restore this version* to apply it, or *Cancel*. If the restore
   would change nothing the dialog says *Restoring this version would not
   change anything.*

   The message afterwards names the fields that came back without their
   value: *Restored that version, without the values of 2 fields: Size, Venue.*

   A restore replaces the whole form, so what you have not saved is dealt with
   first (#3969):

   | You have unsaved | What happens |
   | --- | --- |
   | Text on a document that autosaves | It is saved when you choose *Restore*, and again when you confirm, so it is in the history. If the preview is out of date after that, it is shown again. |
   | Text that can't be saved (an empty title, for example) | Nothing is restored: *Couldn't save your latest changes — fix the errors below, then try again.* |
   | Text on a document that doesn't autosave (in review, scheduled or archived), or that another person's session is saving | Nothing is restored: *Save your changes first.* |
   | Settings on a live document, and the version has the same settings | The version is restored. Your settings stay on screen, still unsaved. |
   | Settings on a live document, and the version has other settings | Nothing is restored: *That version would change settings, and you have settings that aren't saved. Save them first, then restore again.* |
   | Edits in a related record's card | They stay, or the restore is refused (below). |

What can go wrong:

- *You can't restore versions of this content.* The role cannot run
  `:restore_version`.
- *Restoring a version requires full field access for this content type.* An
  editor with a field grant is refused restore outright (a restore rewrites
  every field), so no preview is offered.
- *That version changed since the preview. Review it again.* The document or
  the field definitions moved between the preview and the confirm; the dialog
  is redrawn with the fresh result and nothing was restored.
- A version that cannot be restored (its blocks no longer pass a check a save
  would run, for example) opens the dialog with the reason and no confirm
  button.
- *That version is no longer in the history: a newer autosave replaced it.*
  Consecutive autosaves are kept as one version, and saving your text made a
  newer one. The one you picked can't be brought back; the list
  is up to date again, so pick another version.
- *Couldn't restore that version.* The history read failed, or the version
  names a record you may not read.
- *Save or discard the changes to the related records first.* The version
  does not list a record whose card has unsaved edits, so restoring it would
  take the card away with the edits in it (#3770). Nothing was restored. A
  strip above the form names the fields: *That version wasn't restored. It
  would remove a related record with unsaved changes from “Venue”. Save or
  discard those changes, then restore again.* Save the card, or click **Discard those
  changes** in the strip, then choose *Restore* again. The *Restore* buttons
  stay enabled, because the answer depends on the version you pick. A card
  whose record the version does list doesn't stop the restore and keeps its
  unsaved edits.
- *Still saving the related records. Try again when they are done.* You chose
  *Restore* while a save was still working through the record cards. Wait,
  then choose it again.
- *Someone changed this content after you opened it, so the version wasn't
  restored. Reload latest, then restore again.* Someone saved, published,
  unpublished or archived the document after you opened it, so the restore
  was refused and nothing was written (#2532, #2618). The conflict banner
  above the form pauses saving; your unsaved text stays in the form.
  Copy anything you need, choose **Reload latest**, then restore again from
  the reloaded history. If the document was moved to the trash meanwhile, the
  editor normally shows *This content was moved to the trash or deleted.* as
  soon as it happens (#2529); a restore clicked before that notice arrives
  gets the same message. Either way the banner offers **Back to content**
  instead ([trash.md](trash.md#if-someone-is-still-editing-it)).

### What a restore leaves out

A restore brings back every value today's fields can hold. A value a field no
longer takes, because its
[type was changed](extending-content.md#change-the-type-of-a-field) say, is
converted when a change of type would convert it. What is left is not restored
and is listed:

| In that version | What comes back |
| --- | --- |
| A value the field can't hold, such as an option since removed | The field is blank. Its default is not filled in. |
| A media item, document or person that no longer exists | The field is blank. In a gallery or a list, only that item is missing. |
| A category or featured image that no longer exists | The document has none. |
| A list with some items the field can't hold | The other items, even if that is fewer than the field's minimum |
| A list in a field that now holds one value | The first item the field can hold |
| A group or flexible content with one such value | The row without that value; not the row if the value is required in it |
| A unique value another record has taken since | The field is blank. |
| A required field that had no value | The field's default, or blank if it has none |

The list names fields and positions, never the values. Compare the versions to
read a value, and copy what you need by hand. A field left blank although it is
required has to be filled in at the next save, and until then autosave can't
save the document either.

A record a value names that you may not read is not listed as missing: the
restore is refused.

On a live document this is about the live values the version holds. The
unpublished changes it holds come back as they were saved, and **Publish
changes** still refuses a value its field can't hold.

A restore also counts as a save for every other open editor. An editor with
nothing unsaved shows the restored text in place; one with unsaved work follows
the table in
[When a co-editor saves](#when-a-co-editor-saves-while-you-have-the-document-open).
None of them can write the old text back over it.

The preview and the restore run the same `KilnCMS.CMS.Changes.RestoreVersion.plan/3`,
so the preview cannot promise something the restore does not do. The preview
reads as the signed-in user and writes, notifies and records a severity for
nothing; only the confirm does.


### The Changes list

The Changes list shows what each recent save did to a document's blocks.

1. Open the document in the content editor and choose the **History** tab beside
   **Preview** and **Settings**.
2. Under the version history, find **Changes**. Each line is one save that
   changed the blocks, newest first: what it did ("2 blocks edited · 1 block
   added"), when (UTC) and who saved. *Content saved* is a save recorded as a
   whole copy, with no counts. *System or API* is a save no user made, and
   *Another person* is someone who no longer edits this type here.
3. Choose **View**. *Blocks as of …* opens with the blocks as that save left
   them. It is read-only. To bring an earlier state back, restore a version from
   the list above it.

What to know:

- It shows blocks only. The title, SEO fields and custom fields are in the
  version comparison.
- It lists up to 30 saves and reaches back as far as the block event log is
  kept (`KILN_DOCUMENT_EVENT_RETENTION_DAYS`, 90 days by default), and no
  further back than the release that started recording it. The panel then says
  *Only the most recent saves are listed.* or *Earlier changes are no longer
  kept.* Before the first such save it says *No block changes recorded yet.*
- Edits to a published document appear when they are published, as one save.
- A fragment block is left out of a past state.
- You see it if you can see the document's version history. An editor whose
  read scope does not cover the document's type sees neither.

## Shared fields across locales

With field-level localization (#1327, [localization workflows](localization-workflows.md)),
a translation's `:shared` fields are copied from the default-locale variant
when that variant publishes. The source's working copy is content like any
other, so a shared value saved there is held until *Publish changes*. A
translation's own pending copy is kept in step: the shared value is written
into `working_blocks` / `working_fields` as well as the live columns, and the
recorded base moves with it, so the copy is neither reverted by the next
*Publish changes* nor reported as a conflict.

## Not in this change

- **In-context editing** (`InContextEditLive`) and the write API's `PATCH`
  still edit a live document directly through `:update` — kept on purpose: an
  integration writing through the API has no *Publish changes* step to wait
  for. `/mcp` is the exception: its `update_*` tools refuse a live
  document, and `save_*_working_copy` stages the edit here instead
  ([mcp.md](mcp.md#live-records)), because a model's edit should wait for a
  person. A pending working copy survives such an edit; the lost-update guard
  above stops *Publish changes* from overwriting it silently.
- **Restoring an older version onto a live document** still goes live at once
  (and clears the copy, since the fold has none). Landing a restore in the
  working copy instead is a product decision this change does not make.
- **Comparing the working copy with the published text** — "what will Publish
  changes ship" — would be one more pick in the compare modal.
- **`AutoCompleteTasks`** runs on the first publish only.
