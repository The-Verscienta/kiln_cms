// @ts-check
//
// The History panel's Changes list and its preview dialog: the saves the
// block event log recorded for a document, and the blocks as one of them left
// it. LiveViewTest covers who is shown the list and what a preview may be
// asked for (test/kiln_cms_web/live/content_editor_changes_test.exs); this
// spec is where a browser lays the list and the dialog out, at the desktop
// width and at a phone's, where the inspector rail drops under the document
// and a row has a few hundred pixels to hold its summary and its button.
const {
  test,
  expect,
  signInAsAdmin,
  newDraftPage,
  addBlock,
  save,
  deleteContentById,
} = require("./fixtures");

// Two saves that each change the one heading block, so the log holds two
// states to tell apart. Returns the document's id for cleanup.
async function draftWithTwoStates(page) {
  const id = await newDraftPage(page);
  await addBlock(page, "heading");
  const text = page.locator('#blocks-sortable textarea[name$="[text]"]');
  await expect(text).toHaveCount(1);
  await text.fill("First state");
  await save(page);
  await text.fill("Second state");
  await save(page);
  // The flash sits over the top of the page, where the dialog's title and
  // Close button will be; dismiss it as `newDraftContent` does.
  const flash = page.locator("#flash-info");
  await flash.click();
  await expect(flash).toBeHidden();
  return id;
}

async function openHistory(page) {
  const tab = page.locator('#inspector-tabs button[role="tab"][phx-value-tab="history"]');
  await tab.click();
  await expect(tab).toHaveAttribute("aria-selected", "true");
  await expect(page.locator("#history-changes-list")).toBeVisible();
}

// A box lies inside another, to the pixel a browser rounds to.
function within(inner, outer) {
  return (
    inner.x >= outer.x - 1 &&
    inner.y >= outer.y - 1 &&
    inner.x + inner.width <= outer.x + outer.width + 1 &&
    inner.y + inner.height <= outer.y + outer.height + 1
  );
}

async function box(locator) {
  const found = await locator.boundingBox();
  if (!found) throw new Error("no box: the element is not rendered");
  return found;
}

// The page itself must not scroll sideways: a row or a dialog wider than the
// screen shows up here before it shows up anywhere else.
async function expectNoSidewaysScroll(page) {
  const overflow = await page.evaluate(
    () => document.documentElement.scrollWidth - document.documentElement.clientWidth,
  );
  expect(overflow).toBeLessThanOrEqual(0);
}

async function expectListFits(page) {
  const viewport = page.viewportSize();
  if (!viewport) throw new Error("no viewport");
  const screen = { x: 0, y: 0, width: viewport.width, height: Number.MAX_SAFE_INTEGER };
  const list = page.locator("#history-changes-list");
  const listBox = await box(list);
  expect(within(listBox, screen)).toBe(true);

  const rows = list.locator("> li");
  const count = await rows.count();
  for (let i = 0; i < count; i++) {
    const row = rows.nth(i);
    const rowBox = await box(row);
    const button = await box(row.getByRole("button"));
    const text = await box(row.locator("> span"));
    expect(within(rowBox, listBox)).toBe(true);
    expect(within(button, rowBox)).toBe(true);
    // The summary and the button share the row without overlapping.
    expect(text.x + text.width).toBeLessThanOrEqual(button.x + 1);
    // WCAG 2.2's minimum target size (2.5.8): 24 by 24 CSS pixels.
    expect(button.width).toBeGreaterThanOrEqual(24);
    expect(button.height).toBeGreaterThanOrEqual(24);
  }
  await expectNoSidewaysScroll(page);
}

async function expectDialogFits(page) {
  const viewport = page.viewportSize();
  if (!viewport) throw new Error("no viewport");
  const screen = { x: 0, y: 0, width: viewport.width, height: viewport.height };
  const panel = page.locator('#change-preview-dialog[role="dialog"]');
  await expect(panel).toBeVisible();
  expect(within(await box(panel), screen)).toBe(true);

  // The title names the save by its time: cut short, it names nothing.
  const title = page.locator("#change-preview-dialog-title");
  const cut = await title.evaluate(el => el.scrollWidth - el.clientWidth);
  expect(cut).toBeLessThanOrEqual(0);

  // The note starts beside its icon, not on a line of its own under it.
  const icon = await box(panel.locator(".hero-clock"));
  const note = await box(page.locator("#change-preview-note"));
  expect(icon.x + icon.width).toBeLessThanOrEqual(note.x + 1);
  expect(Math.abs(icon.y - note.y)).toBeLessThanOrEqual(8);

  const close = await box(panel.getByRole("button", { name: "Close" }));
  expect(within(close, screen)).toBe(true);
  // The past blocks are read inside the dialog, not past its edge.
  const blocks = page.locator("#change-preview-blocks");
  const blocksBox = await box(blocks);
  expect(blocksBox.x).toBeGreaterThanOrEqual(0);
  expect(blocksBox.x + blocksBox.width).toBeLessThanOrEqual(viewport.width + 1);
  await expectNoSidewaysScroll(page);
}

async function journey(page) {
  const id = await draftWithTwoStates(page);
  try {
    await openHistory(page);

    const rows = page.locator("#history-changes-list > li");
    // Newest first: the save that retyped the heading leads.
    await expect(rows.first()).toContainText("1 block edited");
    expect(await rows.count()).toBeGreaterThanOrEqual(2);
    await expectListFits(page);

    const dialog = page.locator("#change-preview-dialog");
    const blocks = page.locator("#change-preview-blocks");

    // The save before the last one: the document as it was then.
    await rows.nth(1).getByRole("button").click();
    await expect(blocks).toContainText("First state");
    await expect(blocks).not.toContainText("Second state");
    await expect(dialog).toContainText("Read-only");
    await expectDialogFits(page);

    await dialog.getByRole("button", { name: "Close" }).click();
    await expect(blocks).toHaveCount(0);

    // The last save: the document as it is.
    await rows.first().getByRole("button").click();
    await expect(blocks).toContainText("Second state");
    await expect(blocks).not.toContainText("First state");
    await page.keyboard.press("Escape");
    await expect(blocks).toHaveCount(0);

    // A preview restores nothing: the editor still holds the last state.
    await expect(page.locator('#blocks-sortable textarea[name$="[text]"]')).toHaveValue(
      "Second state",
    );
  } finally {
    await deleteContentById(page, "page", id);
  }
}

test.beforeEach(async ({ page }) => {
  await signInAsAdmin(page);
});

test("the Changes list previews a past save", async ({ page }) => {
  await journey(page);
});

test.describe("at a phone's width", () => {
  test.use({ viewport: { width: 390, height: 844 } });

  test("the Changes list and its preview fit the screen", async ({ page }) => {
    await journey(page);
  });
});
