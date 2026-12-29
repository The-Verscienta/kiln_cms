// @ts-check
// Typing while the person's memberships can't be read (`KilnCMSWeb.AccessHold`):
// the page takes nothing in, keeps what is typed, and saves it once they can be. No
// session ends, and no role except where a test says so.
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

const TITLE = 'input[name="form[title]"]';
const QUOTE_INPUT = 'textarea[name="form[blocks][0][text]"]';
const EDITOR_RICH = '[phx-hook="RichText"] .ProseMirror';
const QUOTE = 'blockquote[phx-hook="InlineText"]';
const RICH = '[phx-hook="InlineRichText"] .ProseMirror';
const STATE = "#in-context-save-state";
const NOTICE = "#undecided-notice";

const away = () => sql("ALTER TABLE org_memberships RENAME TO org_memberships_away");
const back = () => sql("ALTER TABLE IF EXISTS org_memberships_away RENAME TO org_memberships");

// An admin of the site for some seconds, and an editor after them.
const adminFor = seconds =>
  sql(`INSERT INTO org_memberships
         (user_id, organization_id, role, granted_role, granted_role_expires_at)
       SELECT u.id, o.id, 'editor', 'admin',
              now() at time zone 'utc' + interval '${seconds} seconds'
       FROM users u, organizations o WHERE u.email = '${EDITOR.email}' AND o.slug = 'default'`);
const noMembership = () =>
  sql(`DELETE FROM org_memberships
       WHERE user_id = (SELECT id FROM users WHERE email = '${EDITOR.email}')`);

// How long the server goes by what it read last (`Scoping`), and a little more.
const REMEMBERED_MS = 6000;

test.describe("text typed while access can't be read", () => {
  let id;
  let slug;
  let admin;

  test.beforeEach(async ({ page, browser }) => {
    test.slow();
    id = null;
    slug = `e2e-access-${Date.now()}`;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: "Before", slug });
    await addBlock(admin.page, "quote");
    await admin.page.fill(QUOTE_INPUT, "Before");
    await addBlock(admin.page, "rich_text");
    await save(admin.page);
    await signInAsEditor(page);
  });

  test.afterEach(async () => {
    back();
    noMembership();
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
  });

  const open = async (page, path) => {
    await page.goto(path);
    await waitForLiveConnected(page);
    await page.evaluate(() => (/** @type {any} */ (window).samePage = true));
  };

  const unreadable = async page => {
    away();
    await page.waitForTimeout(REMEMBERED_MS);
  };

  const samePage = page => page.evaluate(() => /** @type {any} */ (window).samePage === true);

  // The line drops, and the page can't be joined for a while: LiveView would load it
  // again.
  const dropLineUnjoined = async page => {
    const refused = page.locator("[data-phx-main].phx-server-error");
    await page.evaluate(() => {
      const { liveSocket } = /** @type {any} */ (window);
      liveSocket.disconnect(() => liveSocket.connect());
    });
    await expect(refused).toHaveCount(1, { timeout: 15000 });
    await page.waitForTimeout(12000);
    expect(await samePage(page)).toBe(true);
  };

  const typeInEditor = async page => {
    await page.locator(TITLE).fill("Typed title");
    await page.locator(EDITOR_RICH).click();
    await page.keyboard.type("Typed prose");
    await page.locator(QUOTE_INPUT).fill("Typed quote");
    await page.keyboard.press("Tab");
  };

  const expectInEditor = async page => {
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
    await expect(page.locator(EDITOR_RICH)).toHaveText("Typed prose");
    await expect(page.locator(QUOTE_INPUT)).toHaveValue("Typed quote");
  };

  const expectEditorSaved = async page => {
    await expectInEditor(page);
    await expect(page.locator('form[id$="-editor"]')).toHaveAttribute("data-dirty", "false", {
      timeout: 30000,
    });
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    expect(await samePage(page)).toBe(true);
    await open(page, `/editor/content/page/${id}`);
    await expectInEditor(page);
  };

  test("in the content editor", async ({ page }) => {
    await open(page, `/editor/content/page/${id}`);
    await expect(page.locator(EDITOR_RICH)).toBeVisible();
    await unreadable(page);
    await typeInEditor(page);
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(6000);
    await expect(page.locator(NOTICE)).toBeVisible();
    await expectInEditor(page);

    back();
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectEditorSaved(page);
  });

  test("in the content editor, with Save pressed meanwhile", async ({ page }) => {
    await open(page, `/editor/content/page/${id}`);
    await expect(page.locator(EDITOR_RICH)).toBeVisible();
    await unreadable(page);
    await typeInEditor(page);
    await page.locator('button[type="submit"]:has-text("Save")').first().click();
    await expect(page.locator(NOTICE)).toBeVisible();
    back();
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectEditorSaved(page);
  });

  // Long enough to open the page and type on a busy host. The memberships can only be
  // read once the role has ended, so it is always the hold that finds it ended.
  const ROLE_SECONDS = 25;

  test("in the content editor, whose person's temporary role ends", async ({ page }) => {
    adminFor(ROLE_SECONDS);
    const ends = Date.now() + ROLE_SECONDS * 1000;
    await open(page, `/editor/content/page/${id}`);
    await expect(page.locator(EDITOR_RICH)).toBeVisible();
    await unreadable(page);
    await typeInEditor(page);
    await expect(page.locator(NOTICE)).toBeVisible();
    expect(Date.now()).toBeLessThan(ends);
    await page.waitForTimeout(ends - Date.now() + 500);
    await expect(page.locator(NOTICE)).toBeVisible();

    back();
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await expectEditorSaved(page);
  });

  test("in the content editor, whose line drops as well", async ({ page }) => {
    await open(page, `/editor/content/page/${id}`);
    await expect(page.locator(EDITOR_RICH)).toBeVisible();
    await unreadable(page);
    await typeInEditor(page);
    await expect(page.locator(NOTICE)).toBeVisible();
    await dropLineUnjoined(page);
    await expectInEditor(page);

    back();
    await expect(page.locator("[data-phx-main].phx-connected")).toHaveCount(1, { timeout: 45000 });
    await expectEditorSaved(page);
  });

  const typeInPlace = async page => {
    await page.locator(QUOTE).fill("Typed quote");
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
  };

  const expectInPlace = async page => {
    await expect(page.locator(QUOTE)).toHaveText("Typed quote");
    await expect(page.locator(RICH)).toHaveText("Typed prose");
  };

  const expectPlaceSaved = async page => {
    await expect(page.locator(STATE)).toHaveAttribute("data-state", "saved", { timeout: 30000 });
    await expectInPlace(page);
    expect(await samePage(page)).toBe(true);
    await open(page, `/editor/site/page/${slug}`);
    await expectInPlace(page);
  };

  test("on the page edited in place", async ({ page }) => {
    await open(page, `/editor/site/page/${slug}`);
    await expect(page.locator(RICH)).toBeVisible();
    await unreadable(page);
    await typeInPlace(page);
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 15000 });
    back();
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectPlaceSaved(page);
  });

  test("on the page edited in place, whose line drops as well", async ({ page }) => {
    await open(page, `/editor/site/page/${slug}`);
    await expect(page.locator(RICH)).toBeVisible();
    await unreadable(page);
    await typeInPlace(page);
    await dropLineUnjoined(page);
    await expectInPlace(page);
    back();
    await expect(page.locator("[data-phx-main].phx-connected")).toHaveCount(1, { timeout: 45000 });
    await expectPlaceSaved(page);
  });
});
