// @ts-check
// Typing the server had not saved when the connection dropped (#3972), in any
// field and not only the focused one, which editor_stale_inputs.spec.js covers.
//
// LiveView replays the form to the process that answers a reconnect. With
// nobody else's save in between that text goes on as if typed now; over
// someone else's it stays on screen under the conflict banner.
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
  acceptConfirm,
  confirmDialog,
} = require("./fixtures");
const { controlLine } = require("./connection_line");

const TITLE = 'input[name="form[title]"]';
const SLUG = 'input[name="form[slug]"]';
const TEXT = 'textarea[name="form[blocks][0][text]"]';
const CITATION = 'input[name="form[blocks][0][citation]"]';
const NESTED_TEXT = '[name^="col_child["][name$="[text]"]';
const NESTED = 'input[name^="col_child["][name$="[citation]"]';

const RICH = '[phx-hook="RichText"] .ProseMirror';

const stamp = page => page.locator('input[name="_form_version"]').inputValue();
const banner = page => page.locator("#edit-conflict");

// Turn down the question that leaving with unsaved changes asks.
async function stayHere(page) {
  await expect(confirmDialog(page)).toContainText("Leave without saving?");
  await confirmDialog(page).getByRole("button", { name: "Keep editing" }).click();
  await expect(confirmDialog(page)).toHaveCount(0);
}

