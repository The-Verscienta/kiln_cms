# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="section-layouts-newer-release"></a>

- **A section layout from a newer release no longer breaks its type after a rollback (#3293).** A section layout whose `display` or `initially` only a newer release knows used to fail every read of its type's layouts once you rolled back. The content editor, the fields admin, the schema export and field sync errored; a field Save or delete in that section was refused ("Couldn't save the section layout." or "Couldn't delete that field: its section's layout could not be removed with it."); the boot sweep failed that type on every run. Only SQL removed the row.
  - **Such a layout now loads and renders as the default**: an accordion that opens by itself (`display` and `initially` are `KilnCMS.Types.KnownAtom`; input is as strict as before).
  - **Sections panel.** "Shown as" reads **From a newer release**. Choosing a layout replaces it, and changing only **Starts** keeps the display the section renders as. A help tip next to each **Sections of** heading links [If a section layout does not save](../extending-content.md#if-a-section-layout-does-not-save).
  - **Renaming or moving the section's last field** saves. The layout moves as what this release shows (the default), so the newer release's layout for that section is lost. **Deleting the field** deletes the layout with it.
  - **Saving another section's layout, a field sync import with prune, and the boot sweep keep it**, even when no field is in its section. The sweep counts it as "kept (unknown layout)", logs a warning with its stored values, and no longer fails. The **field sync export** leaves it out, since importing the value here would be refused, and the **schema export** does not report its display.
  - **To delete those that no field is in**, run on the serving node, first as a dry run:

    ```bash
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true, dry_run: true)'
    bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true)'
    ```

    Each line prints the stored `display` and `initially`: note them to set the layout again after rolling forward. Without `delete_unloadable: true` each such layout prints as `Kept …`. A layout whose section still has a field is never deleted: lay it out again in the panel. The summary now reads `N pruned, N skipped (unknown type), N kept (unknown layout), N failed`.
  - No migration, no setting. A row you already deleted by hand needs nothing more. See [Layouts a newer release wrote](../extending-content.md#layouts-a-newer-release-wrote).

<a id="sub-field-default-and-deleted-tier"></a>

- **A sub-field edit keeps its API-set default; billing notices a deleted tier (#3409).**
  - **Fields.** The field form has no default input for some types (media, reference, flexible and others), so a default for one of them can only be set through the API. Editing a top-level field already kept it; editing a sub-field of a group or item type dropped it. A sub-field edit now normalizes against the stored sub-field: the default stays while the type stays the same and is dropped when the type changes, and stored validation constraints the form has no input for survive too.
  - **Billing.** Edit and delete on the Billing page read the tier again instead of trusting the list loaded with the page. A tier another admin deleted meanwhile gets "That tier no longer exists.", the list reloads, and an open edit of that tier closes; a save of it that fails does the same. Edit opens the tier as it is stored now.
  - No migration.

<a id="ashadmin-media-purge-removed"></a>

- **AshAdmin no longer offers a media purge that left the files behind (part of #3295).** The developer admin (AshAdmin, mounted at `/admin` only when `dev_routes` is on, so never in a production build) listed the media item's `:purge` among its destroy actions. That action deletes only the database row; removing the stored original, its variants, cached transforms and any private-storage original is the job of the media library's trash (**Media**, then **Trash**, **Delete permanently**), which does it after the purge. A purge from AshAdmin therefore left every file of the item in storage with nothing recording where it was.
  - AshAdmin now offers only `:destroy` for media: the soft delete that moves the item to the trash and keeps its files, so it can still be restored. Delete media permanently from the media library's trash; see [Delete permanently](../trash.md#delete-permanently).
  - Files already orphaned by an AshAdmin purge are not found or removed by this change. Content documents keep their AshAdmin purge: they have no stored files.
  - This is the first of the items tracked in #3295; the others are still open.

<a id="trashed-ancestor-takes-children"></a>

- **A page under a trashed parent can take children (#3378).** Trash is a soft delete: a trashed document's children stay where they are and come back under it on restore. Until now, a page with a trashed ancestor was stuck: indenting or moving a page under it was refused with "is not a page in this site", it was missing from the content editor's **Parent** picker, and its breadcrumb stopped short without saying so.
  - The move is accepted, and trashed ancestors and trashed descendants count toward the five-level limit, so a restore never nests anything too deep.
  - The **Parent** picker lists these pages in a group titled **Parent in the trash**, at their real depth. The breadcrumb, and the picker when the direct parent is in the trash, show **Parent unavailable** where an ancestor is in the trash or not readable to you.
  - The structure page's **Indent** button is judged on the real depth of the row above, and is off under a row whose parent you can't read.
  - A document's `[ancestors]` slug path keeps the trashed parent's segment, as its children's paths already did, so URLs don't change while a parent is in the trash.
  - A page still can't be placed directly under a trashed one, and a live parent the editor can't read is still refused. To decide placements, the checks read trashed rows' `id` and `parent_id` without authorization, scoped to the site (and, for entries, the type); see [policy-matrix.md](../policy-matrix.md) and [Children of a trashed document](../trash.md#children-of-a-trashed-document).
  - No migration.
