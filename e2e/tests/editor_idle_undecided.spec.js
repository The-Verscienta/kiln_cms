// @ts-check
// Typing in the content editor while the server can't tell whether the session
// has been idle too long (`KilnCMSWeb.IdleSession`). Another editor's save and
// presence come in meanwhile, and must not draw the page over what was typed
// (`KilnCMSWeb.PageHold`).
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
  EDITOR,
} = require("./fixtures");
const { sql } = require("./database");

const TITLE = 'input[name="form[title]"]';
const CITATION = 'input[name="form[blocks][0][citation]"]';
const RICH = '[phx-hook="RichText"] .ProseMirror';
const NOTICE = "#undecided-notice";

// Which timeout counts depends on the tier, and the tier on this table.
const away = () => sql("ALTER TABLE org_memberships RENAME TO org_memberships_away");
const back = () => sql("ALTER TABLE IF EXISTS org_memberships_away RENAME TO org_memberships");

// Longer than an administrator may be idle, shorter than anyone else.
const idleHalfAnHour = () =>
  sql(`UPDATE tokens SET last_used_at = now() at time zone 'utc' - interval '30 minutes'
       WHERE subject LIKE '%' || (SELECT id::text FROM users WHERE email = '${EDITOR.email}')`);

// A timeout counts from when it was set, so the database puts that a day back.
const setLongAgo = () =>
  sql(`CREATE OR REPLACE FUNCTION e2e_set_long_ago() RETURNS trigger LANGUAGE plpgsql AS $$
         BEGIN NEW.policy_changed_at := NEW.policy_changed_at - interval '1 day'; RETURN NEW; END $$;
       CREATE OR REPLACE TRIGGER e2e_set_long_ago BEFORE INSERT ON site_session_policy
         FOR EACH ROW EXECUTE FUNCTION e2e_set_long_ago()`);
const forgetPolicy = () =>
  sql(`DROP TRIGGER IF EXISTS e2e_set_long_ago ON site_session_policy;
       DROP FUNCTION IF EXISTS e2e_set_long_ago();
       DELETE FROM site_session_policy`);

test("text typed while the session can't be judged outlives what others do", async ({
  page,
  browser,
}) => {
  test.slow();
  const admin = await newGuardedContext(browser);
  const settings = await newGuardedContext(browser);
  let id;

  try {
    await signInAsAdmin(settings.page);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await addBlock(admin.page, "quote");
    await admin.page.fill('textarea[name="form[blocks][0][text]"]', "Words");
    await addBlock(admin.page, "rich_text");
    await admin.page.fill(TITLE, "Before");
    await save(admin.page);

    setLongAgo();
    await settings.page.goto("/editor/sessions");
    await settings.page.selectOption('[name="session_policy[idle_timeout_minutes]"]', "60");
    await settings.page.selectOption('[name="session_policy[admin_idle_timeout_minutes]"]', "15");

    await signInAsEditor(page);
    await page.goto(`/editor/content/page/${id}`);
    await waitForLiveConnected(page);
    await expect(page.locator(RICH)).toBeVisible();
    await page.evaluate(() => (/** @type {any} */ (window).samePage = true));

    // A page keeps the tier it read for five seconds.
    await page.waitForTimeout(6000);
    idleHalfAnHour();
    away();
    await settings.page.locator("#session-policy-form button").click();
    await expect(settings.page.locator("#flash-info")).toBeVisible();
    // Every open page of the site looks at its session again within two seconds.
    await page.waitForTimeout(3000);

    await page.locator(TITLE).fill("Typed title");
    await page.locator(RICH).click();
    await page.keyboard.type("Typed prose");
    await page.locator(CITATION).click();
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.locator(CITATION).fill("Typed citation");
    await page.keyboard.press("Tab");

    // A lock, then a save, then somebody leaving, while this page is held.
    await admin.page.locator(CITATION).fill("Theirs");
    await save(admin.page);
    await admin.page.goto("/editor/overview");
    await page.waitForTimeout(1000);

    const expectTyped = async () => {
      await expect(page.locator(TITLE)).toHaveValue("Typed title");
      await expect(page.locator(RICH)).toHaveText("Typed prose");
      await expect(page.locator(CITATION)).toHaveValue("Typed citation");
    };
    await expect(page.locator(NOTICE)).toBeVisible();
    await expectTyped();

    // Known again: half an hour is not too long for an editor.
    back();
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expectTyped();
    // The save is told of now, and leaves the text to the person.
    await expect(page.locator("#edit-conflict")).toBeVisible();
    await expectTyped();
    expect(await page.evaluate(() => /** @type {any} */ (window).samePage)).toBe(true);
  } finally {
    back();
    forgetPolicy();
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
    await settings.context.close();
  }
});
