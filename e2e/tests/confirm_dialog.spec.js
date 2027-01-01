// @ts-check
// The console's own confirmation dialog (assets/js/confirm_dialog.js).
const {
  test,
  expect,
  signInAsAdmin,
  waitForLiveConnected,
  newDraftPage,
  confirmDialog,
  acceptConfirm,
} = require("./fixtures");

/** @type {string[]} */
let native;

// A control of the page's own making, so that a test can change it under the
// open dialog. LiveView's click handler is the real one; the event name is one
// no view knows, so a test counts clicks instead of sending them.
async function plant(page, attributes = {}) {
  await page.evaluate(given => {
    const button = document.createElement("button");
    button.id = "planted";
    button.type = "button";
    button.textContent = "Planted";
    const all = { "data-confirm": "Delete this? It is gone for good.", ...given };
    for (const [key, value] of Object.entries(all)) button.setAttribute(key, value);
    document.querySelector("main")?.prepend(button);
    // phoenix_html drops an unanswered click on the window, ahead of a listener
    // added this late, so what arrives here is what LiveView would act on.
    const w = /** @type {any} */ (window);
    w.planted = 0;
    if (w.counting) return;
    w.counting = true;
    window.addEventListener("click", e => {
      if (/** @type {Element} */ (e.target).id === "planted") w.planted += 1;
    });
  }, attributes);
  return page.locator("#planted");
}
const replays = page => page.evaluate(() => /** @type {any} */ (window).planted);

