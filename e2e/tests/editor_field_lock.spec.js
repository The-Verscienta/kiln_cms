// @ts-check
// Whose field it is while the line drops and comes back (#3978). The server
// can take a while to notice that a connection is gone; until then the page's
// old process holds the lock of the field the person is typing in.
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
  holdsAcross,
} = require("./fixtures");
const { controlLine } = require("./connection_line");

const TITLE = 'input[name="form[title]"]';
const SLUG = 'input[name="form[slug]"]';
const CITATION = 'input[name="form[blocks][0][citation]"]';
const TEXT = 'textarea[name="form[blocks][0][text]"]';
const RICH = '[phx-hook="RichText"] .ProseMirror';
// Longer than any test here: the server never sees the close.
const UNNOTICED = 120_000;

const stamp = page => page.locator('input[name="_form_version"]').inputValue();
const locked = (page, field) => page.locator(`${field}[readonly]`);

test.describe("the lock of the field in use", () => {
  let id;
  let peer;
  let line;

  test.beforeEach(async ({ page, browser }) => {
    id = null;
    peer = await newGuardedContext(browser);
    await signInAsAdmin(page);
    line = await controlLine(page);
  });

  test.afterEach(async ({ page }) => {
    await peer.context.close();
    if (id) await deleteContentById(page, "page", id);
  });

  // Phoenix would otherwise swap a held WebSocket for longpoll, which the
  // route does not see.
  const withoutFallback = page =>
    page.evaluate(() => {
      /** @type {any} */ (window).liveSocket.socket.longPollFallbackMs = 0;
    });

  // A saved draft, open here and for a co-editor.
  async function openPair(page, { block } = {}) {
    id = await newDraftPage(page);
    if (block) await addBlock(page, block);
    if (block === "quote") await page.fill(TEXT, "Words");
    await page.fill(TITLE, "Before");
    await save(page);
    await page.reload();
    await withoutFallback(page);
    await signInAsEditor(peer.page);
    await peer.page.goto(new URL(page.url()).pathname);
  }

  // The line drops and is back at once, on a new process.
  async function drop(page) {
    const before = await stamp(page);
    (await line.cut())();
    await expect.poll(() => stamp(page)).not.toBe(before);
  }

  // What the database has, read by a page that was never part of the edit.
  async function saved(selector) {
    await peer.page.reload();
    return peer.page.locator(selector).first().inputValue();
  }

  for (const { name, linger } of [
    { name: "the server has not noticed", linger: UNNOTICED },
    { name: "the server noticed", linger: 0 },
  ]) {
    test(`stays the person's over a drop ${name}`, async ({ page }) => {
      await openPair(page);
      line.linger(linger);
      await page.locator(TITLE).click();
      await page.keyboard.press("End");
      await expect(locked(peer.page, TITLE)).toHaveCount(1);

      // Twice: the second time from the process that took it over.
      for (const text of [" and", " after"]) {
        await drop(page);
        await page.keyboard.type(text);
        await expect(locked(page, TITLE)).toHaveCount(0);
      }

      await expect(page.locator(TITLE)).toBeFocused();
      await expect(page.locator(TITLE)).toHaveValue("Before and after");
      // What the page says by itself is no sign of the person (idle sign-out).
      expect(line.sent('"field_focus"').filter(sent => sent.includes('"_resent":"true"'))).not.toEqual([]);
      await expect(locked(peer.page, TITLE)).toHaveCount(1);
      await expect(peer.page.locator(TITLE)).toHaveValue("Before and after");

      // The new process has the lock, not just the old one's leave to type.
      await page.keyboard.press("Tab");
      await expect(locked(peer.page, TITLE)).toHaveCount(0);
      await expect.poll(() => saved(TITLE)).toBe("Before and after");
    });
  }

  test("goes on through typing that never stops for the drop", async ({ page }) => {
    await openPair(page);
    line.linger(UNNOTICED);
    await page.locator(TITLE).click();
    await page.keyboard.press("End");
    await expect(locked(peer.page, TITLE)).toHaveCount(1);

    const text = " typed straight through two drops of the line";
    const typing = page.keyboard.type(text, { delay: 60 });
    for (let i = 0; i < 2; i++) {
      (await line.cut())();
      await waitForLiveConnected(page);
    }
    await typing;

    await expect(page.locator(TITLE)).toHaveValue(`Before${text}`);
    await expect(locked(page, TITLE)).toHaveCount(0);
  });

  test("stays the person's in a rich-text block", async ({ page }) => {
    await openPair(page, { block: "rich_text" });
    line.linger(UNNOTICED);
    await page.locator(RICH).first().click();
    const theirs = peer.page.locator('[phx-hook="RichText"][data-locked="true"]');
    await expect(theirs).toHaveCount(1);

    await drop(page);
    await page.keyboard.type("Typed after");
    await expect(page.locator(RICH).first()).toContainText("Typed after");
    await expect(page.locator('[phx-hook="RichText"][data-locked="true"]')).toHaveCount(0);
    await expect(theirs).toHaveCount(1);

    await page.locator(TITLE).click();
    await expect(theirs).toHaveCount(0);
  });

  // A block's second field, not only its first (#4025).
  test("is a quote's citation's own, for one editor at a time", async ({ page }) => {
    await openPair(page, { block: "quote" });
    const mine = page.locator(CITATION);
    const theirs = peer.page.locator(CITATION);
    const badge = at => at.locator(CITATION).locator("xpath=ancestor::div[contains(@class,'ring-2')]//button");

    await mine.click();
    await expect(locked(peer.page, CITATION)).toHaveCount(1);
    await expect(badge(peer.page)).toBeVisible();
    // The quote itself is somebody else's to write.
    await expect(locked(peer.page, TEXT)).toHaveCount(0);
    await page.keyboard.type("By A");

    // Refused to the keyboard, asked for with a click.
    await theirs.focus();
    await peer.page.keyboard.type("Not here");
    await holdsAcross(peer.page, async () => (await theirs.inputValue()).includes("Not"), false);
    await theirs.click();
    await peer.page.locator("#takeover-confirm").click();
    await expect(locked(peer.page, CITATION)).toHaveCount(0);
    await expect(theirs).toHaveValue("By A");
    await expect(theirs).toBeFocused();
    await expect(locked(page, CITATION)).toHaveCount(1);
    await expect(badge(page)).toBeVisible();

    await peer.page.keyboard.press("End");
    await peer.page.keyboard.type(", then B");
    await theirs.blur();
    await expect(locked(page, CITATION)).toHaveCount(0);
    await expect(mine).toHaveValue("By A, then B");
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
  });

  test("stays the person's in Settings, whose panel stays open", async ({ page }) => {
    await openPair(page);
    line.linger(UNNOTICED);
    await page.locator("#inspector-tab-settings").click();
    await page.locator(SLUG).fill("lock-");
    await expect(locked(peer.page, SLUG)).toHaveCount(1);
    await drop(page);
    await expect(page.locator(SLUG)).toBeFocused();
    await page.keyboard.type("after");
    await expect(page.locator(SLUG)).toHaveValue("lock-after");
    await expect(locked(peer.page, SLUG)).toHaveCount(1);
  });

  test("is free once the person left it while the line was down", async ({ page }) => {
    await openPair(page);
    line.linger(UNNOTICED);
    await page.locator(TITLE).click();
    await expect(locked(peer.page, TITLE)).toHaveCount(1);
    const restore = await line.cut();
    await page.locator(TITLE).blur();
    restore();
    await expect(locked(peer.page, TITLE)).toHaveCount(0);
  });

  // The caret is still there, but the window switch gave the lock up.
  test("is not taken by a page in the background", async ({ page }) => {
    await openPair(page);
    line.linger(UNNOTICED);
    await page.locator(TITLE).click();
    await expect(locked(peer.page, TITLE)).toHaveCount(1);
    // Playwright's pages all count as focused.
    await page.evaluate(() => {
      document.hasFocus = () => false;
    });
    await drop(page);
    await expect(locked(peer.page, TITLE)).toHaveCount(0);
    await holdsAcross(page, () => locked(peer.page, TITLE).count(), 0);
  });

  test("is not the person's second tab's, before or after a drop", async ({ page }) => {
    await openPair(page);
    line.linger(UNNOTICED);
    await page.locator(TITLE).click();
    await expect(locked(peer.page, TITLE)).toHaveCount(1);

    const tab = await page.context().newPage();
    await tab.goto(page.url());
    await waitForLiveConnected(tab);
    const refused = async () => {
      await expect(locked(tab, TITLE)).toHaveCount(1);
      await tab.locator(TITLE).focus();
      await tab.keyboard.type("Not here");
      await holdsAcross(tab, () => tab.locator(TITLE).inputValue(), "Before");
      await expect(locked(tab, TITLE)).toHaveCount(1);
    };
    await refused();
    await drop(page);
    await expect(locked(page, TITLE)).toHaveCount(0);
    await refused();
    await tab.close();
  });

  // The banner goes in above the form, which moves it: the browser takes the
  // caret away and LiveView puts it back, with nobody at the keyboard.
  for (const { name, held } of [
    { name: "is not taken by a banner's arrival once it was let go", held: false },
    { name: "is not lost to a banner's arrival", held: true },
  ]) {
    test(name, async ({ page }) => {
      await openPair(page);
      const other = held ? SLUG : TITLE;
      // Text of its own that waits for a Save: no title, no autosave.
      await page.fill(TITLE, "");
      await expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", "true");
      await expect(locked(peer.page, TITLE)).toHaveCount(1);
      if (!held) {
        // As the idle rule does it: free, with the caret still there.
        await page.locator(TITLE).evaluate(el => {
          el.dispatchEvent(new FocusEvent("focusout", { bubbles: true }));
        });
        await expect(locked(peer.page, TITLE)).toHaveCount(0);
      } else {
        await peer.page.locator("#inspector-tab-settings").click();
      }
      await expect(page.locator(TITLE)).toBeFocused();

      await peer.page.fill(other, `by-b-${Date.now()}`);
      await peer.page.locator(other).blur();
      await save(peer.page);
      await expect(page.locator("#edit-conflict")).toBeVisible();
      await expect(page.locator(TITLE)).toBeFocused();
      await holdsAcross(page, () => locked(peer.page, TITLE).count(), held ? 1 : 0);
    });
  }

  // LiveView's `phx-focus` shares the debounce of the typing that follows it,
  // which takes its place.
  for (const { name, field, open } of [
    { name: "the title", field: TITLE, open: async () => {} },
    {
      name: "a field in Settings",
      field: SLUG,
      open: page => page.locator("#inspector-tab-settings").click(),
    },
  ]) {
    test(`is taken by typing that starts at once in ${name}`, async ({ page }) => {
      await openPair(page);
      await open(page);
      await expect(page.locator(field)).toBeVisible();
      // The changes stay here, so nothing but the focus can take the lock.
      line.hold("validate");
      await page.locator(field).focus();
      await page.keyboard.type("x");
      for (let i = 0; i < 8; i++) await page.keyboard.type("y", { delay: 100 });

      await expect(locked(peer.page, field)).toHaveCount(1);
      line.release();
      await page.locator(field).blur();
      await expect(locked(peer.page, field)).toHaveCount(0);
    });
  }
});
