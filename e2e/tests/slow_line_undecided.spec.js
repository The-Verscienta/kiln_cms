// @ts-check
// Typing on a slow line as the page goes on hold (`KilnCMSWeb.PageHold`). What the
// server drew before the typing arrives after it, and must not take it off the screen
// again (`assets/js/untaken.js`): neither before the browser knows of the hold nor
// after. Without a hold the server's own value is shown as ever.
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
const { sql, lock, expectWaiting } = require("./database");

const TITLE = 'input[name="form[title]"]';
const SLUG = 'input[name="form[slug]"]';
const QUOTE = 'textarea[name="form[blocks][0][text]"]';
const AUDIENCE = 'select[name="form[audience]"]';
const NOINDEX = 'input[name="form[noindex]"][type="checkbox"]';
const PROSE = '[phx-hook="RichText"] .ProseMirror';
const NOTICE = "#undecided-notice";
const CONFLICT = "#edit-conflict";

const SLOW_MS = 1500;
// How long the server goes by the memberships it read last (`Scoping`), and more.
const REMEMBERED_MS = 6000;
// Long enough to open the page on a busy host.
const ROLE_SECONDS = 15;

const away = table => sql(`ALTER TABLE ${table} RENAME TO ${table}_away`);
const back = table => sql(`ALTER TABLE IF EXISTS ${table}_away RENAME TO ${table}`);
const role = value => sql(`UPDATE users SET ${value} WHERE email = '${EDITOR.email}'`);
const siteAdmin = () =>
  sql(`INSERT INTO org_memberships (user_id, organization_id, role)
       SELECT u.id, o.id, 'admin' FROM users u, organizations o
       WHERE u.email = '${EDITOR.email}' ORDER BY o.inserted_at LIMIT 1`);
const noMembership = () =>
  sql(`DELETE FROM org_memberships
       WHERE user_id = (SELECT id FROM users WHERE email = '${EDITOR.email}')`);

const slow = (page, ms = SLOW_MS) =>
  page.evaluate(ms => /** @type {any} */ (window).liveSocket.enableLatencySim(ms), ms);
const quick = page =>
  page.evaluate(() => /** @type {any} */ (window).liveSocket.disableLatencySim());

// Looks at every frame that is painted. `watch` gives what an element is to show from
// now on, `shown` what else it showed.
const lookAtFrames = page =>
  page.evaluate(() => {
    const win = /** @type {any} */ (window);
    const wanted = new Map();
    const wrong = [];
    const valueOf = el =>
      el?.type === "checkbox" ? el.checked : (el?.value ?? el?.textContent.trim());
    const look = () => {
      for (const [selector, value] of wanted) {
        const now = valueOf(document.querySelector(selector));
        if (now !== value) wrong.push([selector, now]);
      }
      requestAnimationFrame(look);
    };
    win.watch = selector => wanted.set(selector, valueOf(document.querySelector(selector)));
    win.shown = () => (wanted.clear(), wrong.splice(0, 5));
    look();
  });
const watch = (page, selector) =>
  page.evaluate(selector => /** @type {any} */ (window).watch(selector), selector);
const expectNothingElseShown = async page =>
  expect(await page.evaluate(() => /** @type {any} */ (window).shown())).toEqual([]);