test.describe("the confirmation dialog", () => {
  test.beforeEach(async ({ page }) => {
    native = [];
    page.on("dialog", dialog => {
      native.push(dialog.message());
      return dialog.dismiss();
    });
    await signInAsAdmin(page);
    await page.goto("/editor/menus");
    await waitForLiveConnected(page);
  });

  test.afterEach(() => expect(native).toEqual([]));

  test("names the action, starts on Cancel, and does nothing until agreed to", async ({ page }) => {
    const button = await plant(page, {
      "data-confirm-action": "Delete menu",
      "data-confirm-danger": "",
    });
    await button.click();

    const dialog = page.getByRole("alertdialog", { name: "Delete this?" });
    await expect(dialog).toBeVisible();
    await expect(dialog).toHaveAccessibleDescription("It is gone for good.");
    await expect(dialog.getByRole("button", { name: "Delete menu" })).toHaveClass(/btn-danger-fill/);
    await expect(dialog.getByRole("button", { name: "Cancel" })).toBeFocused();
    expect(await replays(page)).toBe(0);

    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(dialog).toBeHidden();
    await expect(button).toBeFocused();
    expect(await replays(page)).toBe(0);

    await button.click();
    expect(await acceptConfirm(page)).toBe("Delete this? It is gone for good.");
    expect(await replays(page)).toBe(1);
  });

  test("an ordinary action starts on its own button", async ({ page }) => {
    const button = await plant(page, { "data-confirm-action": "Publish now" });
    await button.click();
    const accept = confirmDialog(page).getByRole("button", { name: "Publish now" });
    await expect(accept).toHaveClass(/btn-primary/);
    await expect(accept).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(confirmDialog(page)).toHaveCount(0);
    expect(await replays(page)).toBe(1);
  });

  test("a held Enter and a double click are not answers", async ({ page }) => {
    const button = await plant(page, { "data-confirm-action": "Publish now" });
    await button.focus();
    await page.keyboard.down("Enter");
    await expect(confirmDialog(page)).toBeVisible();
    await page.keyboard.down("Enter");
    await page.keyboard.down("Enter");
    await page.keyboard.up("Enter");
    await expect(confirmDialog(page)).toBeVisible();

    await confirmDialog(page).locator("[data-confirm-accept]").dispatchEvent("click", { detail: 2 });
    await expect(confirmDialog(page)).toBeVisible();
    expect(await replays(page)).toBe(0);
  });

  test("Escape says no, and a click outside is no answer", async ({ page }) => {
    const button = await plant(page);
    await button.click();
    await page.mouse.click(5, 5);
    await expect(confirmDialog(page)).toBeVisible();
    await page.keyboard.press("Tab");
    await page.keyboard.press("Tab");
    await page.keyboard.press("Tab");
    // The page beneath is inert, so focus is in the dialog or the browser's own
    // toolbar, never on a control of the page.
    expect(
      await page.evaluate(() => {
        const at = document.activeElement;
        return at === document.body || !!at?.closest("#confirm-dialog");
      }),
    ).toBe(true);
    await page.keyboard.press("Escape");
    await expect(confirmDialog(page)).toHaveCount(0);
    expect(await replays(page)).toBe(0);
  });

  test("a control that changed meanwhile is not used", async ({ page }) => {
    for (const change of [
      el => el.setAttribute("phx-value-id", "2"),
      el => el.setAttribute("data-confirm", "Delete this? Two pages use it."),
      el => el.remove(),
    ]) {
      await page.locator("#planted").evaluateAll(all => all.forEach(el => el.remove()));
      const button = await plant(page, { "phx-value-id": "1", "data-confirm-danger": "" });
      await button.click();
      await button.evaluate(change);
      const dialog = confirmDialog(page);
      await dialog.locator("[data-confirm-accept]").click();
      await expect(dialog).toContainText("nothing was done");
      await expect(dialog.locator("[data-confirm-accept]")).toBeHidden();
      await dialog.getByRole("button", { name: "Close" }).click();
      await expect(dialog).toHaveCount(0);
      expect(await replays(page)).toBe(0);
    }
  });

  test("deletes a real menu, once", async ({ page }) => {
    const name = `Confirm ${Date.now()}`;
    await page.fill('#new-menu-form input[name$="[name]"]', name);
    await page.fill('#new-menu-form input[name$="[key]"]', `confirm_${Date.now()}`);
    await page.getByRole("button", { name: "Create menu" }).click();
    await page.waitForURL(/\/editor\/menus\/[0-9a-f-]+$/);
    await page.goto("/editor/menus");
    await waitForLiveConnected(page);
    const remove = page.locator("tr").filter({ hasText: name }).getByRole("button", { name: "Delete menu" });
    await expect(remove).toHaveCount(1);
    await remove.click();
    await confirmDialog(page).getByRole("button", { name: "Cancel" }).click();
    await expect(remove).toHaveCount(1);
    await remove.click();
    await acceptConfirm(page);
    await expect(remove).toHaveCount(0);
  });

  test("from a row's menu, focus returns to the button that opens it", async ({ page }) => {
    await page.goto("/editor");
    await waitForLiveConnected(page);
    const opener = page.locator('[popovertarget^="row-menu-"]:not([popovertargetaction])').first();
    await opener.click();
    await page.locator('[popover]:popover-open button[phx-click="move_to_trash"]').click();
    const dialog = confirmDialog(page);
    await expect(dialog).toContainText("to trash?");
    await dialog.getByRole("button", { name: "Cancel" }).click();
    await expect(opener).toBeFocused();
  });

  test("leaving the editor with unsaved text asks here, and either answer holds", async ({ page }) => {
    await newDraftPage(page);
    const form = page.locator('form[id$="-editor"]');
    // Held dirty by hand: autosave would otherwise win the race.
    const leave = async () => {
      await form.evaluate(el => (el.dataset.dirty = "true"));
      await page.locator('a[data-phx-link][href="/editor"]').first().click();
    };
    const here = page.url();
    await leave();
    await confirmDialog(page).getByRole("button", { name: "Keep editing" }).click();
    await expect(confirmDialog(page)).toHaveCount(0);
    expect(page.url()).toBe(here);

    await leave();
    await confirmDialog(page).getByRole("button", { name: "Leave without saving" }).click();
    await expect(page).toHaveURL(/\/editor$/);
  });

  test("the buttons are fingertip-sized and the dialog fits a phone", async ({ browser }) => {
    const context = await browser.newContext({
      viewport: { width: 360, height: 640 },
      hasTouch: true,
      isMobile: true,
    });
    const page = await context.newPage();
    try {
      await page.goto("/sign-in");
      await page.evaluate(() => {
        const button = document.createElement("button");
        button.id = "planted";
        button.setAttribute("data-confirm", `Delete ${"long".repeat(20)}? ${"And so on. ".repeat(20)}`);
        button.setAttribute("data-confirm-action", "Reset two-step sign-in");
        document.body.prepend(button);
        button.click();
      });
      const box = await confirmDialog(page).boundingBox();
      expect(box && box.x >= 0 && box.x + box.width <= 360).toBe(true);
      expect(await confirmDialog(page).evaluate(el => el.scrollWidth <= el.clientWidth)).toBe(true);
      for (const one of await confirmDialog(page).getByRole("button").all()) {
        expect((await one.boundingBox())?.height).toBeGreaterThanOrEqual(44);
      }
    } finally {
      await context.close();
    }
  });
});
