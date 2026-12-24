// @ts-check
//
// The reference picker (R9, docs/relationships-plan.md): a `multiple`
// reference field is filled from the keyboard — type to search, arrow to an
// option, Enter to pick, Escape to close — and reordered by dragging a row's
// handle. `ReferencePickerTest` pushes the component's events itself, which
// proves what the server does with them and nothing about whether the keys
// and the drag produce them: that half lives in assets/js/reference_picker.js
// and can only fail in a browser.
//
// "Add new Page" (create and connect) renders its small form inside the
// editor form, so Enter in it must create rather than save the document, and
// Escape must close it — the hook again.
//
// The filters while picking (#3224) are selects inside the editor form with a
// `phx-change` of their own: changing one must narrow the results without
// the form's own change event marking the document dirty.
//
// A dropdown change refused because the connected record's card has unsaved
// edits (#3253) changes nothing on the server, and LiveView's patch of the
// focused select keeps the refused option (#3792): the hook puts it back when
// `data-refusals` changes. LiveViewTest renders the attributes but runs no
// client code: only a browser shows the select returning to its record, and
// the reason beside it on screen (#4033).
const {
  test,
  expect,
  signInAsAdmin,
  newDraftContent,
  saveDraft,
  save,
  createTag,
  deleteTagByName,
  holdsAcross,
} = require("./fixtures");

