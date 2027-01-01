# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Added

<a id="unpublished-changes-filter"></a>

- **The content list can show only published content that has unpublished changes.** A live document edited since it was published was marked *edited since publishing* on its row, but nothing gathered those rows, so an editor had to page through the list to find changes still waiting for **Publish changes**.
  - **Unpublished changes** is a new built-in view above the list, and **Only published with unpublished changes** a checkbox under **More filters**, which combines with type, author, tag and the rest. In the URL it is `/editor?unpublished_changes=1`. It can be saved as a view, and the CSV and JSON export follows it.
  - It covers every content type. A row leaves the list once its changes are published or discarded. No migration.
  - See [The working copy of a live document](../working-copy.md#using-it).

## Changed

<a id="touch-targets"></a>

- **Controls are larger on a touch screen.** Under `pointer: coarse`, the kit's buttons, tabs, pills, menu items and sidebar links, and all text fields and selects, are at least 2.75rem (44px) high. Buttons in the rich-text formatting toolbars are 2.25rem (36px), because fifteen of them share a row. Every other button, checkbox and radio is at least 1.75rem (28px). 44 and 28 are the default and minimum iOS control sizes in Apple's Human Interface Guidelines. On a phone, 26 of the editor's 45 controls were below 28px. Mouse layouts keep their sizes.
  - **Public pages too.** The rules are in the shared stylesheet, so public forms and buttons grow on phones as well. Your own custom CSS still wins; if it sizes these controls, check a page on a phone.

<a id="pressed-states"></a>

- **Controls show when they are pressed.** Kit controls get an inset wash of the text colour, and other buttons dim, as soon as they are pressed. Before, nothing changed until the server answered. Nothing moves, so Reduce Motion needs no exception.

<a id="confirm-dialog"></a>

- **Confirmations have a dialog of their own.** All 121 controls with a `data-confirm`, and the editor's question about leaving with unsaved changes, asked in the browser's box, whose buttons say only OK and Cancel. They now open one shared dialog that follows the console's theme and language. Its button names the action ("Delete menu", "Revoke key"), a destructive one is red, and focus then starts on the other button. Escape declines, and focus returns to the control.
  - **Nothing is done if the control changed.** The browser's box froze the page and this doesn't, so another person's change can arrive while the question is open. If the control now stands for something else, or its question reads differently, the dialog says so and does nothing.
  - **Still the browser's.** Closing the tab or reloading with unsaved changes, which a page can't replace, and any page with a root layout of its own.
  - **Your own browser tests** that accept a native dialog in the console have to click the dialog's button: `#confirm-dialog [data-confirm-accept]`.
  - **Plugins** keep working. Add `data-confirm-action`, and `data-confirm-danger` where it applies, or the button says "Continue". See [Design language](../design-language.md).
  - A click on a link with ⌘, Ctrl or Shift held, which opens another tab or window, no longer asks about unsaved changes, since the page stays.

<a id="increase-contrast"></a>

- **The system's Increase Contrast setting is honoured.** With `prefers-contrast: more`, secondary text is drawn at full strength, accents used as text move further from the surface, and borders are drawn as solid lines, in both themes. Before, the setting changed nothing.

## Fixed

<a id="console-muted-text"></a>

- **Secondary text in the console meets WCAG AA in the light theme.** Text at `text-base-content/60` measured 4.12:1 on white, `/50` 3.09:1, and the editor's "Insert" line 1.88:1, against a minimum of 4.5:1. All of it is now `/70`, at least 5.1:1, and so are the component kit's own secondary text and comments in highlighted code blocks. Decorative icons keep their lighter shade. The baseline that `muted_text_contrast_test.exs` ratchets against drops accordingly.
