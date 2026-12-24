// @ts-check
//
// A drag that a LiveView patch lands in (assets/js/drag_patches.js).
//
// Pressing a handle blurs the field someone was in, the server answers the blur
// with a patch, and whether that patch came before or after the browser started
// the drag used to decide whether the drag happened at all. Each test here
// makes the patch land at a chosen moment with the mouse button down, and waits
// to see it on the page before the mouse goes on.
const {
  test,
  expect,
  signInAsAdmin,
  newDraftPage,
  fillSlug,
  addBlock,
  deleteContentById,
} = require("./fixtures");

const centre = async locator => {
  const box = await locator.boundingBox();
  if (!box) throw new Error("nothing to drag");
  return { x: box.x + box.width / 2, y: box.y + box.height / 2, top: box.y };
};

const press = async (page, handle) => {
  await handle.scrollIntoViewIfNeeded();
  const at = await centre(handle);
  await page.mouse.move(at.x, at.y);
  await page.mouse.down();
};

// The title is shown in the preview, by the server.
const patchEditor = async (page, title) => {
  await page.fill('input[name$="[title]"]', title);
  await expect(page.locator("article:visible h2.text-2xl")).toHaveText(title);
};

test.describe("in the content editor", () => {
  let id;

  test.beforeEach(async ({ page }) => {
    await signInAsAdmin(page);
    id = await newDraftPage(page);
    await fillSlug(page, `e2e-drag-patch-${Date.now()}`);
  });

  test.afterEach(async ({ page }) => {
    // A test that failed mid-drag still holds the button, and no click lands.
    await page.mouse.up();
    await deleteContentById(page, "page", id);
  });

  const headings = page => page.locator("article:visible h2:not(.text-2xl)");
  const cards = page => page.locator("#blocks-sortable > [data-sort-id]");

  const twoHeadings = async page => {
    await addBlock(page, "heading");
    await addBlock(page, "heading");
    const areas = page.locator('#blocks-sortable textarea[name$="[text]"]');
    await expect(areas).toHaveCount(2);
    await areas.nth(0).fill("First");
    await areas.nth(1).fill("Second");
    await expect(headings(page)).toHaveText(["First", "Second"]);
  };

  test("a patch between the press and the first movement doesn't stop the drag", async ({
    page,
  }) => {
    await twoHeadings(page);
    const handles = page.locator("#blocks-sortable [data-drag-handle]");

    await press(page, handles.nth(1));
    await patchEditor(page, "Before the drag");
    await expect(cards(page).nth(1)).toHaveAttribute("draggable", "true");

    const target = await centre(handles.nth(0));
    await page.mouse.move(target.x, target.top - 12, { steps: 12 });
    await page.mouse.up();

    await expect(headings(page)).toHaveText(["Second", "First"]);
    await expect(cards(page).first()).not.toHaveClass(/sortable-chosen|opacity-40/);
  });

  test("a patch while a block hangs over its new place doesn't put it back", async ({ page }) => {
    await twoHeadings(page);
    const handles = page.locator("#blocks-sortable [data-drag-handle]");
    const texts = () =>
      page
        .locator('#blocks-sortable textarea[name$="[text]"]')
        .evaluateAll(areas => areas.map(area => /** @type {HTMLTextAreaElement} */ (area).value));

    const target = await centre(handles.nth(0));
    await press(page, handles.nth(1));
    await page.mouse.move(target.x, target.top - 12, { steps: 12 });
    await expect.poll(texts).toEqual(["Second", "First"]);

    await patchEditor(page, "During the drag");
    expect(await texts()).toEqual(["Second", "First"]);
    // Let go right there: another movement would have moved the block again.
    await page.mouse.up();

    await expect(headings(page)).toHaveText(["Second", "First"]);
  });

  test("a nested block keeps its new column across a patch", async ({ page }) => {
    await addBlock(page, "columns");
    await page
      .locator('button[phx-click="col_add_child"][phx-value-col="0"][phx-value-type="heading"]')
      .click();
    const lists = page.locator("[data-col-list]");
    await expect(lists.nth(0).locator("[data-child-id]")).toHaveCount(1);

    await press(page, lists.nth(0).locator("[data-child-handle]"));
    await patchEditor(page, "Before the drag");

    const target = await centre(lists.nth(1));
    await page.mouse.move(target.x, target.y, { steps: 12 });
    await expect(lists.nth(1).locator("[data-child-id]")).toHaveCount(1);

    await patchEditor(page, "During the drag");
    await expect(lists.nth(1).locator("[data-child-id]")).toHaveCount(1);
    await page.mouse.up();

    // A patch after the drop shows where the server has it.
    await patchEditor(page, "After the drag");
    await expect(lists.nth(0).locator("[data-child-id]")).toHaveCount(0);
    await expect(lists.nth(1).locator("[data-child-id]")).toHaveCount(1);

    // And the lists still take a drag, their sorters rebuilt after the last.
    const back = await centre(lists.nth(0));
    await press(page, lists.nth(1).locator("[data-child-handle]"));
    await page.mouse.move(back.x, back.y, { steps: 12 });
    await page.mouse.up();
    await patchEditor(page, "And back");
    await expect(lists.nth(0).locator("[data-child-id]")).toHaveCount(1);
  });
});

// Its rows have no id, only `data-sort-id`.
test("a menu item keeps its new place across a patch", async ({ page }) => {
  await signInAsAdmin(page);
  const key = `drag-${Date.now()}`;
  await page.goto("/editor/menus");
  await page.fill('#new-menu-form input[name="menu[name]"]', key);
  await page.fill('#new-menu-form input[name="menu[key]"]', key);
  await page.getByRole("button", { name: "Create menu" }).click();

  const menu = page.locator("tr", { hasText: key });
  const labels = page.locator("#menu-level-root > li p.font-medium");
  try {
    for (const label of ["One", "Two", "Three"]) {
      await page.fill('#new-item-form input[name="item[label]"]', label);
      await page.selectOption('#new-item-form select[name="item[link_type]"]', "url");
      await page.fill('#new-item-form input[name="item[url]"]', "https://example.com");
      await page.getByRole("button", { name: "Add item" }).click();
      await expect(labels.last()).toHaveText(label);
    }

    const rows = page.locator("#menu-level-root > li");
    const target = await centre(rows.nth(0).locator("[data-drag-handle]"));
    await press(page, rows.nth(2).locator("[data-drag-handle]"));
    // SortableJS passes over a row while it is still sliding, so the pointer
    // keeps moving until the item is past both.
    await expect(async () => {
      await page.mouse.move(target.x, target.y + 6);
      await page.mouse.move(target.x, target.y - 6, { steps: 4 });
      expect(await labels.allTextContents()).toEqual(["Three", "One", "Two"]);
    }).toPass();

    // Opens a form in the row, by a patch, without the mouse.
    await rows.nth(1).getByRole("button", { name: "Edit" }).dispatchEvent("click");
    await expect(rows.nth(1).locator("form")).toBeVisible();
    await expect(labels).toHaveText(["Three", "One", "Two"]);
    await page.mouse.up();

    await page.reload();
    await expect(labels).toHaveText(["Three", "One", "Two"]);
  } finally {
    await page.mouse.up();
    await page.goto("/editor/menus");
    page.once("dialog", dialog => dialog.accept());
    await menu.getByRole("button", { name: "Delete menu" }).click();
    await expect(menu).toHaveCount(0);
  }
});
