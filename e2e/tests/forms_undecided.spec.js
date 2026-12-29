// @ts-check
// Typing into the console's forms while the server takes nothing in
// (`KilnCMSWeb.PageHold`): sent again once it does (assets/js/held_typing.js),
// or said to be lost.
const {
  test,
  expect,
  signInAsAdmin,
  signInAsEditor,
  newDraftPage,
  newGuardedContext,
  waitForLiveConnected,
  saveDraft,
  deleteContentById,
  EDITOR,
} = require("./fixtures");
const { sql } = require("./database");

const NOTICE = "#undecided-notice";
const LOST = "#flash-error";

// Long enough to open the page on a busy host.
const ROLE_SECONDS = 10;

const away = table => sql(`ALTER TABLE ${table} RENAME TO ${table}_away`);
const back = table => sql(`ALTER TABLE IF EXISTS ${table}_away RENAME TO ${table}`);
const role = value => sql(`UPDATE users SET ${value} WHERE email = '${EDITOR.email}'`);
// An administrator of the site whatever the account's own role is.
const siteAdmin = () =>
  sql(`INSERT INTO org_memberships (user_id, organization_id, role)
       SELECT u.id, o.id, 'admin' FROM users u, organizations o
       WHERE u.email = '${EDITOR.email}' ORDER BY o.inserted_at LIMIT 1`);
const noMembership = () =>
  sql(`DELETE FROM org_memberships
       WHERE user_id = (SELECT id FROM users WHERE email = '${EDITOR.email}')`);

const roleEndsSoon = () => {
  const ends = `now() at time zone 'utc' + interval '${ROLE_SECONDS} seconds'`;
  role(`granted_role = 'admin', granted_role_expires_at = ${ends}`);
};

test.describe("text typed into a form that the server did not take", () => {
  let id;
  let admin;

  test.beforeEach(async ({ browser }) => {
    test.slow();
    id = null;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
  });

  test.afterEach(async () => {
    back("pages");
    back("forms");
    noMembership();
    role("granted_role = NULL, granted_role_expires_at = NULL");
    if (id) await deleteContentById(admin.page, "page", id);
    await admin.context.close();
  });

  test("the SEO table saves it", async ({ page }) => {
    id = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: "Row", slug: `e2e-row-${Date.now()}` });
    await signInAsEditor(page);
    roleEndsSoon();
    await page.goto("/editor/seo?type=page");
    await waitForLiveConnected(page);
    const title = page.locator(`#seo-${id}-seo_title`);
    const description = page.locator(`#seo-${id}-seo_description`);
    // With nothing unsaved the page would be opened afresh.
    await title.fill("Taken in");
    await expect(page.getByRole("button", { name: "Save changes" })).toBeEnabled();
    away("pages");
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 20000 });

    await title.fill("Typed title");
    await description.fill("Typed description");
    await page.waitForTimeout(1000);
    back("pages");

    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await page.getByRole("button", { name: "Save changes" }).click();
    await expect(page.locator(`#seo-row-${id}`)).toContainText("Saved");
    await page.reload();
    await expect(title).toHaveValue("Typed title");
    await expect(description).toHaveValue("Typed description");
  });

  const openForm = async page => {
    await admin.page.goto("/editor/forms");
    await waitForLiveConnected(admin.page);
    await admin.page.fill("#form-name", "Before");
    await admin.page.fill('input[name="form[slug]"]', `e2e-held-${Date.now()}`);
    await admin.page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
    await expect(admin.page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
    const url = admin.page.url();

    siteAdmin();
    await signInAsEditor(page);
    roleEndsSoon();
    await page.goto(`${url}?tab=general`);
    await waitForLiveConnected(page);
  };

  const name = page => page.locator('input[name="form[name]"]');
  const description = page => page.locator('[name="form[description]"]');

  test("the form builder keeps it on every tab", async ({ page }) => {
    await openForm(page);
    away("forms");
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 20000 });
    await name(page).fill("Typed name");
    await description(page).fill("Typed description");
    await page.waitForTimeout(1000);
    back("forms");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });

    await page.getByRole("tab", { name: "Embed" }).click();
    await expect(name(page)).toHaveCount(0);
    await page.getByRole("tab", { name: "General" }).click();
    await expect(name(page)).toHaveValue("Typed name");
    await expect(description(page)).toHaveValue("Typed description");
    await expect(page.locator(LOST)).toBeHidden();
  });

  test("a page opened afresh gets it, and says that other text was lost", async ({ page }) => {
    await openForm(page);
    // Only this page's process has it.
    await page.getByRole("tab", { name: "Confirmations" }).click();
    await page.locator('[name="form[success_message]"]').fill("Draft");
    await expect(page.locator("#form-builder")).toHaveAttribute("data-drafts", "true");
    await page.getByRole("tab", { name: "General" }).click();
    await expect(name(page)).toBeVisible();
    away("forms");
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 20000 });
    await name(page).fill("Typed name");
    await description(page).fill("Typed description");

    await page.evaluate(() => /** @type {any} */ (window).liveSocket.disconnect());
    back("forms");
    await page.evaluate(() => /** @type {any} */ (window).liveSocket.connect());
    await waitForLiveConnected(page);
    await expect(name(page)).toHaveValue("Typed name");
    await expect(description(page)).toHaveValue("Typed description");
    await expect(page.locator(LOST)).toContainText("some could not be restored");
  });

  // Written at once (`data-writes-at-once`): somebody else may have changed it.
  test("a setting that is saved on change goes back to what is saved", async ({ page }) => {
    await openForm(page);
    await page.getByRole("tab", { name: "Fields" }).click();
    await page.locator('button[phx-click="add_field"][phx-value-type="string"]').click();
    const label = page.locator("#fs-label");
    await expect(label).toBeVisible();
    await label.fill("Saved label");
    await label.blur();
    await expect(page.locator("#field-settings-status")).toContainText("Saved.");
    away("forms");
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 20000 });
    await label.fill("Typed label");
    await page.waitForTimeout(1000);
    back("forms");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 15000 });
    await expect(label).toHaveValue("Saved label");
    await expect(page.locator(LOST)).toContainText("some could not be restored");
    await label.blur();
    await page.reload();
    await waitForLiveConnected(page);
    await page.getByRole("tab", { name: "Fields" }).click();
    await expect(page.locator("#form-builder")).toContainText("Saved label");
    await expect(page.locator("#form-builder")).not.toContainText("Typed label");
  });
});