test.describe("text typed while the connection was down", () => {
  let id;
  let field;
  let peer;
  let line;

  test.beforeEach(async ({ page, browser }) => {
    id = null;
    field = null;
    peer = await newGuardedContext(browser);
    await signInAsAdmin(page);
    line = await controlLine(page);
  });

  test.afterEach(async ({ page }) => {
    await peer.context.close();
    if (id) await deleteContentById(page, "page", id);
    if (field) {
      await page.goto("/editor/fields?type=page");
      await waitForLiveConnected(page);
      const row = page.locator("li").filter({ has: page.locator(`code:text-is("${field}")`) });
      await row.getByRole("button", { name: "Delete field" }).click();
      await acceptConfirm(page);
      await expect(row).toHaveCount(0);
    }
  });

  // A saved draft with one block, open for both editors.
  async function openPair(page, { block = "quote" } = {}) {
    id = await newDraftPage(page);
    await addBlock(page, block);
    if (block === "quote") await page.fill(TEXT, "Words");
    if (block === "columns") {
      await page.locator('button[phx-click="col_add_child"][phx-value-type="quote"]').first().click();
      await page.locator(NESTED_TEXT).fill("Words");
    }
    await page.fill(TITLE, "Before");
    await save(page);
    await page.reload();
    await withoutFallback(page);
    await signInAsEditor(peer.page);
    await peer.page.goto(new URL(page.url()).pathname);
  }

  // Phoenix would otherwise swap a held WebSocket for longpoll, which the
  // route does not see.
  const withoutFallback = page =>
    page.evaluate(() => {
      /** @type {any} */ (window).liveSocket.socket.longPollFallbackMs = 0;
    });

  async function peerSaves(field, value) {
    await peer.page.fill(field, value);
    await peer.page.locator(field).blur();
    await save(peer.page);
  }

  // What the database has, read by a page that was never part of the edit.
  async function saved(selector) {
    await peer.page.reload();
    return peer.page.locator(selector).first().inputValue();
  }

  // Do `act` with the line down; back once the new process's form is there.
  async function offline(page, act) {
    const before = await stamp(page);
    const restore = await line.cut();
    await act();
    restore();
    await expect.poll(() => stamp(page)).not.toBe(before);
  }

  async function typeAndLeave(page, selector, text) {
    await page.locator(selector).first().click();
    await page.keyboard.type(text);
    await page.keyboard.press("Tab");
  }

  for (const { name, field, block } of [
    { name: "a block's field", field: CITATION, block: "quote" },
    { name: "a field inside a column", field: NESTED, block: "columns" },
  ]) {
    test(`${name} left with Tab is saved when nobody else saved`, async ({ page }) => {
      await openPair(page, { block });
      await offline(page, () => typeAndLeave(page, field, "Typed offline"));

      await expect(page.locator(field)).toHaveValue("Typed offline");
      await expect.poll(() => saved(field)).toBe("Typed offline");
      await expect(page.locator(field)).toHaveValue("Typed offline");
      await expect(banner(page)).toHaveCount(0);
      await expect(page.locator("#flash-error")).toHaveCount(0);
    });

    test(`${name} left with Tab is held when a co-editor saved meanwhile`, async ({ page }) => {
      await openPair(page, { block });
      await offline(page, async () => {
        await typeAndLeave(page, field, "Typed offline");
        await peerSaves(TITLE, "Title by B");
      });

      await expect(banner(page)).toBeVisible();
      await holdsAcross(page, () => page.locator(field).inputValue(), "Typed offline", {
        windowMs: 2500,
      });
      expect(await saved(field)).toBe("");
      expect(await saved(TITLE)).toBe("Title by B");
    });
  }

  const settings = async page => {
    await waitForLiveConnected(page);
    await page.locator("#inspector-tab-settings").click();
    await expect(page.locator(SLUG)).toBeVisible();
  };
  const dirty = (page, is) =>
    expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", String(is));

  test("a choice and a ticked box are saved", async ({ page }) => {
    await openPair(page);
    await settings(page);
    const audience = page.locator('select[name="form[audience]"]');
    const noindex = page.locator('input[name="form[noindex]"][type="checkbox"]');
    const other = await audience.locator("option:not([value=public])").first().getAttribute("value");
    await offline(page, async () => {
      await audience.selectOption(other);
      await noindex.check();
    });

    await expect.poll(() => saved('select[name="form[audience]"]')).toBe(other);
    await expect(
      peer.page.locator('input[name="form[noindex]"][type="checkbox"]'),
    ).toBeChecked();
    await expect(banner(page)).toHaveCount(0);
  });

  test("text that was sent and not saved yet is saved after all", async ({ page }) => {
    await openPair(page);
    await offline(page, async () => {});
    await typeAndLeave(page, CITATION, "Sent");
    await dirty(page, true);
    await offline(page, async () => {});

    await expect(page.locator(CITATION)).toHaveValue("Sent");
    await expect.poll(() => saved(CITATION)).toBe("Sent");
    await expect(banner(page)).toHaveCount(0);
  });

  test("text saved before the drop is not saved again", async ({ page }) => {
    await openPair(page);
    await typeAndLeave(page, CITATION, "Saved");
    await dirty(page, true);
    await dirty(page, false);
    await offline(page, async () => {});

    await holdsAcross(
      page,
      () => page.locator("#page-editor").getAttribute("data-dirty"),
      "false",
      { windowMs: 2500 },
    );
    await expect(page.locator(CITATION)).toHaveValue("Saved");
    await expect(banner(page)).toHaveCount(0);
  });

  test("text outlives two drops in a row", async ({ page }) => {
    await openPair(page);
    await offline(page, () => typeAndLeave(page, CITATION, "Typed offline"));
    await offline(page, () => typeAndLeave(page, TITLE, " and after"));

    await expect.poll(() => saved(CITATION)).toBe("Typed offline");
    expect(await saved(TITLE)).toContain(" and after");
    await expect(banner(page)).toHaveCount(0);
  });

  test("a held conflict and its text outlive another drop", async ({ page }) => {
    await openPair(page);
    await offline(page, async () => {
      await typeAndLeave(page, CITATION, "Typed offline");
      await peerSaves(TITLE, "Title by B");
    });
    await expect(banner(page)).toBeVisible();
    await typeAndLeave(page, TEXT, "More");
    await offline(page, async () => {});

    await expect(banner(page)).toBeVisible();
    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    await expect(page.locator(TEXT)).toHaveValue(/More/);
    expect(await saved(CITATION)).toBe("");

    await page.getByRole("button", { name: "Reload latest" }).click();
    await acceptConfirm(page);
    await expect(page.locator(TITLE)).toHaveValue("Title by B");
    await expect(page.locator(CITATION)).toHaveValue("");
  });

  // The old process lives on after the line went quiet, and saves what it had.
  for (const when of ["before", "after"]) {
    test(`its own old process saving ${when} the reconnect is no conflict`, async ({ page }) => {
      await openPair(page);
      await typeAndLeave(page, CITATION, "Sent");
      await dirty(page, true);
      line.linger(6000);
      await offline(page, async () => {
        if (when === "before") await expect.poll(() => saved(CITATION)).toBe("Sent");
      });

      await expect.poll(() => saved(CITATION)).toBe("Sent");
      await page.waitForTimeout(3000);
      await expect(page.locator(CITATION)).toHaveValue("Sent");
      await expect(banner(page)).toHaveCount(0);
      await typeAndLeave(page, TITLE, "!");
      await expect.poll(() => saved(TITLE)).toContain("!");
      await expect(banner(page)).toHaveCount(0);
    });
  }

  test("a co-editor's save that arrives before the replay is a conflict", async ({ page }) => {
    await openPair(page);
    line.hold("recover_form");
    const restore = await line.cut();
    await typeAndLeave(page, CITATION, "Typed offline");
    restore();
    await expect.poll(() => line.held()).toBe(1);
    await peerSaves(TITLE, "Title by B");
    line.release();

    await expect(banner(page)).toBeVisible();
    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    expect(await saved(TITLE)).toBe("Title by B");
    expect(await saved(CITATION)).toBe("");
  });

  // Held with the caret still in it, over a value the co-editor changed.
  test("conflicted text stays when the field is left", async ({ page }) => {
    await openPair(page);
    await offline(page, async () => {
      await page.locator(CITATION).click();
      await page.keyboard.type("Mine");
      await peerSaves(CITATION, "From B");
    });
    await expect(banner(page)).toBeVisible();
    await page.keyboard.press("Tab");

    await holdsAcross(page, () => page.locator(CITATION).inputValue(), "Mine", { windowMs: 2500 });
    expect(await saved(CITATION)).toBe("From B");
  });

  // The new process shows the Preview tab, which takes the focus away at once.
  test("conflicted text in Settings stays", async ({ page }) => {
    await openPair(page);
    await settings(page);
    const seo = 'input[name="form[seo_title]"]';
    await settings(peer.page);
    await offline(page, async () => {
      await page.locator(seo).click();
      await page.keyboard.type("Mine");
      await peerSaves(seo, "From B");
    });

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(seo).inputValue(), "Mine", { windowMs: 2500 });
    expect(await saved(seo)).toBe("From B");
  });

  test("an automatic slug follows a title typed offline", async ({ page }) => {
    await openPair(page);
    const title = `Offline ${Date.now()}`;
    await offline(page, async () => {
      await page.fill(TITLE, title);
      await page.keyboard.press("Tab");
    });

    await expect.poll(() => saved(TITLE)).toBe(title);
    await expect(page.locator(SLUG)).toHaveValue(title.toLowerCase().replace(" ", "-"));
  });

  test("a slug typed offline stays the person's", async ({ page }) => {
    await openPair(page);
    await settings(page);
    const slug = `mine-${Date.now()}`;
    await offline(page, async () => {
      await page.fill(SLUG, slug);
      await page.fill(TITLE, "Something else");
      await page.keyboard.press("Tab");
    });

    await expect.poll(() => saved(SLUG)).toBe(slug);
    await expect(page.locator(TITLE)).toHaveValue("Something else");
  });

  test("a live page saves the title and keeps the URL for Save", async ({ page }) => {
    await openPair(page);
    await page.click('button[phx-click="workflow"][phx-value-action="publish"]');
    await expect(
      page.locator('button[phx-click="workflow"][phx-value-action="unpublish"]'),
    ).toBeVisible();
    await page.reload();
    await withoutFallback(page);
    await settings(page);
    const slug = `mine-${Date.now()}`;
    await offline(page, async () => {
      await page.fill(SLUG, slug);
      await page.fill(TITLE, "Live title");
      await page.keyboard.press("Tab");
    });

    await expect.poll(() => saved(TITLE)).toBe("Live title");
    expect(await saved(SLUG)).not.toBe(slug);
    await expect(page.locator(SLUG)).toHaveValue(slug);
    await dirty(page, true);
    await expect(banner(page)).toHaveCount(0);
  });

  test("a date set offline is saved without a banner", async ({ page }) => {
    await openPair(page);
    await settings(page);
    const date = '[data-local-input][id^="unpublish-at-local"]';
    await offline(page, () => page.locator(date).fill("2099-05-01T10:00"));

    await expect.poll(() => saved(date)).toBe("2099-05-01T10:00");
    await expect(banner(page)).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  test("a block that did not make it is mentioned, and the text beside it kept", async ({
    page,
  }) => {
    await openPair(page);
    await typeAndLeave(page, CITATION, "Kept");
    await addBlock(page, "heading");
    await expect(page.locator("#blocks-sortable > [data-block-id]")).toHaveCount(2);
    await offline(page, async () => {});

    await expect(page.locator("#flash-error")).toContainText("could not be restored");
    await expect(page.locator("#blocks-sortable > [data-block-id]")).toHaveCount(1);
    await expect(page.locator(CITATION)).toHaveValue("Kept");
    await expect.poll(() => saved(CITATION)).toBe("Kept");
  });

  // Its text goes through a hidden input of the form (assets/js/rich_text.js).
  test("a rich-text custom field is saved, and held over a co-editor's save", async ({ page }) => {
    const name = `offline_${Date.now()}`;
    await page.goto("/editor/fields?type=page");
    const fields = page.locator("#new-field-form");
    await fields.locator('input[name="field_definition[label]"]').fill(name);
    await fields.locator('input[name="field_definition[name]"]').fill(name);
    await fields.locator('select[name="field_definition[field_type]"]').selectOption("text");
    await expect(page.locator("#new-field-format-rich")).toBeChecked();
    await fields.locator("button[type=submit]").click();
    await expect(page.locator(`code:text-is("${name}")`)).toBeVisible();
    field = name;

    await openPair(page);
    const hidden = `#cf-rich-${name} input[data-field-value]`;
    const editor = page.locator(`#cf-rich-${name} .ProseMirror`);
    await settings(page);
    const type = async text => {
      await editor.click();
      await page.keyboard.type(text);
    };
    await offline(page, () => type("Typed offline"));
    await expect(editor).toHaveText("Typed offline");
    await expect.poll(() => saved(hidden)).toBe("<p>Typed offline</p>");
    await dirty(page, false);

    await settings(page);
    await offline(page, async () => {
      await type("More. ");
      await peerSaves(TITLE, "Title by B");
    });
    await expect(banner(page)).toBeVisible();
    await expect(editor).toContainText("More. ");
    expect(await saved(hidden)).toBe("<p>Typed offline</p>");
  });

  // Not a record yet, so nothing to compare: the title is what creates it.
  test("a new page's title typed offline still creates it", async ({ page }) => {
    await page.goto("/editor/content/page/new");
    await waitForLiveConnected(page);
    await withoutFallback(page);
    const restore = await line.cut();
    await typeAndLeave(page, TITLE, "Begun offline");
    restore();

    await page.waitForURL(/\/editor\/content\/page\/[0-9a-f-]{36}$/);
    id = new URL(page.url()).pathname.split("/").pop();
    await expect(page.locator(TITLE)).toHaveValue("Begun offline");
    await signInAsEditor(peer.page);
    await peer.page.goto(new URL(page.url()).pathname);
    await expect.poll(() => saved(TITLE)).toBe("Begun offline");
    await expect(banner(page)).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  test("leaving the page asks about text typed offline", async ({ page }) => {
    await openPair(page);
    await dirty(page, false);
    const restore = await line.cut();
    await typeAndLeave(page, CITATION, "Typed offline");
    await dirty(page, false);
    await page.locator('a[data-phx-link][href="/editor"]').first().click();
    await stayHere(page);
    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    restore();
    await expect.poll(() => saved(CITATION)).toBe("Typed offline");
  });

  // The line comes back, the replay goes out, and the line drops again before
  // the answer.
  async function dropUnanswered(restore) {
    restore();
    await expect.poll(() => line.held()).toBe(1);
    const again = await line.cut();
    line.drop();
    return again;
  }

  test("text outlives a drop that comes before the replay is answered", async ({ page }) => {
    await openPair(page);
    const before = await stamp(page);
    const restore = await line.cut();
    await typeAndLeave(page, CITATION, "Typed offline");
    line.hold("recover_form");
    const again = await dropUnanswered(restore);
    line.hold();
    again();
    await expect.poll(() => stamp(page)).not.toBe(before);

    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    await expect.poll(() => saved(CITATION)).toBe("Typed offline");
    await expect(page.locator("#flash-error")).toHaveCount(0);

    // And the next drop is like the first.
    await offline(page, () => typeAndLeave(page, CITATION, " again"));
    await expect.poll(() => saved(CITATION)).toContain("again");
  });

  // Four drops, each before the answer; then the line stays.
  async function neverAnswered(page, change) {
    const before = await stamp(page);
    let restore = await line.cut();
    await change();
    line.hold("recover_form");
    for (let i = 0; i < 4; i++) restore = await dropUnanswered(restore);
    restore();
    await expect.poll(() => stamp(page), { timeout: 20000 }).not.toBe(before);
  }

  test("a replay that is never answered is given up, and said", async ({ page }) => {
    test.slow();
    await openPair(page);
    const box = page.locator('input[type="checkbox"][name="form[noindex]"]');
    await neverAnswered(page, () => box.evaluate(el => /** @type {any} */ (el).click()));

    await expect(page.locator("#flash-error")).toContainText("could not be restored");
    await expect(box).not.toBeChecked();
  });

  test("but not of text the browser kept, which goes on", async ({ page }) => {
    test.slow();
    await openPair(page);
    await neverAnswered(page, () => typeAndLeave(page, CITATION, "Typed offline"));

    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    await expect.poll(() => saved(CITATION)).toBe("Typed offline");
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  // LiveView copies the form as the new process answers, with the caret still
  // in the title, and patches it once the replay is through.
  test("text whose field is left while the replay is on its way stays", async ({ page }) => {
    await openPair(page);
    line.hold("recover_form");
    const restore = await line.cut();
    await page.locator(TITLE).click();
    await page.keyboard.press("End");
    await page.keyboard.type(" and mine");
    await peerSaves(CITATION, "Citation by B");
    restore();
    await expect.poll(() => line.held()).toBe(1);
    await page.keyboard.press("Tab");
    line.release();

    // Only that field goes out again, and nobody else changed it.
    await expect.poll(() => saved(TITLE)).toBe("Before and mine");
    await expect(page.locator(TITLE)).toHaveValue("Before and mine");
    expect(await saved(CITATION)).toBe("Citation by B");
    await expect(banner(page)).toHaveCount(0);
  });

  test("and is held when a co-editor changed that very field", async ({ page }) => {
    await openPair(page);
    line.hold("recover_form");
    const restore = await line.cut();
    await page.locator(TITLE).click();
    await page.keyboard.press("End");
    await page.keyboard.type(" and mine");
    await peerSaves(TITLE, "Title by B");
    restore();
    await expect.poll(() => line.held()).toBe(1);
    await page.keyboard.press("Tab");
    line.release();

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(TITLE).inputValue(), "Before and mine", {
      windowMs: 2500,
    });
    expect(await saved(TITLE)).toBe("Title by B");
  });

  // Not a lost line: the server ends the page's process, or closes the socket.
  for (const { name, end } of [
    {
      name: "the page's process dying",
      end: page =>
        page.evaluate(() => {
          /** @type {any} */ (window).liveSocket.main.channel.push("event", {
            type: "click",
            event: "no_such_event",
            value: {},
          });
        }),
    },
    { name: "the server closing the socket", end: async () => line.evict() },
  ]) {
    for (const { block, field, read } of [
      { block: "quote", field: CITATION, read: at => at.locator(CITATION).inputValue() },
      { block: "rich_text", field: RICH, read: at => at.locator(RICH).innerText() },
    ]) {
      test(`typing in a ${block} block outlives ${name}`, async ({ page }) => {
        test.slow();
        await openPair(page, { block });
        await expect(page.locator(field)).toBeVisible();
        const before = await stamp(page);
        await page.locator(field).click();
        await page.keyboard.type("Typed before, ");
        // Sent, past the debounce, and not saved yet.
        await dirty(page, true);
        await end(page);
        await page.keyboard.type("and after");
        await expect.poll(() => stamp(page).catch(() => before), { timeout: 20000 }).not.toBe(before);

        expect(await read(page)).toBe("Typed before, and after");
        await expect
          .poll(async () => {
            await peer.page.reload();
            await expect(peer.page.locator(field)).toBeVisible();
            return read(peer.page);
          })
          .toBe("Typed before, and after");
        await expect(banner(page)).toHaveCount(0);
        await expect(page.locator("#flash-error")).toHaveCount(0);
      });
    }
  }

  // As in a database outage: the line opens, and no page can be mounted on it.
  test("text stays while the page can't be joined, and is saved once it can", async ({ page }) => {
    test.slow();
    await openPair(page);
    const before = await stamp(page);
    await page.evaluate(() => (/** @type {any} */ (window).samePage = true));
    line.refuse();
    const restore = await line.cut();
    await typeAndLeave(page, CITATION, "Typed offline");
    restore();
    await page.waitForTimeout(14000);
    expect(line.refused()).toBeGreaterThan(1);
    expect(line.refused()).toBeLessThan(7);
    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    line.refuse(false);
    await expect.poll(() => stamp(page), { timeout: 31000 }).not.toBe(before);

    await expect.poll(() => saved(CITATION)).toBe("Typed offline");
    await expect(page.locator(CITATION)).toHaveValue("Typed offline");
    expect(await page.evaluate(() => /** @type {any} */ (window).samePage)).toBe(true);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  test("a new task that was begun is mentioned, one only opened is not", async ({ page }) => {
    await openPair(page);
    const begin = async () => {
      await page.click('[phx-click="switch_inspector_tab"][phx-value-tab="settings"]');
      await page.locator('[phx-click="task_assign_open"]').evaluate(el => /** @type {any} */ (el).click());
      await expect(page.locator('[name="task_due_on"]')).toBeAttached();
    };
    await begin();
    await offline(page, async () => {});
    await expect(page.locator('[name="task_due_on"]')).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);

    await begin();
    await page.locator('[name="task_auto_complete"]').selectOption("true");
    await offline(page, async () => {});
    await expect(page.locator("#flash-error")).toContainText("could not be restored");
  });

  // LiveView loads the page again a few seconds after such a close.
  for (const { block, field, read } of [
    { block: "quote", field: CITATION, read: at => at.locator(CITATION).inputValue() },
    { block: "rich_text", field: RICH, read: at => at.locator(RICH).innerText() },
  ]) {
    test(`typing in a ${block} block after the server closed the socket stays`, async ({
      page,
    }) => {
      test.slow();
      await openPair(page, { block });
      await expect(page.locator(field)).toBeVisible();
      const before = await stamp(page);
      await line.evict();
      await page.waitForTimeout(2500);
      expect(await stamp(page)).toBe(before);
      await page.locator(field).click();
      await page.keyboard.type("Typed after");
      await expect.poll(() => stamp(page).catch(() => before), { timeout: 20000 }).not.toBe(before);

      expect(await read(page)).toBe("Typed after");
      await expect
        .poll(async () => {
          await peer.page.reload();
          await expect(peer.page.locator(field)).toBeVisible();
          return read(peer.page);
        })
        .toBe("Typed after");
      await expect(page.locator("#flash-error")).toHaveCount(0);
    });
  }

  // ── Rich-text blocks, whose words the editor sends by itself ──────────────

  const SUPERSEDED = "reloaded the saved version";

  async function savedWords() {
    await peer.page.reload();
    await expect(peer.page.locator(RICH)).toBeVisible();
    return peer.page.locator(RICH).innerText();
  }

  // A co-editor's save the page took in, which gave the block a new editor.
  async function openRebuilt(page) {
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    const host = () => page.locator('[phx-hook="RichText"]').getAttribute("id");
    const before = await host();
    await peerSaves(TITLE, "Title by B");
    await expect(page.locator(TITLE)).toHaveValue("Title by B");
    await expect.poll(host).not.toBe(before);
    await expect(page.locator(RICH)).toBeVisible();
  }

  async function typeWords(page, words) {
    await page.locator(RICH).click();
    await page.keyboard.type(words);
  }

  async function peerSavesWords(words) {
    await typeWords(peer.page, words);
    await save(peer.page);
  }

  test("a rich-text block keeps its words after an earlier rebuild", async ({ page }) => {
    await openRebuilt(page);
    await offline(page, () => typeWords(page, "Typed offline"));

    await expect(page.locator(RICH)).toHaveText("Typed offline");
    await expect.poll(savedWords).toBe("Typed offline");
    await expect(page.locator(RICH)).toHaveText("Typed offline");
    await expect(banner(page)).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  test("rich text stays over a co-editor's, and does not replace it", async ({ page }) => {
    await openRebuilt(page);
    await offline(page, async () => {
      await typeWords(page, "Mine");
      await peerSavesWords("From B");
    });

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    expect(await savedWords()).toBe("From B");
  });

  test("rich text beside other held text stays on screen", async ({ page }) => {
    await openRebuilt(page);
    await offline(page, async () => {
      await typeAndLeave(page, TITLE, "!");
      await typeWords(page, "Mine");
      await peerSavesWords("From B");
    });

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    await expect(page.locator(TITLE)).toHaveValue(/!/);
    expect(await savedWords()).toBe("From B");
  });

  // The first page of the new process waits for the replay's answer, so the
  // words go out from the old one, over a save the new process mounted from.
  test("rich text typed while the form is being replayed does not undo a save", async ({
    page,
  }) => {
    await openRebuilt(page);
    line.hold("recover_form");
    const restore = await line.cut();
    await peerSavesWords("From B");
    restore();
    await expect.poll(() => line.held()).toBe(1);
    await typeWords(page, "Mine");
    await page.waitForTimeout(600);
    line.release();

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    expect(await savedWords()).toBe("From B");
  });

  test("rich text whose editor is replaced before the page is back is in the new one", async ({ page }) => {
    await openRebuilt(page);
    line.hold("recover_form");
    const restore = await line.cut();
    await typeWords(page, "Mine");
    // Past the editor's debounce, which would still send them.
    await page.waitForTimeout(600);
    restore();
    await expect.poll(() => line.held()).toBe(1);
    await peerSavesWords("From B");
    line.release();

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    await expect(page.locator("#flash-error")).not.toContainText(SUPERSEDED);
    expect(await savedWords()).toBe("From B");
  });

  // Every change to the form goes out under the page's last stamp until its
  // patch comes through, which steady typing holds back.
  test("rich text typed straight through a drop does not undo a save", async ({ page }) => {
    await openRebuilt(page);
    line.slow(150);
    const restore = await line.cut();
    await typeWords(page, "M");
    await peerSavesWords("From B");
    restore();
    for (let i = 0; i < 40; i++) {
      await page.keyboard.type("m");
      await page.waitForTimeout(60);
    }
    line.slow(0);

    await expect(page.locator("#flash-error, #edit-conflict").first()).toBeVisible();
    await page.waitForTimeout(3000);
    expect(await savedWords()).toContain("From B");
  });

  test("rich text typed offline stays when a co-editor changed something else", async ({
    page,
  }) => {
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    await offline(page, async () => {
      await typeWords(page, "Mine");
      await peerSaves(TITLE, "Title by B");
    });

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    expect((await savedWords()).trim()).toBe("");
    expect(await saved(TITLE)).toBe("Title by B");
  });

  test("a conflict over rich text alone outlives a drop", async ({ page }) => {
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    await typeWords(page, "Mine");
    await expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", "true");
    await peer.page.fill(TITLE, "Title by B");
    await save(peer.page);
    await expect(banner(page)).toBeVisible();
    await offline(page, async () => {});

    await expect(banner(page)).toBeVisible();
    await holdsAcross(page, () => page.locator(RICH).innerText(), "Mine", { windowMs: 2500 });
    expect(await saved(TITLE)).toBe("Title by B");
  });

  test("text the page kept is not called lost when no replay was answered", async ({ page }) => {
    test.slow();
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    await neverAnswered(page, async () => {
      await typeWords(page, "Mine");
      await page.locator(TITLE).click();
      await page.keyboard.press("End");
      await page.keyboard.type(" and mine");
    });

    await expect.poll(savedWords).toBe("Mine");
    await expect.poll(() => saved(TITLE)).toBe("Before and mine");
    await expect(page.locator(TITLE)).toHaveValue("Before and mine");
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  // The server takes no message over 8 MB, and a form's text is sent
  // percent-encoded: six characters for a Cyrillic letter.
  test("a long text does not keep the page from coming back", async ({ page }) => {
    test.slow();
    const length = () => page.locator(RICH).evaluate(el => el.textContent?.length);
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    await offline(page, async () => {
      await page.locator(RICH).click();
      await page.evaluate(() => {
        const data = new DataTransfer();
        data.setData("text/plain", Array(1500).fill("ж".repeat(1000)).join("\n\n"));
        document.activeElement?.dispatchEvent(
          new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }),
        );
      });
      await expect.poll(length).toBe(1500000);
      await typeAndLeave(page, TITLE, "Mine ");
    });

    expect(line.longest()).toBeLessThan(8000000);
    await expect.poll(() => saved(TITLE), { timeout: 30000 }).toContain("Mine");
    expect(await length()).toBe(1500000);
  });

  test("leaving the page asks about rich text typed offline, until it is saved", async ({
    page,
  }) => {
    await openPair(page, { block: "rich_text" });
    await expect(page.locator(RICH)).toBeVisible();
    const restore = await line.cut();
    await typeWords(page, "Mine");
    await dirty(page, false);
    const leave = page.locator('a[data-phx-link][href="/editor"]').first();
    await leave.click();
    await stayHere(page);
    await expect(page.locator(RICH)).toHaveText("Mine");
    restore();
    await expect.poll(savedWords).toBe("Mine");
    await dirty(page, false);
    await leave.click();
    // Unasked: an open question would have kept the page here.
    await expect(page).toHaveURL(/\/editor$/);
  });
});
