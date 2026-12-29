// @ts-check
// Typing into the page edited in place while the server takes nothing in
// (`KilnCMSWeb.PageHold`), and while the line is down. The text stays on
// screen, so it has to be saved afterwards.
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
  saveDraft,
  deleteContentById,
  EDITOR,
} = require("./fixtures");
const { sql } = require("./database");

const QUOTE = 'blockquote[phx-hook="InlineText"]';
const RICH = '[phx-hook="InlineRichText"] .ProseMirror';
const NOTICE = "#undecided-notice";
const STATE = "#in-context-save-state";

// Long enough to open the page on a busy host.
const ROLE_SECONDS = 8;

const away = () => sql("ALTER TABLE pages RENAME TO pages_away");
const back = () => sql("ALTER TABLE IF EXISTS pages_away RENAME TO pages");
const role = value => sql(`UPDATE users SET ${value} WHERE email = '${EDITOR.email}'`);

test.describe("text typed in place that the server did not take", () => {
  let id;
  let slug;
  let admin;

  test.beforeEach(async ({ page, browser }) => {
    test.slow();
    id = null;
    slug = `e2e-in-place-${Date.now()}`;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: "In place", slug });
    await addBlock(admin.page, "quote");
    await admin.page.fill('textarea[name="form[blocks][0][text]"]', "Before");
    await addBlock(admin.page, "rich_text");
    await save(admin.page);
    await signInAsEditor(page);
  });

  test.afterEach(async () => {
    back();
    role("granted_role = NULL, granted_role_expires_at = NULL");
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
  });

  const open = async page => {
    await page.goto(`/editor/site/page/${slug}`);
    await waitForLiveConnected(page);
    await expect(page.locator(RICH)).toBeVisible();
  };

  const typeBoth = async page => {
    await page.locator(QUOTE).fill("Typed quote");
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
  };

  const expectSaved = async page => {
    await expect(page.locator(STATE)).toHaveAttribute("data-state", "saved", { timeout: 20000 });
    await expect(page.locator(QUOTE)).toHaveText("Typed quote");
    await expect(page.locator(RICH)).toHaveText("Typed prose");
    await open(page);
    await expect(page.locator(QUOTE)).toHaveText("Typed quote");
    await expect(page.locator(RICH)).toHaveText("Typed prose");
  };

  test("while nobody can say who may stay", async ({ page }) => {
    const ends = `now() at time zone 'utc' + interval '${ROLE_SECONDS} seconds'`;
    role(`granted_role = 'admin', granted_role_expires_at = ${ends}`);
    await open(page);
    away();
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 15000 });

    await typeBoth(page);
    await page.waitForTimeout(2500);
    await expect(page.locator(QUOTE)).toHaveText("Typed quote");
    back();

    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectSaved(page);
  });

  test("while the line is down", async ({ page }) => {
    await open(page);
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.disconnect());
    await expect(page.locator("[data-phx-main]")).not.toHaveClass(/phx-connected/);
    await typeBoth(page);
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.connect());
    await waitForLiveConnected(page);
    await expectSaved(page);
  });

  // Down until `reconnect`: a page with unsaved text connects again by itself.
  const dropLine = async page => {
    await page.evaluate(() => {
      const { liveSocket } = /** @type {any} */ (window);
      liveSocket.connect = () => {};
      liveSocket.disconnect();
    });
    await expect(page.locator("[data-phx-main]")).not.toHaveClass(/phx-connected/);
  };

  const reconnect = async page => {
    await page.evaluate(() => {
      const { liveSocket } = /** @type {any} */ (window);
      delete liveSocket.connect;
      liveSocket.connect();
    });
    await waitForLiveConnected(page);
  };

  test("never over what somebody else saved, however often the line drops", async ({ page }) => {
    await open(page);
    await dropLine(page);
    await page.locator(QUOTE).fill("Typed over the old one");
    await admin.page.goto(`/editor/site/page/${slug}`);
    await waitForLiveConnected(admin.page);
    await admin.page.locator(QUOTE).fill("Theirs");
    await admin.page.locator(QUOTE).blur();
    await expect(admin.page.locator(STATE)).toHaveAttribute("data-state", "saving");
    await expect(admin.page.locator(STATE)).toHaveAttribute("data-state", "saved");

    await reconnect(page);
    await expect(page.locator("#flash-error")).toContainText("saved elsewhere");
    await expect(page.locator(QUOTE)).toHaveText("Theirs");

    await dropLine(page);
    await reconnect(page);
    await page.waitForTimeout(3000);
    await expect(page.locator(QUOTE)).toHaveText("Theirs");
    await open(page);
    await expect(page.locator(QUOTE)).toHaveText("Theirs");

    // Typed over theirs, it is taken in again.
    await dropLine(page);
    await page.locator(QUOTE).fill("Typed over theirs");
    await reconnect(page);
    await expect(page.locator(STATE)).toHaveAttribute("data-state", "saved", { timeout: 20000 });
    await open(page);
    await expect(page.locator(QUOTE)).toHaveText("Typed over theirs");
  });

  test("a save on a slow line does not overtake text typed since the reconnect", async ({
    page,
  }) => {
    await open(page);
    await dropLine(page);
    await page.locator(QUOTE).fill("Typed quote");
    // What is sent leaves this much later, in order.
    await page.evaluate(() =>
      /** @type {any} */ (window).liveSocket.enableLatencySim(3000),
    );
    await reconnect(page);
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
    await page.getByRole("button", { name: "Save", exact: true }).click();
    await expect(page.locator("#flash-info")).toContainText("Saved.", { timeout: 20000 });
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.disableLatencySim());
    await expect(page.locator("#flash-error")).toBeHidden();
    await expectSaved(page);
  });
});
