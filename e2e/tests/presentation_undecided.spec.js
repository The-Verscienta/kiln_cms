// @ts-check
// Typing into the pane beside a preview while the server takes nothing in
// (`KilnCMSWeb.PageHold`), and while the line is down. The text stays on screen,
// so a save afterwards has to have it.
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

const NOTICE = "#undecided-notice";
const BAR = "#presentation-bar";
const RICH = '[phx-hook="InlineRichText"] .ProseMirror';
const TITLE = "#scalar-title";

// Long enough to open the page on a busy host.
const ROLE_SECONDS = 10;

const away = () => sql("ALTER TABLE pages RENAME TO pages_away");
const back = () => sql("ALTER TABLE IF EXISTS pages_away RENAME TO pages");
const role = value => sql(`UPDATE users SET ${value} WHERE email = '${EDITOR.email}'`);

test.describe("text typed beside a preview that the server did not take", () => {
  let id;
  let slug;
  let block;
  let admin;

  test.beforeEach(async ({ page, browser }) => {
    test.slow();
    id = null;
    slug = `e2e-pane-${Date.now()}`;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: "Pane", slug });
    await addBlock(admin.page, "rich_text");
    await save(admin.page);
    await admin.page.goto(`/editor/site/page/${slug}`);
    block = await admin.page
      .locator('[phx-hook="InlineRichText"]')
      .getAttribute("data-kiln-block-id");
    await signInAsEditor(page);
  });

  test.afterEach(async () => {
    back();
    role("granted_role = NULL, granted_role_expires_at = NULL");
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
  });

  // What a click in the preview sends; this suite has no front end to frame.
  const click = (page, payload) =>
    page.evaluate(value => {
      const { liveSocket } = /** @type {any} */ (window);
      const js = JSON.stringify([["push", { event: "edit_field", value }]]);
      liveSocket.execJS(document.querySelector("#presentation-bar"), js);
    }, payload);

  const open = async page => {
    await page.goto(`/editor/presentation/page/${slug}`);
    await waitForLiveConnected(page);
  };

  // The title is taken in and closed first, the text is typed later.
  const typeTitle = async page => {
    await click(page, { field: "title" });
    await page.locator(TITLE).fill("Typed title");
    await page.locator(TITLE).blur();
    await expect(page.locator(BAR)).toHaveAttribute("data-state", "unsaved");
    await click(page, { block });
    await expect(page.locator(RICH)).toBeVisible();
  };

  const typeProse = async page => {
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
    // Leaving it sends it, now and not when Save is pressed.
    await page.locator(RICH).blur();
  };

  const expectSaves = async page => {
    await expect(page.locator(RICH)).toHaveText("Typed prose");
    await expect(page.locator(BAR)).toHaveAttribute("data-state", "unsaved");
    await page.getByRole("button", { name: "Save", exact: true }).click();
    await expect(page.locator("#flash-info")).toContainText("Saved.");
    await open(page);
    await click(page, { block });
    await expect(page.locator(RICH)).toHaveText("Typed prose");
    await click(page, { field: "title" });
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
  };

  test("while nobody can say who may stay", async ({ page }) => {
    const ends = `now() at time zone 'utc' + interval '${ROLE_SECONDS} seconds'`;
    role(`granted_role = 'admin', granted_role_expires_at = ${ends}`);
    await open(page);
    await typeTitle(page);
    away();
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 20000 });

    await typeProse(page);
    await page.waitForTimeout(1500);
    await expect(page.locator(RICH)).toHaveText("Typed prose");
    back();

    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectSaves(page);
  });

  test("while the line is down", async ({ page }) => {
    await open(page);
    await typeTitle(page);
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.disconnect());
    await expect(page.locator("[data-phx-main]")).not.toHaveClass(/phx-connected/);
    await typeProse(page);
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.connect());
    await waitForLiveConnected(page);
    await expectSaves(page);
  });
});
