// @ts-check
// Typing in the content editor after a temporary role has ended, while the
// database does not answer whether the person may stay
// (`KilnCMSWeb.RoleExpiry`). The page takes nothing in then; what was typed
// stays on screen and is saved once there is an answer.
const {
  test,
  expect,
  signInAsAdmin,
  signInAsEditor,
  newDraftPage,
  newGuardedContext,
  waitForLiveConnected,
  addBlock,
  save,
  deleteContentById,
} = require("./fixtures");
const { sql } = require("./database");

const TITLE = 'input[name="form[title]"]';
const CITATION = 'input[name="form[blocks][0][citation]"]';
const RICH = '[phx-hook="RichText"] .ProseMirror';
const NOTICE = "#undecided-notice";

// Long enough to open the page on a busy host.
const ROLE_SECONDS = 8;

const away = () => sql("ALTER TABLE pages RENAME TO pages_away");
const back = () => sql("ALTER TABLE IF EXISTS pages_away RENAME TO pages");
const role = value =>
  sql(`UPDATE users SET ${value} WHERE email = '${process.env.EDITOR_EMAIL || "editor@kiln.test"}'`);

test.describe("text typed while nobody can say who may stay", () => {
  let id;
  let admin;

  test.beforeEach(async ({ page, browser }) => {
    test.slow();
    id = null;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await addBlock(admin.page, "quote");
    await admin.page.fill('textarea[name="form[blocks][0][text]"]', "Words");
    await addBlock(admin.page, "rich_text");
    await admin.page.fill(TITLE, "Before");
    await save(admin.page);

    await signInAsEditor(page);
  });

  test.afterEach(async () => {
    back();
    role("granted_role = NULL, granted_role_expires_at = NULL");
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
  });

  // The editor's page, `ready`, at the moment it can't be judged.
  async function openUndecided(page, ready = async () => {}) {
    const ends = `now() at time zone 'utc' + interval '${ROLE_SECONDS} seconds'`;
    role(`granted_role = 'admin', granted_role_expires_at = ${ends}`);
    await page.goto(`/editor/content/page/${id}`);
    await waitForLiveConnected(page);
    await expect(page.locator(RICH)).toBeVisible();
    await ready();
    await page.evaluate(() => (/** @type {any} */ (window).samePage = true));
    away();
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 15000 });
  }

  async function typeEverywhere(page) {
    await page.locator(TITLE).fill("Typed title");
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
    await page.locator(CITATION).fill("Typed citation");
    await page.keyboard.press("Tab");
  }

  async function expectTyped(page, options) {
    await expect(page.locator(TITLE)).toHaveValue("Typed title", options);
    await expect(page.locator(RICH)).toHaveText("Typed prose", options);
    await expect(page.locator(CITATION)).toHaveValue("Typed citation", options);
  }

  // Read by a page that was never part of the edit.
  async function expectSaved(options) {
    await expect(async () => {
      await admin.page.goto(`/editor/content/page/${id}`);
      await expect(admin.page.locator(RICH)).toBeVisible();
      await expectTyped(admin.page, { timeout: 500 });
    }).toPass(options);
  }

  test("stays, and is saved once there is an answer", async ({ page }) => {
    await openUndecided(page);
    await typeEverywhere(page);
    // Asked again, more than once, and every push answered.
    await page.waitForTimeout(7000);
    await expect(page.locator(NOTICE)).toBeVisible();
    await expectTyped(page);

    back();
    await expect(page.locator(NOTICE)).toBeHidden();
    await expectTyped(page);
    await expect(page.locator('form[id$="-editor"]')).toHaveAttribute("data-dirty", "false");
    await expectSaved({ timeout: 10000 });
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
    expect(await page.evaluate(() => /** @type {any} */ (window).samePage)).toBe(true);

    // Nothing is left to ask about, the rich text included.
    let asked = false;
    page.on("dialog", dialog => ((asked = true), dialog.accept()));
    await page.goto("/editor");
    expect(asked).toBe(false);
  });

  test("in a panel with a change event of its own stays too", async ({ page }) => {
    const note = page.locator('[name="task_note"]');
    await openUndecided(page, async () => {
      await page.click('[phx-click="switch_inspector_tab"][phx-value-tab="settings"]');
      await page.locator('[phx-click="task_assign_open"]').evaluate(el => /** @type {any} */ (el).click());
      await expect(note).toBeAttached();
    });
    await note.fill("Typed note");
    await page.locator(TITLE).fill("Typed title");
    await page.keyboard.press("Tab");
    await page.waitForTimeout(500);

    back();
    await expect(page.locator(NOTICE)).toBeHidden();
    // A later patch brings what the server has.
    await page.locator(CITATION).fill("Typed later");
    await page.keyboard.press("Tab");
    await page.waitForTimeout(3000);
    await expect(note).toHaveValue("Typed note");
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  // LiveView draws the page for an upload, over what was typed.
  test("is still there after a picture was picked, dropped or pasted", async ({ page }) => {
    const picker = page.locator("#image-picker-dialog");
    const picture = { name: "late.png", mimeType: "image/png", buffer: Buffer.from("late") };
    const files = () =>
      page.evaluateHandle(() => {
        const data = new DataTransfer();
        data.items.add(new File(["late"], "late.png", { type: "image/png" }));
        return data;
      });

    const openPicker = async () => {
      await page
        .locator('[phx-click="open_featured_picker"]')
        .evaluate(el => /** @type {any} */ (el).click());
      await expect(picker).toBeVisible();
    };

    await openUndecided(page, async () => {
      await page.click('[phx-click="switch_inspector_tab"][phx-value-tab="settings"]');
      await openPicker();
    });
    await page.locator(CITATION).evaluate(el => {
      /** @type {any} */ (el).value = "Typed citation";
      el.dispatchEvent(new Event("input", { bubbles: true }));
    });
    await page.evaluate(() => {
      const seen = ((/** @type {any} */ (window)).seen = { again: 0, pushed: 0 });
      new MutationObserver(() => seen.again++).observe(
        /** @type {any} */ (document.querySelector("#undecided-notice")),
        { childList: true }
      );
      document.addEventListener("track-uploads", () => seen.pushed++);
    });
    const again = () => page.evaluate(() => /** @type {any} */ (window).seen.again);

    // No file dialog.
    let dialogs = 0;
    page.on("filechooser", () => dialogs++);
    await picker.locator("[phx-drop-target]").click();
    await expect.poll(again).toBe(1);
    // One that was open already.
    await picker.locator('input[type="file"]').setInputFiles(picture);
    await expect.poll(again).toBeGreaterThan(1);
    let before = await again();
    await picker
      .locator("[phx-drop-target]")
      .dispatchEvent("drop", { dataTransfer: await files() });
    await expect.poll(again).toBeGreaterThan(before);
    for (const type of ["paste", "drop"]) {
      before = await again();
      await page.locator(RICH).evaluate(
        (el, [type, data]) => {
          const box = el.getBoundingClientRect();
          const init = { bubbles: true, cancelable: true, clientX: box.x + 5, clientY: box.y + 5 };
          el.dispatchEvent(
            type === "paste"
              ? new ClipboardEvent("paste", { ...init, clipboardData: data })
              : new DragEvent("drop", { ...init, dataTransfer: data })
          );
        },
        /** @type {any} */ ([type, await files()])
      );
      await expect.poll(again).toBeGreaterThan(before);
    }

    await page.waitForTimeout(1000);
    expect(dialogs).toBe(0);
    expect(await page.evaluate(() => /** @type {any} */ (window).seen.pushed)).toBe(0);
    await expect(page.getByText("late.png")).toHaveCount(0);
    await expect(page.locator(CITATION)).toHaveValue("Typed citation");
    // Not under the picker.
    const top = await page.locator(NOTICE).evaluate(el => {
      const box = el.getBoundingClientRect();
      const hit = document.elementFromPoint(box.x + box.width / 2, box.y + box.height / 2);
      return el.contains(hit);
    });
    expect(top).toBe(true);

    back();
    await expect(page.locator(NOTICE)).toBeHidden();
    await expect(page.locator(CITATION)).toHaveValue("Typed citation");
    await expect(async () => {
      await admin.page.goto(`/editor/content/page/${id}`);
      await expect(admin.page.locator(CITATION)).toHaveValue("Typed citation", { timeout: 500 });
    }).toPass({ timeout: 10000 });

    // Uploads work again, in the picker that was closed with the ended role.
    await openPicker();
    const chooser = page.waitForEvent("filechooser");
    await picker.locator("[phx-drop-target]").click();
    await chooser;
  });

  test("outlives the page's process when no answer comes", async ({ page }) => {
    test.setTimeout(180000);
    const nonce = async () =>
      (await page.locator('input[name="_form_version"]').inputValue()).split("-")[0];
    await openUndecided(page);
    await typeEverywhere(page);
    const before = await nonce();

    // Given up after a minute; then no page can be mounted either.
    await expect(page.locator("#server-error, #client-error").filter({ visible: true })).toBeVisible({
      timeout: 80000,
    });
    await expect(page.locator(NOTICE)).toBeHidden();
    await page.waitForTimeout(15000);
    await expectTyped(page);

    back();
    await expect.poll(nonce, { timeout: 40000 }).not.toBe(before);
    await expectTyped(page);
    await expectSaved({ timeout: 15000 });
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
    expect(await page.evaluate(() => /** @type {any} */ (window).samePage)).toBe(true);
  });
});
