// @ts-check
// A message does not lie over the buttons of a banner that has to be answered
// (#3979). Playwright's own click fails on a button something else covers.
const {
  test,
  expect,
  signInAsAdmin,
  signInAsEditor,
  newDraftPage,
  newGuardedContext,
  save,
  saveDraft,
  deleteContentById,
} = require("./fixtures");

const TITLE = 'input[name="form[title]"]';
const WIDE = { width: 1280, height: 900 };
const NARROW = { width: 375, height: 740 };
const MESSAGES = ["flash-error", "client-error", "server-error", "undecided-notice"];

test.describe("a message beside a conflict banner", () => {
  let id;
  let peer;

  test.beforeEach(async ({ page, browser }) => {
    id = null;
    peer = await newGuardedContext(browser);
    await signInAsAdmin(page);
  });

  test.afterEach(async ({ page }) => {
    await page.setViewportSize(WIDE);
    await peer.context.close();
    if (id) await deleteContentById(page, "page", id);
  });

  // Whether any of the messages, shown all at once, covers part of `selector`.
  const covered = (page, selector) =>
    page.evaluate(
      ([selector, ids]) => {
        const box = document.querySelector(selector).getBoundingClientRect();
        return ids.filter(id => {
          const el = document.getElementById(id);
          const was = el.hidden;
          el.hidden = false;
          const over = el.getBoundingClientRect();
          el.hidden = was;
          return (
            over.height === 0 ||
            (over.left < box.right &&
              box.left < over.right &&
              over.top < box.bottom &&
              box.top < over.bottom)
          );
        });
      },
      /** @type {[string, string[]]} */ ([selector, MESSAGES]),
    );

  for (const viewport of [WIDE, NARROW]) {
    test(`Reload latest can be clicked at ${viewport.width} px`, async ({ page }) => {
      id = await newDraftPage(page);
      await page.fill(TITLE, "Before");
      await save(page);
      await signInAsEditor(peer.page);
      await peer.page.goto(new URL(page.url()).pathname);
      // An edit of its own that waits for a Save: no title, no autosave.
      await page.fill(TITLE, "");
      await expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", "true");
      await page.locator(TITLE).blur();
      await expect(peer.page.locator(`${TITLE}[readonly]`)).toHaveCount(0);
      await peer.page.fill(TITLE, "By B");
      await save(peer.page);

      await expect(page.locator("#edit-conflict")).toBeVisible();
      await page.setViewportSize(viewport);
      await expect(page.locator("#flash-error")).toBeVisible();
      expect(await covered(page, "#edit-conflict")).toEqual([]);

      page.once("dialog", dialog => dialog.accept());
      await page.getByRole("button", { name: "Reload latest" }).click();
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
      await expect(page.locator(TITLE)).toHaveValue("By B");
      await expect(page.locator("#flash-error")).toHaveCount(0);
    });

    test(`and in place at ${viewport.width} px`, async ({ page }) => {
      id = await newDraftPage(page);
      const slug = `e2e-banner-${Date.now()}`;
      await saveDraft(page, { title: "Before", slug });
      await signInAsEditor(peer.page);
      await peer.page.goto(new URL(page.url()).pathname);
      await page.goto(`/editor/site/page/${slug}`);
      await page.click("#add-block-end");
      await page.locator("#add-menu-end").getByRole("button", { name: "Heading" }).click();
      await page.keyboard.type("Mine");
      await peer.page.fill(TITLE, "By B");
      await save(peer.page);

      await page.locator("#in-context-edit-bar").getByRole("button", { name: "Save" }).click();
      await expect(page.locator("#in-context-conflict")).toBeVisible();
      await page.setViewportSize(viewport);
      await expect(page.locator("#flash-error")).toBeVisible();
      expect(await covered(page, "#in-context-conflict")).toEqual([]);

      await page.locator("#in-context-conflict").getByRole("button").click();
      await expect(page.locator("#in-context-conflict")).toHaveCount(0);
    });
  }

  test("messages are at the top right again without one", async ({ page }) => {
    await page.goto("/editor");
    const top = () =>
      page.evaluate(() => {
        const el = document.getElementById("client-error");
        el.hidden = false;
        const { top } = getComputedStyle(el);
        el.hidden = true;
        return top;
      });
    expect(await top()).toBe("12px");
    // The strip about a related record's card has the same rule.
    await page.evaluate(() => document.body.append(Object.assign(document.createElement("div"), { id: "card-notice" })));
    expect(await top()).not.toBe("12px");
  });
});