test.describe("on a slow line", () => {
  let id;
  let slug;
  let admin;
  // A field of all pages, and a second page, for the test that adds them.
  let field;
  let other;

  test.beforeEach(async ({ page, browser }) => {
    test.slow();
    id = field = other = null;
    slug = `e2e-slow-${Date.now()}`;
    admin = await newGuardedContext(browser);
    await signInAsAdmin(admin.page);
    id = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: "Before", slug });
    await addBlock(admin.page, "quote");
    await admin.page.fill(QUOTE, "Before");
    await addBlock(admin.page, "rich_text");
    await save(admin.page);
    await signInAsEditor(page);
  });

  test.afterEach(async () => {
    for (const table of ["org_memberships", "pages", "forms"]) back(table);
    noMembership();
    role("granted_role = NULL, granted_role_expires_at = NULL");
    for (const one of [id, other]) if (one) await deleteContentById(admin.page, "page", one);
    if (field) {
      await admin.page.goto("/editor/fields?type=page");
      await waitForLiveConnected(admin.page);
      const row = admin.page
        .locator('li[id^="field-"]')
        .filter({ has: admin.page.locator(`code:text-is("${field}")`) });
      admin.page.once("dialog", dialog => dialog.accept());
      await row.getByRole("button", { name: "Delete field" }).click();
      await expect(row).toHaveCount(0);
    }
    await admin.context.close();
  });

  const open = async (page, path) => {
    await page.goto(path);
    await waitForLiveConnected(page);
    await lookAtFrames(page);
  };

  const openEditor = async page => {
    await open(page, `/editor/content/page/${id}`);
    await expect(page.locator(PROSE)).toBeVisible();
    await page.locator("#inspector-tab-settings").click();
    await expect(page.locator(SLUG)).toBeVisible();
  };

  // Long enough for the change to go out, and too short for any answer.
  const pause = page => page.waitForTimeout(400);

  let audience;
  const typeEverywhere = async page => {
    // Slowly: what the focus is answered with is drawn well before the change arrives.
    await page.locator(TITLE).click();
    await page.keyboard.press("ControlOrMeta+a");
    await page.keyboard.type("Typed title", { delay: 100 });
    await watch(page, TITLE);
    await pause(page);
    await page.locator(QUOTE).click();
    await page.keyboard.press("ControlOrMeta+a");
    await page.keyboard.type("Typed quote");
    await watch(page, QUOTE);
    await pause(page);
    const other = page.locator(`${AUDIENCE} option:not([value=public])`).first();
    audience = await other.getAttribute("value");
    await page.locator(AUDIENCE).focus();
    await page.locator(AUDIENCE).selectOption(audience);
    await watch(page, AUDIENCE);
    await pause(page);
    await page.locator(NOINDEX).click();
    await watch(page, NOINDEX);
    await pause(page);
    await page.locator(PROSE).click();
    await page.keyboard.type("Typed prose");
    await watch(page, PROSE);
    await pause(page);
    await page.locator(QUOTE).focus();
  };

  const expectEverywhere = async page => {
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
    await expect(page.locator(QUOTE)).toHaveValue("Typed quote");
    await expect(page.locator(AUDIENCE)).toHaveValue(audience);
    await expect(page.locator(NOINDEX)).toBeChecked();
    await expect(page.locator(PROSE)).toHaveText("Typed prose");
  };

  // Read by a page that was never part of the edit.
  const expectSaved = async page => {
    await expectEverywhere(page);
    await expect(async () => {
      await openEditor(admin.page);
      await expect(admin.page.locator(TITLE)).toHaveValue("Typed title", { timeout: 500 });
      await expect(admin.page.locator(PROSE)).toHaveText("Typed prose", { timeout: 500 });
    }).toPass({ timeout: 30000 });
    await expectEverywhere(admin.page);
    await expect(page.locator(CONFLICT)).toHaveCount(0);
  };

  test("the editor keeps text typed as access can't be read", async ({ page }) => {
    await openEditor(page);
    away("org_memberships");
    await page.waitForTimeout(REMEMBERED_MS);
    await slow(page);
    await typeEverywhere(page);
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectEverywhere(page);
    await expectNothingElseShown(page);

    back("org_memberships");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await expectSaved(page);
  });

  test("the editor keeps text typed as a role ends", async ({ page }) => {
    const untilBefore = endsSoon(page);
    await openEditor(page);
    // The focus of the title arrives before the role ends, the change of it after.
    await untilBefore(1200);
    away("pages");
    await slow(page);
    await untilBefore(600);
    await typeEverywhere(page);
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectEverywhere(page);
    await expectNothingElseShown(page);

    back("pages");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await expectSaved(page);
  });

  const addField = async choose => {
    field = `slow_${Date.now()}`;
    await admin.page.goto("/editor/fields?type=page");
    const form = admin.page.locator("#new-field-form");
    await choose(form);
    await form.locator('input[name="field_definition[label]"]').fill(field);
    await form.locator('input[name="field_definition[name]"]').fill(field);
    await form.locator("button[type=submit]").click();
    await expect(admin.page.locator(`code:text-is("${field}")`)).toBeVisible();
  };

  // Its editor follows a hidden input of the form.
  test("a rich text field and a date keep it too", async ({ page }) => {
    await addField(form =>
      form.locator('select[name="field_definition[field_type]"]').selectOption("text"),
    );
    const prose = `#cf-rich-${field} .ProseMirror`;
    const date = '[data-local-input][id^="unpublish-at-local"]';
    await openEditor(page);
    await expect(page.locator(prose)).toBeVisible();
    away("org_memberships");
    await page.waitForTimeout(REMEMBERED_MS);
    await slow(page);
    await page.locator(prose).click();
    await page.keyboard.type("Typed prose");
    await watch(page, prose);
    await pause(page);
    await page.locator(date).focus();
    await page.locator(date).fill("2099-05-01T10:00");
    await watch(page, date);
    await pause(page);
    await page.locator(TITLE).focus();
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectNothingElseShown(page);

    back("org_memberships");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await expect(async () => {
      await openEditor(admin.page);
      await expect(admin.page.locator(prose)).toHaveText("Typed prose", { timeout: 1000 });
      await expect(admin.page.locator(date)).toHaveValue("2099-05-01T10:00", { timeout: 500 });
    }).toPass({ timeout: 30000 });
  });

  // A component, whose own answer can't say that the page is on hold.
  const CARD_TITLE = '[data-inline-card] input[id$="-inline-title"]';
  const search = page => page.locator(`#custom-field-${field}-search`);
  const relateCard = async () => {
    other = await newDraftPage(admin.page);
    await saveDraft(admin.page, { title: `Related ${slug}`, slug: `${slug}-related` });
    await addField(async form => {
      await form.locator("#new-field-kind-relationship").check();
      await form.locator("#new-field-targets-page").check();
      await form.locator("#new-field-multiple-true").check();
      await form.locator("#new-field-rules-edit-inline").check();
    });
    await openEditor(admin.page);
    await search(admin.page).click();
    await search(admin.page).pressSequentially(`Related ${slug}`);
    const options = admin.page.locator(`#custom-field-${field}-listbox`).getByRole("option");
    await expect(options).toHaveCount(1);
    await search(admin.page).press("ArrowDown");
    await search(admin.page).press("Enter");
    await save(admin.page);
  };

  test("a related record's card keeps text typed as a role ends", async ({ page }) => {
    await relateCard();
    const untilBefore = endsSoon(page);
    await openEditor(page);
    const title = CARD_TITLE;
    await page.locator("[data-inline-toggle]").click();
    await expect(page.locator(title)).toBeVisible();
    await untilBefore(1500);
    away("pages");
    await slow(page);
    await untilBefore(700);
    await page.locator(title).fill("Typed");
    await page.waitForTimeout(1000);
    await page.locator(title).fill("Typed title");
    await watch(page, title);
    await pause(page);
    await page.locator(TITLE).focus();
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectNothingElseShown(page);

    back("pages");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await page.locator("[data-inline-save]").click();
    await expect(page.locator("[data-inline-card] [data-inline-chip]")).toHaveText("Saved");
    await expect(page.locator(title)).toHaveValue("Typed title");
  });

  // The role ends while the page is still busy with a search, so the change waiting
  // behind that is refused, and the page goes on right after. The first change is not
  // answered yet as the second one goes out: `FormFocus` says no more then, which is the
  // page's own event and would have it judged ahead of the card's.
  test("a related record's card keeps a change refused as a role ended", async ({ page }) => {
    await relateCard();
    const untilBefore = endsSoon(page);
    await openEditor(page);
    await page.locator("[data-inline-toggle]").click();
    await expect(page.locator(CARD_TITLE)).toBeVisible();
    await page.evaluate(() => {
      const win = /** @type {any} */ (window);
      win.dropped = 0;
      window.addEventListener("phx:kiln:dropped", () => win.dropped++);
    });
    await slow(page);
    await page.locator(CARD_TITLE).focus();
    await untilBefore(2500);
    const unlock = lock("pages");
    try {
      await page.locator(CARD_TITLE).fill("Typed");
      await search(page).evaluate((el, key) => {
        const value = { _kiln_ref_q: { [key]: "Related" } };
        const js = JSON.stringify([["push", { event: "ref_search", value }]]);
        /** @type {any} */ (window).liveSocket.execJS(el, js);
      }, field);
      await page.locator(CARD_TITLE).fill("Typed title");
      await watch(page, CARD_TITLE);
      await expect(() => expectWaiting("pages")).toPass({ intervals: [50], timeout: 3000 });
      await untilBefore(-SLOW_MS - 500);
    } finally {
      unlock();
    }

    const dropped = () => page.evaluate(() => /** @type {any} */ (window).dropped);
    await expect.poll(dropped).toBe(1);
    await page.waitForTimeout(4 * SLOW_MS);
    await expect(page.locator(NOTICE)).toBeHidden();
    await expectNothingElseShown(page);
    await quick(page);
    await expect(page.locator(CONFLICT)).toHaveCount(0);

    await page.locator("[data-inline-save]").click();
    await expect(page.locator("[data-inline-card] [data-inline-chip]")).toHaveText("Saved");
    await admin.page.goto(`/editor/content/page/${other}`);
    await expect(admin.page.locator(TITLE)).toHaveValue("Typed title");
  });

  test("text typed over another person's save is kept, and does not replace it", async ({
    page,
  }) => {
    await openEditor(page);
    // Their save is drawn while the typing is on its way, and the page is on hold by
    // the time that arrives.
    await slow(page, REMEMBERED_MS + 2000);
    await page.locator(TITLE).click();
    await page.keyboard.press("ControlOrMeta+a");
    await page.keyboard.type("Typed title");
    await watch(page, TITLE);
    await page.keyboard.press("Tab");
    await admin.page.fill(TITLE, "Theirs");
    await save(admin.page);
    await page.waitForTimeout(500);
    away("org_memberships");
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 30000 });
    await page.waitForTimeout(1000);
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
    await quick(page);

    back("org_memberships");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 30000 });
    await expect(page.locator(CONFLICT)).toBeVisible();
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
    await expectNothingElseShown(page);
    await page.waitForTimeout(3000);
    await admin.page.reload();
    await expect(admin.page.locator(TITLE)).toHaveValue("Theirs");
  });

  test("without a hold, the editor shows what the server made of it", async ({ page }) => {
    await openEditor(page);
    await slow(page);
    await page.locator(TITLE).click();
    await page.keyboard.press("ControlOrMeta+a");
    await page.keyboard.type("  Typed title  ");
    await pause(page);
    await page.locator(QUOTE).focus();
    await page.locator('button[type="submit"]:has-text("Save")').first().click();
    await expect(page.locator(TITLE)).toHaveValue("Typed title", { timeout: 20000 });
    await page.waitForTimeout(2 * SLOW_MS);
    await expect(page.locator(TITLE)).toHaveValue("Typed title");
    await expect(page.locator(CONFLICT)).toHaveCount(0);

    // A change of theirs, taken in by a page with nothing unsaved.
    await quick(page);
    await openEditor(admin.page);
    await admin.page.fill(TITLE, "Theirs");
    await save(admin.page);
    await expect(page.locator(TITLE)).toHaveValue("Theirs", { timeout: 20000 });
  });

  // An administrator for some seconds. Gives a function that waits until a change
  // typed `ms` later arrives as that ends.
  const endsSoon = page => {
    const ends = Date.now() + ROLE_SECONDS * 1000;
    role(`granted_role = 'admin',
          granted_role_expires_at = to_timestamp(${ends / 1000}) at time zone 'utc'`);
    return ms => page.waitForTimeout(ends - Date.now() - SLOW_MS - ms);
  };

  test("the form builder keeps text typed as a role ends", async ({ page }) => {
    await admin.page.goto("/editor/forms");
    await waitForLiveConnected(admin.page);
    await admin.page.fill("#form-name", "Before");
    await admin.page.fill('input[name="form[slug]"]', slug);
    await admin.page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
    await expect(admin.page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
    siteAdmin();
    const untilBefore = endsSoon(page);
    await open(page, `${admin.page.url()}?tab=general`);
    const name = page.locator('input[name="form[name]"]');
    const description = page.locator('[name="form[description]"]');
    // The name is taken in and answered as the description is on its way.
    await untilBefore(1500);
    away("forms");
    await slow(page);
    await untilBefore(700);
    await name.fill("Typed name");
    await watch(page, 'input[name="form[name]"]');
    await page.waitForTimeout(600);
    await description.fill("Typed description");
    await watch(page, '[name="form[description]"]');
    await pause(page);
    await name.focus();
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectNothingElseShown(page);

    back("forms");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await page.getByRole("tab", { name: "Embed" }).click();
    await expect(name).toHaveCount(0);
    await page.getByRole("tab", { name: "General" }).click();
    await expect(name).toHaveValue("Typed name");
    await expect(description).toHaveValue("Typed description");
    await expect(page.locator("#flash-error")).toBeHidden();
  });

  test("the page edited in place keeps text typed as access can't be read", async ({ page }) => {
    const quote = 'blockquote[phx-hook="InlineText"]';
    const prose = '[phx-hook="InlineRichText"] .ProseMirror';
    await open(page, `/editor/site/page/${slug}`);
    await expect(page.locator(prose)).toBeVisible();
    away("org_memberships");
    await page.waitForTimeout(REMEMBERED_MS);
    await slow(page);
    await page.locator(quote).fill("Typed quote");
    await watch(page, quote);
    await page.waitForTimeout(700);
    await page.locator(prose).click();
    await page.keyboard.type("Typed prose");
    await watch(page, prose);
    await expect(page.locator(NOTICE)).toBeVisible({ timeout: 15000 });
    await page.waitForTimeout(3 * SLOW_MS);
    await expectNothingElseShown(page);

    back("org_memberships");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await expect(page.locator("#in-context-save-state")).toHaveAttribute("data-state", "saved", {
      timeout: 30000,
    });
    await open(page, `/editor/site/page/${slug}`);
    await expect(page.locator(quote)).toHaveText("Typed quote");
    await expect(page.locator(prose)).toHaveText("Typed prose");
  });

  test("the pane beside the preview keeps text typed as a role ends", async ({ page }) => {
    const title = "#scalar-title";
    // What a click in the preview sends; this suite has no front end to frame.
    const click = value =>
      page.evaluate(value => {
        const { liveSocket } = /** @type {any} */ (window);
        const js = JSON.stringify([["push", { event: "edit_field", value }]]);
        liveSocket.execJS(document.querySelector("#presentation-bar"), js);
      }, value);
    const untilBefore = endsSoon(page);
    await open(page, `/editor/presentation/page/${slug}`);
    await click({ field: "title" });
    await expect(page.locator(title)).toBeVisible();
    await untilBefore(1500);
    away("pages");
    await slow(page);
    await untilBefore(800);
    await page.locator(title).fill("Typed");
    await page.waitForTimeout(700);
    await page.locator(title).fill("Typed title");
    await watch(page, title);
    await pause(page);
    await page.locator(title).blur();
    await expect(page.locator(NOTICE)).toBeVisible();
    await page.waitForTimeout(3 * SLOW_MS);
    await expectNothingElseShown(page);

    back("pages");
    await expect(page.locator(NOTICE)).toBeHidden({ timeout: 20000 });
    await quick(page);
    await expect(page.locator(title)).toHaveValue("Typed title");
    await page.getByRole("button", { name: "Save", exact: true }).click();
    await expect(page.locator("#flash-info")).toContainText("Saved.");
  });
});