test.describe("reference picker", () => {
  /** @type {string} */
  let stamp;
  /** @type {string} */
  let name;
  /** @type {string[]} */
  let pageIds;

  test.beforeEach(async ({ page }) => {
    stamp = String(Date.now());
    name = `e2e_refs_${stamp}`;
    pageIds = [];
    await signInAsAdmin(page);
  });

  test.afterEach(async ({ page }) => {
    // Entries of the type, then the pages, the field and the type — the same
    // dependency order dynamic_type.spec.js cleans up in.
    await page.goto("/editor");
    const rows = page.locator(`li[id^="${name}-"], li[id^="page-"]`).filter({ hasText: stamp });
    if (await rows.count()) {
      for (const row of await rows.all()) await row.getByRole("checkbox").check();
      await page.locator('button[phx-click="bulk"][phx-value-action="delete"]').click();
      await page.locator('button[phx-click="confirm_bulk"]').click();
      await expect(rows).toHaveCount(0);
    }

    await page.goto("/editor/fields");
    const field = page.locator('li[id^="field-"]').filter({ has: page.locator(`code:text-is("${name}_see")`) });
    if (await field.count()) {
      page.once("dialog", dialog => dialog.accept());
      await field.getByRole("button", { name: "Delete field" }).click();
      await expect(field).toHaveCount(0);
    }

    await page.goto("/editor/types");
    const type = page.locator("li[id^='type-']").filter({ hasText: name });
    if (await type.count()) {
      page.once("dialog", dialog => dialog.accept());
      await type.getByRole("button", { name: "Archive content type" }).click();
      await expect(type).toHaveCount(0);
    }
  });

  /**
   * A type with a list-of-pages reference field, or a single one with
   * `multiple: false`, shown as `widget` when given.
   * @param {import("@playwright/test").Page} page
   * @param {{inline?: boolean, multiple?: boolean, widget?: string}} [opts]
   */
  async function createTypeWithReferences(page, { inline = false, multiple = true, widget } = {}) {
    await page.goto("/editor/types");
    await page.fill('#new-type-form input[name="type_definition[label]"]', `E2E Refs ${stamp}`);
    await page.fill('#new-type-form input[name="type_definition[plural_label]"]', `E2E Refs ${stamp}s`);
    await page.fill('#new-type-form input[name="type_definition[name]"]', name);
    await page.locator("#new-type-form").getByRole("button", { name: "Create content type" }).click();
    await expect(page).toHaveURL(/\/editor\/fields\?type=def/);

    // A reference is "A relationship" since #2025: picked first, then named.
    await page.locator("#new-field-kind-relationship").check();
    await page.fill('#new-field-form input[name="field_definition[label]"]', "See also");
    await page.fill('#new-field-form input[name="field_definition[name]"]', `${name}_see`);
    // "Links to" is a set of checkboxes since R2 (#2004): one ticked type is
    // saved as `target_type`.
    await page.locator("#new-field-targets-page").check();
    if (multiple) await page.locator("#new-field-multiple-true").check();
    if (widget) await page.locator(`#new-field-widget-${widget}`).check();
    // "Let editors edit the related record here" (#2283).
    if (inline) await page.locator("#new-field-rules-edit-inline").check();
    await page.locator("#new-field-form button[type=submit]").click();
    await expect(page.locator(`code:text-is("${name}_see")`)).toBeVisible();
  }

  test("pick from the keyboard, reorder by dragging, and it saves", async ({ page }) => {
    for (const word of ["Alder", "Birch", "Cedar"]) {
      pageIds.push(await newDraftContent(page, "page"));
      await saveDraft(page, { title: `${word} ${stamp}`, slug: `${word.toLowerCase()}-${stamp}` });
    }

    await createTypeWithReferences(page);
    await newDraftContent(page, name);

    const field = `${name}_see`;
    const search = page.locator(`#custom-field-${field}-search`);
    const listbox = page.locator(`#custom-field-${field}-listbox`);
    const rows = page.locator(`#custom-field-${field}-items > li`);
    const titles = () => rows.locator("p.truncate").allTextContents();

    // Type to search; Down moves into the options, Enter picks — and Enter
    // never submits the editor form.
    await search.click();
    await search.pressSequentially(stamp);
    await expect(listbox.getByRole("option")).toHaveCount(3);
    await search.press("ArrowDown");
    await expect(search).toHaveAttribute("aria-activedescendant", /-opt-/);
    await search.press("Enter");
    await expect.poll(titles).toEqual([`Alder ${stamp}`]);

    // The list stays open, minus the pick; focus stays in the search.
    await expect(listbox.getByRole("option")).toHaveCount(2);
    await expect(search).toBeFocused();
    await search.press("ArrowDown");
    await search.press("ArrowDown");
    await search.press("Enter");
    await expect.poll(titles).toEqual([`Alder ${stamp}`, `Cedar ${stamp}`]);

    await search.press("Escape");
    await expect(listbox).toHaveCount(0);
    await expect(search).toHaveAttribute("aria-expanded", "false");

    // Drag Cedar by its handle above Alder.
    await rows.nth(1).locator("[data-drag-handle]").dragTo(rows.nth(0), { targetPosition: { x: 20, y: 4 } });
    await expect.poll(titles).toEqual([`Cedar ${stamp}`, `Alder ${stamp}`]);

    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });
    await page.reload();
    await expect.poll(titles).toEqual([`Cedar ${stamp}`, `Alder ${stamp}`]);

    // Removing a row moves focus to the next one's remove button.
    await rows.nth(0).locator("[data-ref-remove]").click();
    await expect.poll(titles).toEqual([`Alder ${stamp}`]);
    await expect(rows.nth(0).locator("[data-ref-remove]")).toBeFocused();
    await save(page);
  });

  test("add a new page from the picker and connect it, from the keyboard", async ({ page }) => {
    await createTypeWithReferences(page);
    await newDraftContent(page, name);
    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });

    const field = `${name}_see`;
    const addNew = page.locator(`#custom-field-${field}-new-page`);
    const form = page.locator(`#custom-field-${field}-new-form`);
    const title = page.locator(`#custom-field-${field}-new-form-title`);
    const rows = page.locator(`#custom-field-${field}-items > li`);
    const titles = () => rows.locator("p.truncate").allTextContents();

    // Escape closes the form and hands focus back to "Add new Page".
    await expect(addNew).toHaveText(/Add new Page/);
    await addNew.click();
    await expect(title).toBeFocused();
    await title.press("Escape");
    await expect(form).toHaveCount(0);
    await expect(addNew).toBeFocused();

    // Enter creates and connects — it doesn't save the document.
    await addNew.click();
    await title.pressSequentially(`Fresh ${stamp}`);
    await title.press("Enter");
    await expect.poll(titles).toEqual([`Fresh ${stamp}`]);
    await expect(rows.nth(0)).toContainText("Draft");
    // One link, to the new page's edit route by shape, not an
    // `/editor/content/page/` prefix that `/new` would also satisfy (#2391).
    const rowLinks = rows.nth(0).locator('a[href^="/editor/content/"]');
    await expect(rowLinks).toHaveCount(1);
    await expect(rowLinks).toHaveAttribute("href", /^\/editor\/content\/page\/[0-9a-f-]{36}$/);
    await expect(form).toHaveCount(0);
    await expect(page.locator(`#custom-field-${field}-search`)).toBeFocused();

    // The connection is part of the document's change, saved with it.
    await save(page);
    await page.reload();
    await expect.poll(titles).toEqual([`Fresh ${stamp}`]);
  });

  test("type a name that is not found, create it as a draft, and save (#2285)", async ({ page }) => {
    await createTypeWithReferences(page);

    // The fields admin's "Let editors create what they type" step.
    const field = `${name}_see`;
    const row = page.locator('li[id^="field-"]').filter({ has: page.locator(`code:text-is("${field}")`) });
    await row.getByRole("button", { name: /Edit/ }).first().click();
    const create = page.locator('[id^="edit-field-rules-"][id$="-selection-create-page"]');
    await create.check();
    await page.locator('form[id^="edit-field-"] button[type=submit]').first().click();
    await expect(page.locator("#flash-info")).toContainText("Saved.");

    await newDraftContent(page, name);
    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });

    const search = page.locator(`#custom-field-${field}-search`);
    const rows = page.locator(`#custom-field-${field}-items > li`);
    const titles = () => rows.locator("p.truncate").allTextContents();

    await search.click();
    await search.pressSequentially(`Typed ${stamp}`);
    const option = page.locator(`#custom-field-${field}-create-typed`);
    await expect(option).toContainText(`Create “Typed ${stamp}” as a new Page`);
    await option.click();

    await expect.poll(titles).toEqual([`Typed ${stamp}`]);
    await expect(rows.nth(0)).toContainText("Draft");
    await expect(option).toHaveCount(0);

    await save(page);
    await page.reload();
    await expect.poll(titles).toEqual([`Typed ${stamp}`]);
  });
  test("narrow the search by a tag without dirtying the document (#3224)", async ({ page }) => {
    // Ungrouped, so deleted again in `finally`: a leftover ungrouped tag would
    // apply to every content type (see tag_picker_midsession.spec.js).
    const tag = `e2e-3224-${stamp}`;
    try {
      await page.goto("/editor/taxonomy");
      await createTag(page, tag);

      pageIds.push(await newDraftContent(page, "page"));
      await saveDraft(page, { title: `Rowan ${stamp}`, slug: `rowan-${stamp}` });

      await createTypeWithReferences(page);

      // The fields admin's "Let editors narrow the search by" step.
      const field = `${name}_see`;
      const row = page.locator('li[id^="field-"]').filter({ has: page.locator(`code:text-is("${field}")`) });
      await row.getByRole("button", { name: /Edit/ }).first().click();
      await page.locator('[id^="edit-field-rules-"][id$="-selection-filter-tag"]').check();
      await page.locator('form[id^="edit-field-"] button[type=submit]').first().click();
      await expect(page.locator("#flash-info")).toContainText("Saved.");

      await newDraftContent(page, name);
      await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });

      const form = page.locator("form[data-dirty]");
      const dirty = () => form.getAttribute("data-dirty");
      await expect(form).toHaveAttribute("data-dirty", "false");

      const search = page.locator(`#custom-field-${field}-search`);
      const listbox = page.locator(`#custom-field-${field}-listbox`);
      await search.click();
      await search.pressSequentially(stamp);
      await expect(listbox.getByRole("option")).toHaveCount(1);

      // The page carries no tag: choosing one empties the results.
      await page.locator(`#custom-field-${field}-filter-tag`).selectOption({ label: tag });
      await expect(page.locator(`#custom-field-${field}-filters-empty`)).toContainText(
        "No matches with these filters.",
      );
      await holdsAcross(page, dirty, "false");

      // Clear filters brings the page back and focus to the search.
      await page.locator(`#custom-field-${field}-filters-clear`).click();
      await expect(listbox.getByRole("option")).toHaveCount(1);
      await expect(search).toBeFocused();
      await holdsAcross(page, dirty, "false");
    } finally {
      await deleteTagByName(page, tag);
    }
  });

  test("edit a connected record in its card from the keyboard (#2283)", async ({ page }) => {
    pageIds.push(await newDraftContent(page, "page"));
    await saveDraft(page, { title: `Linden ${stamp}`, slug: `linden-${stamp}` });

    await createTypeWithReferences(page, { inline: true });
    await newDraftContent(page, name);
    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });

    const field = `${name}_see`;
    const search = page.locator(`#custom-field-${field}-search`);
    const rows = page.locator(`#custom-field-${field}-items > li`);

    await search.click();
    await search.pressSequentially(stamp);
    await expect(page.locator(`#custom-field-${field}-listbox`).getByRole("option")).toHaveCount(1);
    await search.press("ArrowDown");
    await search.press("Enter");
    await expect(rows).toHaveCount(1);

    // The disclosure is a button: Enter opens it.
    const toggle = rows.nth(0).locator("[data-inline-toggle]");
    await expect(toggle).toHaveAttribute("aria-expanded", "false");
    await toggle.focus();
    await toggle.press("Enter");
    await expect(toggle).toHaveAttribute("aria-expanded", "true");
    const card = rows.nth(0).locator("[data-inline-card]");
    await expect(card).toContainText("Draft: readers do not see this record");
    await expect(toggle).toBeFocused();

    // The card edits the record itself. Enter in its input saves the card, not
    // the document: the page stays on the editor, the chip says Saved, and the
    // record keeps the new title after a reload.
    const title = card.locator('input[id$="-inline-title"]');
    await expect(title).toHaveValue(`Linden ${stamp}`);
    await title.fill(`Linden renamed ${stamp}`);
    await expect(card.locator("[data-inline-chip]")).toHaveText("Unsaved changes");
    const url = page.url();
    await title.press("Enter");
    await expect(card.locator("[data-inline-chip]")).toHaveText("Saved");
    expect(page.url()).toBe(url);

    // Escape closes a card with nothing unsaved.
    await title.press("Escape");
    await expect(toggle).toHaveAttribute("aria-expanded", "false");
    await expect(card).toHaveCount(0);

    // The document's own Save saves the connection, not the card's record.
    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });
    await page.reload();
    await rows.nth(0).locator("[data-inline-toggle]").click();
    await expect(rows.nth(0).locator('input[id$="-inline-title"]')).toHaveValue(
      `Linden renamed ${stamp}`,
    );
  });

  test("a refused dropdown change snaps the select back to its record (#3253)", async ({ page }) => {
    const lindenId = await newDraftContent(page, "page");
    pageIds.push(lindenId);
    await saveDraft(page, { title: `Linden ${stamp}`, slug: `linden-${stamp}` });
    const mapleId = await newDraftContent(page, "page");
    pageIds.push(mapleId);
    await saveDraft(page, { title: `Maple ${stamp}`, slug: `maple-${stamp}` });

    await createTypeWithReferences(page, { inline: true, multiple: false, widget: "dropdown" });
    await newDraftContent(page, name);

    const field = `${name}_see`;
    const select = page.locator(`#custom-field-${field}-select`);
    const rows = page.locator(`#custom-field-${field}-items > li`);

    await select.selectOption(lindenId);
    await expect(rows).toHaveCount(1);
    await saveDraft(page, { title: `Refs ${stamp}`, slug: `refs-${stamp}` });
    await expect(select).toHaveValue(lindenId);
    await expect(select).toHaveAttribute("data-refusals", "0");

    // Unsaved edits in Linden's card.
    await rows.nth(0).locator("[data-inline-toggle]").click();
    const card = rows.nth(0).locator("[data-inline-card]");
    const title = card.locator('input[id$="-inline-title"]');
    await title.fill(`Linden renamed ${stamp}`);
    await expect(card.locator("[data-inline-chip]")).toHaveText("Unsaved changes");

    // Choosing Maple would drop the card: refused, and the select — still
    // focused from the choice — goes back to Linden instead of showing Maple.
    await select.focus();
    await select.selectOption(mapleId);
    // The reason is on screen under the select, in one status region (#4033).
    const refusal = page.locator(`#custom-field-${field}-refusal`);
    const reason = "Save or discard the changes to this record before removing it.";
    await expect(refusal).toHaveRole("status");
    await expect(refusal).toHaveText(reason);
    await expect(refusal.locator("p")).toBeInViewport();
    expect((await refusal.locator("p").boundingBox())?.height).toBeGreaterThan(8);
    await expect(page.getByText(reason)).toHaveCount(1);
    await expect(select).toHaveAttribute("data-refusals", "1");
    await expect(select).toHaveValue(lindenId);
    await expect(rows).toHaveCount(1);
    await expect(card.locator("[data-inline-chip]")).toHaveText("Unsaved changes");
    await expect(title).toHaveValue(`Linden renamed ${stamp}`);

    // The refused value the select posted is not picked up later: Save keeps
    // Linden connected and saves its card with it.
    await save(page);
    await page.reload();
    await expect(select).toHaveValue(lindenId);
    await expect(rows).toHaveCount(1);
    await rows.nth(0).locator("[data-inline-toggle]").click();
    await expect(rows.nth(0).locator('input[id$="-inline-title"]')).toHaveValue(`Linden renamed ${stamp}`);

    // Refused again, then the edits are discarded: the reason goes, and the
    // same choice now goes through (#4033).
    await title.fill(`Linden again ${stamp}`);
    await expect(card.locator("[data-inline-chip]")).toHaveText("Unsaved changes");
    await select.focus();
    await select.selectOption(mapleId);
    await expect(refusal).toHaveText(reason);
    await expect(select).toHaveValue(lindenId);
    await card.locator("[data-inline-discard]").click();
    await expect(refusal).toHaveText("");
    await select.selectOption(mapleId);
    await expect(rows).toContainText(`Maple ${stamp}`);
    await expect(select).toHaveValue(mapleId);
    await expect(refusal).toHaveText("");
  });
});
