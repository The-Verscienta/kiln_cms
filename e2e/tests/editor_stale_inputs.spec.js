// @ts-check
// The focused input across a rebuild of the editor's form (#3877, #3284).
//
// When another editor saves, an idle editor's form is rebuilt from the record,
// and LiveView patches every input but the one with focus. The old value left
// there went back over the other person's with the next keystroke. Now an
// input with nothing unsent in it takes the new value (assets/js/form_focus.js),
// one holding typing stops with the conflict banner when the other person
// changed that very field, and a change already on its way is dropped with a
// message.
//
// Not covered: a real switch to another window or tab. Playwright keeps every
// page focused, so `bringToFront()` would prove nothing; check that by hand.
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

const CITATION = 'input[name="form[blocks][0][citation]"]';
const NESTED = 'input[name^="col_child["][name$="[citation]"]';
const TEXT = 'textarea[name="form[blocks][0][text]"]';
const TITLE = 'input[name="form[title]"]';
const DROPPED = "This content was reloaded while your last edit was on its way";

const stamp = page => page.locator('input[name="_form_version"]').inputValue();

// Switch `:collab_prototype` (KilnCMSWeb.Plugs.E2ECollab), returning the value
// it had: see collab.spec.js.
async function setCollab(page, enabled) {
  return page.evaluate(async enabled => {
    const token = document.querySelector('meta[name="csrf-token"]')?.getAttribute("content");
    const res = await fetch("/dev/e2e-collab", {
      method: "POST",
      headers: {"content-type": "application/json", "x-csrf-token": token || ""},
      body: JSON.stringify({enabled}),
    });
    return (await res.json()).was;
  }, enabled);
}

// Not the End key, which on macOS may scroll the page instead.
const caretToEnd = input =>
  input.evaluate(el => /** @type {HTMLInputElement} */ (el).setSelectionRange(99, 99));

test.describe("a focused input across another editor's save", () => {
  let id;
  let peer;
  let line;

  test.beforeEach(async ({page, browser}) => {
    id = null;
    peer = await newGuardedContext(browser);
    await signInAsAdmin(page);
    line = await controlLine(page);
  });

  test.afterEach(async ({page}) => {
    await peer.context.close();
    if (id) await deleteContentById(page, "page", id);
  });

  // A quote block, or one in a column, on a draft both editors have open.
  async function openPair(page, {nested = false} = {}) {
    id = await newDraftPage(page);
    await addBlock(page, nested ? "columns" : "quote");
    if (nested) {
      await page.locator('button[phx-click="col_add_child"][phx-value-type="quote"]').first().click();
      await fillNested(page, '[name$="[text]"]', "Words");
    } else {
      await page.fill('textarea[name="form[blocks][0][text]"]', "Words");
    }
    await page.fill(TITLE, "Before");
    await save(page);
    await page.reload();
    // Phoenix would otherwise swap a held WebSocket for longpoll, which the
    // route does not see.
    await page.evaluate(() => {
      /** @type {any} */ (window).liveSocket.socket.longPollFallbackMs = 0;
    });
    await signInAsEditor(peer.page);
    await peer.page.goto(new URL(page.url()).pathname);
  }

  // A nested input commits when focus leaves it.
  async function fillNested(page, selector, value) {
    const input = page.locator(`input[name^="col_child["]${selector}`).first();
    await input.fill(value);
    await input.blur();
  }

  async function peerSaves({field, value, title}) {
    if (field) {
      const input = peer.page.locator(field).first();
      await input.fill(value);
      await input.blur();
    }
    if (title) await peer.page.fill(TITLE, title);
    await save(peer.page);
  }

  // B's text goes in first and is saved later: once this person is in the field
  // its lock keeps B out (#3978, #4025). Quick enough to be ahead of B's
  // autosave. A field inside a column has no lock to wait for.
  async function peerWasIn(page, field, value) {
    const locks = !field.startsWith('input[name^="col_child[');
    const theirs = peer.page.locator(field).first();
    await theirs.fill(value);
    await theirs.blur();
    if (locks) await expect(page.locator(`${field}[readonly]`)).toHaveCount(0);
    await page.locator(field).first().click();
    if (locks) await expect(peer.page.locator(`${field}[readonly]`)).toHaveCount(1);
  }

  // What the database has, read by a page that was never part of the edit.
  async function saved(selector) {
    await peer.page.reload();
    return peer.page.locator(selector).first().inputValue();
  }

  async function autosaved(page, act) {
    const status = page.locator("#save-status");
    const before = await status.getAttribute("data-at");
    await act();
    await expect(status).not.toHaveAttribute("data-at", before || "");
  }

  for (const {name, field, nested} of [
    {name: "a block's second field", field: CITATION, nested: false},
    {name: "a field inside a column", field: NESTED, nested: true},
  ]) {
    test(`${name}: an idle caret sees the new text, and typing goes on from it`, async ({page}) => {
      await openPair(page, {nested});
      const input = page.locator(field).first();
      await peerWasIn(page, field, "From B");
      const before = await stamp(page);

      await peerSaves({title: "Title by B"});

      await expect(input).toHaveValue("From B");
      await expect(input).toBeFocused();
      expect(await stamp(page)).not.toBe(before);
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
      await expect(page.locator("#form-focus-status")).toHaveText(/Someone else changed/);

      await autosaved(page, async () => {
        await caretToEnd(input);
        await page.keyboard.type(", and A");
        await input.blur();
      });
      await expect.poll(() => saved(field)).toBe("From B, and A");
      expect(await saved(TITLE)).toBe("Title by B");
    });

    test(`${name}: typing not sent yet stays, and the banner says why`, async ({page}) => {
      await openPair(page, {nested});
      const input = page.locator(field).first();
      // Held, so the typing stays unsent for as long as the peer needs.
      line.hold("validate");
      await peerWasIn(page, field, "From B");
      await page.keyboard.type("Typed by A");
      await expect.poll(() => line.held()).toBeGreaterThan(0);

      await save(peer.page);

      await expect(page.locator("#edit-conflict")).toBeVisible();
      await expect(input).toHaveValue("Typed by A");

      // The held change arrives, and more typing: paused means nothing is saved.
      line.release();
      await page.keyboard.type(" and on");
      await input.blur();
      await holdsAcross(
        page,
        async () => (await page.locator("#edit-conflict").count()) === 1 && (await input.inputValue()),
        "Typed by A and on",
        {windowMs: 2500},
      );
      expect(await saved(field)).toBe("From B");

      page.once("dialog", dialog => dialog.accept());
      await page.getByRole("button", {name: "Reload latest"}).click();
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
      // Nor the message that came with it, back at the top right (#4025).
      await expect(page.locator("#flash-error")).toHaveCount(0);
      await expect(input).toHaveValue("From B");
      await autosaved(page, async () => {
        await input.fill("From B, then A");
        await input.blur();
      });
      await expect.poll(() => saved(field)).toBe("From B, then A");
    });
  }

  for (const collab of [false, true]) {
    test(`a change on its way during the rebuild is dropped and said so, collaboration ${
      collab ? "on" : "off"
    }`, async ({page}) => {
      const collabWas = await setCollab(page, collab);
      try {
        await openPair(page);
        const input = page.locator(CITATION);
        await input.click();
        const [nonce, generation] = (await stamp(page)).split("-");
        line.hold("validate");
        await page.keyboard.type("Typed by A");
        await expect.poll(() => line.held()).toBeGreaterThan(0);

        await peerSaves({title: "Title by B"});
        // Off the wire, not the page: LiveView keeps the patch back while the
        // form waits for the held change's reply.
        await expect
          .poll(() => line.received(`${nonce}-${Number(generation) + 1}`))
          .toBe(true);
        line.release();

        await expect(page.locator("#flash-error")).toContainText(DROPPED);
        await expect(page.locator(TITLE)).toHaveValue("Title by B");
        await expect(input).toHaveValue("Typed by A");
        await expect(page.locator("#edit-conflict")).toHaveCount(0);
        expect(await saved(TITLE)).toBe("Title by B");

        // Still on screen, so the next keystroke sends all of it.
        await page.keyboard.type("!");
        // With collaboration on only one of the two autosaves, whoever has the
        // lower user id; the other saves such a field by hand.
        if (collab) await save(page);
        await expect.poll(() => saved(CITATION)).toBe("Typed by A!");
        expect(await saved(TITLE)).toBe("Title by B");
      } finally {
        await setCollab(page, collabWas);
      }
    });
  }

  // The dialog gives focus back to the taken field, so that field was the one
  // the reload left alone.
  test("a field taken over shows what its holder had typed", async ({page}) => {
    await openPair(page);
    const field = 'textarea[name="form[blocks][0][text]"]';
    const input = page.locator(field);
    const held = peer.page.locator(field);
    await held.click();
    await expect(input).toHaveAttribute("readonly", /.*/);
    await held.fill("Words by B");

    await input.click();
    await page.locator("#takeover-confirm").click();
    await expect(input).toHaveValue("Words by B");
    await expect(input).toBeFocused();
    // The text arrives with the holder's save, just before the field unlocks.
    await expect(input).not.toHaveAttribute("readonly", /.*/);
    await autosaved(page, async () => {
      await caretToEnd(input);
      await page.keyboard.type(", and A");
    });
    await expect.poll(() => saved(field)).toBe("Words by B, and A");
  });

  test("an idle caret sees what was saved while the line was down", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    await peerWasIn(page, CITATION, "From B");
    const restore = await line.cut();
    await save(peer.page);
    await expect(input).toHaveValue("");
    restore();

    await expect(input).toHaveValue("From B");
    await expect(input).toBeFocused();
    await autosaved(page, async () => {
      await caretToEnd(input);
      await page.keyboard.type(", and A");
    });
    await expect.poll(() => saved(CITATION)).toBe("From B, and A");
  });

  // What was typed is on screen and nowhere else: the new server process never
  // had it. It stays, and is refused only if the other person changed the
  // same field meanwhile.
  test("typing done while the line was down stays, over a field nobody changed", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    const before = await stamp(page);
    await input.click();
    const restore = await line.cut();
    await page.keyboard.type("Typed offline");
    await peerSaves({title: "Title by B"});
    restore();

    await expect.poll(() => stamp(page)).not.toBe(before);
    await expect(page.locator(TITLE)).toHaveValue("Title by B");
    await expect(input).toHaveValue("Typed offline");
    await autosaved(page, () => page.keyboard.type(", and on"));
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect.poll(() => saved(CITATION)).toBe("Typed offline, and on");
    expect(await saved(TITLE)).toBe("Title by B");
  });

  test("typing done while the line was down is held over a field that changed", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    await peerWasIn(page, CITATION, "From B");
    const restore = await line.cut();
    await page.keyboard.type("Typed offline");
    await save(peer.page);
    restore();

    await expect(page.locator("#edit-conflict")).toBeVisible();
    await page.keyboard.type(", and on");
    await holdsAcross(page, () => input.inputValue(), "Typed offline, and on", {windowMs: 2500});
    expect(await saved(CITATION)).toBe("From B");
  });

  // Typing on sends it, to a process that has stopped saving. The next process
  // knows nothing of that, so the page has to.
  test("typing held over a field that changed is held again after a second drop", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    await peerWasIn(page, CITATION, "From B");
    const restore = await line.cut();
    await page.keyboard.type("Typed offline");
    await save(peer.page);
    restore();
    await expect(page.locator("#edit-conflict")).toBeVisible();
    await page.keyboard.type(", and on");
    // Past the debounce and its answer.
    await page.waitForTimeout(1000);

    const before = await stamp(page);
    (await line.cut())();
    await expect.poll(() => stamp(page)).not.toBe(before);

    await expect(page.locator("#edit-conflict")).toBeVisible();
    await page.keyboard.type("!");
    await holdsAcross(page, () => input.inputValue(), "Typed offline, and on!", {windowMs: 2500});
    expect(await saved(CITATION)).toBe("From B");
  });

  // Type while the line is down, and past the debounce, which would otherwise
  // run out after the line is back and send it.
  async function typeOffline(page, text) {
    await page.keyboard.type(text);
    await page.waitForTimeout(500);
  }

  // Leaving the field sends nothing by itself: it was typed while there was no
  // one to send it to.
  for (const {name, field, nested} of [
    {name: "a block's field", field: CITATION},
    {name: "a field inside a column", field: NESTED, nested: true},
  ]) {
    test(`${name}: typing kept through a dropped line is saved, though left at once`, async ({
      page,
    }) => {
      await openPair(page, {nested});
      const before = await stamp(page);
      await page.locator(field).click();
      const restore = await line.cut();
      await typeOffline(page, "Typed offline");
      restore();
      await expect.poll(() => stamp(page), {intervals: [20]}).not.toBe(before);
      await page.keyboard.press("Tab");

      await expect.poll(() => saved(field)).toBe("Typed offline");
      await expect(page.locator(field)).toHaveValue("Typed offline");
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
    });
  }

  // LiveView patches a copy of an element that waits for the answer to a push,
  // here the block reporting its focus. With the answer lost, the copy outlived
  // the reconnect and went over the page with that element's next answer.
  test("a patch the dropped line left unfinished does not come back later", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    const [nonce, generation] = (await stamp(page)).split("-");
    // Both of the click's pushes: the answer to the second would settle the first.
    line.hold("presence_focus", "field_focus");
    await input.click();
    await expect.poll(() => line.held()).toBeGreaterThan(1);
    await peerSaves({title: "Title by B"});
    await expect.poll(() => line.received(`${nonce}-${Number(generation) + 1}`)).toBe(true);
    await expect(page.locator(TITLE)).toHaveValue("Title by B");
    const restore = await line.cut();
    // Lost with the line, so this person never got the field's lock.
    line.hold();
    line.drop();
    await peerSaves({field: CITATION, value: "From B"});
    restore();
    await expect(input).toHaveValue("From B");

    // Leaving the block is its next push. Not for another field: the answer to
    // that one's push would bring the copy up to date first, most times.
    await input.blur();
    await holdsAcross(page, () => input.inputValue(), "From B", {stepMs: 20});
  });

  // The new process opens the inspector on its first tab, which takes the
  // focus from a field in this one.
  test("typing kept in the Settings tab is saved, though the tab closes", async ({page}) => {
    const slug = 'input[name="form[slug]"]';
    await openPair(page);
    await page.locator("#inspector-tab-settings").click();
    const input = page.locator(slug);
    await input.click();
    const typed = `${await input.inputValue()}-offline`;
    await caretToEnd(input);
    const restore = await line.cut();
    await typeOffline(page, "-offline");
    restore();

    await expect.poll(() => saved(slug)).toBe(typed);
    await expect(input).toHaveValue(typed);
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
  });

  // The old process had this text, so as far as the page knew it was sent; its
  // autosave never ran.
  test("text that was sent but not saved stays through a dropped line", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    const before = await stamp(page);
    await input.click();
    await page.keyboard.type("Not saved yet");
    await expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", "true");
    const restore = await line.cut();
    restore();

    await expect.poll(() => stamp(page)).not.toBe(before);
    await expect(input).toHaveValue("Not saved yet");
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await page.keyboard.type("!");
    await expect.poll(() => saved(CITATION)).toBe("Not saved yet!");
  });

  // ── Typing straight through a short drop ─────────────────────────────────
  //
  // LiveView locks the form from a change until its answer, so steady typing
  // keeps the new process's stamp off the page for seconds, and every change
  // meanwhile goes out under the old one's.
  //
  // Only in an input that sends every key. A block's own wait for a pause in
  // the typing, as every field with a lock does (#4025), so this takes a custom
  // field, which has no lock. One citation below covers the ones that wait.
  let customField = null;
  const custom = () => `input[name="form[custom_fields][${customField}]"]`;

  async function openPairWithCustom(page) {
    const name = `drop_${Date.now()}`;
    await page.goto("/editor/fields?type=page");
    await waitForLiveConnected(page);
    const fields = page.locator("#new-field-form");
    await fields.locator('input[name="field_definition[label]"]').fill(name);
    await fields.locator('input[name="field_definition[name]"]').fill(name);
    await fields.locator('select[name="field_definition[field_type]"]').selectOption("string");
    await fields.locator("button[type=submit]").click();
    await expect(page.locator(`code:text-is("${name}")`)).toBeVisible();
    customField = name;

    await openPair(page);
    for (const at of [page, peer.page]) {
      await waitForLiveConnected(at);
      await at.locator("#inspector-tab-settings").click();
      await expect(at.locator(custom())).toBeVisible();
    }
    // Were it to wait too, these tests would prove nothing.
    await expect(page.locator(`${custom()}[phx-debounce]`)).toHaveCount(0);
  }

  test.afterEach(async ({page}) => {
    if (!customField) return;
    await page.goto("/editor/fields?type=page");
    await waitForLiveConnected(page);
    const row = page.locator("li").filter({has: page.locator(`code:text-is("${customField}")`)});
    customField = null;
    page.removeAllListeners("dialog");
    page.once("dialog", dialog => dialog.accept());
    await row.getByRole("button", {name: "Delete field"}).click();
    await expect(row).toHaveCount(0);
  });

  // A key every 60 ms for about 4 s, with the line down for 400 ms of it.
  async function typeThroughDrop(page, {latency, meanwhile = async () => {}, field = custom()}) {
    const input = page.locator(field);
    await input.click();
    const before = await stamp(page);
    line.slow(latency);
    const restore = await line.cut();
    const back = Promise.all([meanwhile(), page.waitForTimeout(400)]).then(restore);
    let typed = "";
    for (let i = 0; i < 60; i++) {
      const key = String(i % 10);
      await page.keyboard.type(key);
      typed += key;
      await page.waitForTimeout(60);
    }
    await back;
    await expect.poll(() => stamp(page)).not.toBe(before);
    return typed;
  }

  for (const latency of [0, 60, 150]) {
    test(`typing through a short drop is saved, at ${latency} ms each way`, async ({page}) => {
      await openPairWithCustom(page);
      const typed = await typeThroughDrop(page, {latency});
      await expect(page.locator(custom())).toHaveValue(typed);

      await expect.poll(() => saved(custom())).toBe(typed);
      await expect(page.locator(custom())).toHaveValue(typed);
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
      await expect(page.locator("#flash-error")).toHaveCount(0);
    });

    test(`typing through a short drop is held over a field that changed, at ${latency} ms`, async ({
      page,
    }) => {
      await openPairWithCustom(page);
      await peer.page.fill(custom(), "From B");
      const typed = await typeThroughDrop(page, {latency, meanwhile: () => save(peer.page)});

      await expect(page.locator("#edit-conflict")).toBeVisible();
      await holdsAcross(page, () => page.locator(custom()).inputValue(), typed, {windowMs: 2500});
      expect(await saved(custom())).toBe("From B");
    });

    test(`typing through a short drop keeps another person's other field, at ${latency} ms`, async ({
      page,
    }) => {
      await openPairWithCustom(page);
      await peer.page.fill(TITLE, "Title by B");
      const typed = await typeThroughDrop(page, {latency, meanwhile: () => save(peer.page)});

      // Whether the changes got through under the new stamp is down to timing.
      // Either they are saved, or the banner is up and the text still there.
      const input = page.locator(custom());
      const banner = page.locator("#edit-conflict");
      await expect
        .poll(async () => (await banner.count()) > 0 || (await saved(custom())) === typed)
        .toBe(true);
      await holdsAcross(page, () => input.inputValue(), typed, {windowMs: 2500});
      expect(await saved(custom())).toBe((await banner.count()) ? "" : typed);
      expect(await saved(TITLE)).toBe("Title by B");
    });
  }

  test("typing through a short drop is saved in a field that waits for a pause", async ({page}) => {
    await openPair(page);
    const typed = await typeThroughDrop(page, {latency: 60, field: CITATION});

    await expect.poll(() => saved(CITATION)).toBe(typed);
    await expect(page.locator(CITATION)).toHaveValue(typed);
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  // The conflict in one field, the typing in another: only the old process and
  // the banner knew of it, and the page's inputs still hold this person's text
  // over the content the next process starts from.
  // Typing that the form rebuilt from B's save overtakes: never 300 ms apart, so
  // this debounced field sends none of it before the new form is on the page.
  async function typeOverRebuild(page) {
    const [nonce, generation] = (await stamp(page)).split("-");
    await peerWasIn(page, TEXT, "From B");
    const saving = save(peer.page);
    await expect(async () => {
      await page.keyboard.type("m");
      expect(await stamp(page)).toContain(`${nonce}-${Number(generation) + 1}-`);
    }).toPass({intervals: [40]});
    await saving;
  }

  // The banner over the text, with B's save already taken in.
  const conflicted = {
    async online(page) {
      // Late enough for the server not to have known of the typing.
      line.hold("unsent_field");
      await typeOverRebuild(page);
      line.release();
    },
    async "through a reconnect"(page) {
      const before = await stamp(page);
      await peerWasIn(page, TEXT, "From B");
      const restore = await line.cut();
      await typeOffline(page, "Mine");
      await save(peer.page);
      restore();
      await expect.poll(() => stamp(page)).not.toBe(before);
    },
  };

  for (const [how, conflict] of Object.entries(conflicted)) {
    for (const latency of [0, 60, 150]) {
      test(`a conflict met ${how} outlives typing elsewhere through a drop, at ${latency} ms`, async ({
        page,
      }) => {
        await openPairWithCustom(page);
        await conflict(page);
        await expect(page.locator("#edit-conflict")).toBeVisible();
        await page.keyboard.type("y");
        await page.waitForTimeout(1000);

        await page.locator(custom()).click();
        await page.waitForTimeout(600);
        const typed = await typeThroughDrop(page, {latency});
        // Past an autosave.
        await page.waitForTimeout(4000);
        line.slow(0);
        await expect(page.locator(custom())).toHaveValue(typed);
        expect(await saved(TEXT)).toBe("From B");
        // The text gave way to B's, and the page says so.
        await expect(page.locator("#edit-conflict, #flash-error").first()).toBeVisible();
      });
    }
  }

  // Between the rebuild reaching the page and the banner: the page knows, the
  // server is being told.
  for (const latency of [0, 60, 150]) {
    test(`a drop just before the banner does not lose the conflict, at ${latency} ms`, async ({
      page,
    }) => {
      await openPairWithCustom(page);
      line.hold("unsent_field", "validate");
      await typeOverRebuild(page);
      await expect(page.locator("#edit-conflict")).toHaveCount(0);

      // No answer from here on: one would give the field left B's text. What was
      // held goes with the line.
      line.slow(2000);
      await page.locator(custom()).click();
      const typed = await typeThroughDrop(page, {latency, meanwhile: async () => line.release()});
      await page.waitForTimeout(4000);
      line.slow(0);
      await expect(page.locator(custom())).toHaveValue(typed);
      expect(await saved(TEXT)).toBe("From B");
      // The text gave way to B's, and the page says so.
      await expect(page.locator("#edit-conflict, #flash-error").first()).toBeVisible();
    });
  }

  // The old process outlives a line that just went quiet, so its autosave still
  // runs, and the page never hears of it.
  test("typing on over this person's own autosave, which the page missed, is saved", async ({
    page,
  }) => {
    await openPair(page);
    const input = page.locator(CITATION);
    await input.click();
    await page.keyboard.type("Sent");
    await expect(page.locator("#page-editor")).toHaveAttribute("data-dirty", "true");
    line.linger(4000);
    const restore = await line.cut();
    await typeOffline(page, " and more");
    await expect.poll(() => saved(CITATION)).toBe("Sent");
    restore();

    await expect.poll(() => saved(CITATION)).toBe("Sent and more");
    await expect(input).toHaveValue("Sent and more");
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
  });

  // ── The dates, which LiveView never patches ───────────────────────────────

  const UNPUBLISH = '[data-local-input][id^="unpublish-at-local"]';
  const SCHEDULED = '[data-local-input][id^="scheduled-at-local"]';
  const DATE = "2099-05-01T10:00";

  const openDates = async at => {
    await at.locator("#inspector-tab-settings").click();
    await expect(at.locator(UNPUBLISH)).toBeVisible();
  };

  async function peerSetsUnpublish() {
    await openDates(peer.page);
    await peer.page.locator(UNPUBLISH).fill(DATE);
    await save(peer.page);
  }

  async function savedUnpublish() {
    await peer.page.reload();
    return peer.page.locator(UNPUBLISH).inputValue();
  }

  // Two of a date's parts: nothing the page can send, or the server know of.
  async function halfType(page, selector) {
    await page.locator(selector).click({position: {x: 15, y: 15}});
    await page.keyboard.type("0102");
    expect(await halfTyped(page, selector)).toBe(true);
  }

  const halfTyped = (page, selector) =>
    page
      .locator(selector)
      .evaluate(el => /** @type {HTMLInputElement} */ (el).validity.badInput);

  test("a date saved while the line was down survives the next keystroke", async ({page}) => {
    await openPair(page);
    await openDates(page);
    const restore = await line.cut();
    await peerSetsUnpublish();
    restore();

    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await autosaved(page, () => page.fill(CITATION, "By A"));
    await expect.poll(() => saved(CITATION)).toBe("By A");
    expect(await savedUnpublish()).toBe(DATE);
  });

  test("a date set while the line was down is saved", async ({page}) => {
    await openPair(page);
    await openDates(page);
    const restore = await line.cut();
    await page.locator(UNPUBLISH).fill(DATE);
    restore();

    await expect.poll(() => savedUnpublish()).toBe(DATE);
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
  });

  // An editor may not set the unpublish date of a live page, so the publish
  // swaps that input for one that is locked. A proposed date has no input there.
  for (const {name, selector, gone} of [
    {name: "unpublish", selector: UNPUBLISH, gone: at => expect(at).toBeDisabled()},
    {
      name: "proposed",
      selector: '[data-local-input][id^="proposed-publish-at-local"]',
      gone: at => expect(at).toHaveCount(0),
    },
  ]) {
    test(`a half-typed ${name} date that a publish takes away is said`, async ({page}) => {
      await openPair(page);
      await openDates(peer.page);
      await halfType(peer.page, selector);
      await page
        .locator('button[phx-value-action="publish"], button[phx-click="publish"]')
        .first()
        .click();

      await gone(peer.page.locator(selector));
      await expect(peer.page.locator("#flash-error")).toContainText("half typed");
    });
  }

  test("Reload latest clears a half-typed date without more words", async ({page}) => {
    await openPair(page);
    await openDates(page);
    await halfType(page, UNPUBLISH);
    await peerSetsUnpublish();
    await expect(page.locator("#edit-conflict")).toBeVisible();
    page.on("dialog", dialog => dialog.accept());
    await page.locator('button[phx-click="reload_conflict"]').click();

    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    // Nor the one that came with the banner.
    await holdsAcross(page, () => page.locator("#flash-error").count(), 0);
  });

  test("a half-typed date outlives a reconnect, and is held over one that changed", async ({
    page,
  }) => {
    await openPair(page);
    await openDates(page);
    await halfType(page, UNPUBLISH);

    const before = await stamp(page);
    (await line.cut())();
    await expect.poll(() => stamp(page)).not.toBe(before);
    expect(await halfTyped(page, UNPUBLISH)).toBe(true);
    await expect(page.locator("#edit-conflict")).toHaveCount(0);

    const restore = await line.cut();
    await peerSetsUnpublish();
    restore();
    await expect(page.locator("#edit-conflict")).toBeVisible();
    expect(await halfTyped(page, UNPUBLISH)).toBe(true);
    expect(await savedUnpublish()).toBe(DATE);
  });

  // The date's own hook is told it went only after the page has been stamped.
  test("after Reload latest over a held date, a short drop is not a conflict", async ({page}) => {
    await openPair(page);
    await openDates(page);
    const restore = await line.cut();
    await page.locator(UNPUBLISH).fill("2099-03-03T10:00");
    await peerSetsUnpublish();
    restore();
    await expect(page.locator("#edit-conflict")).toBeVisible();

    page.on("dialog", dialog => dialog.accept());
    await page.locator('button[phx-click="reload_conflict"]').click();
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await expect(page.locator("#flash-error")).toHaveCount(0);

    const before = await stamp(page);
    expect(before).toMatch(/-\d+-[0-9a-f]+$/);
    const back = await line.cut();
    await page.locator(CITATION).click();
    await page.keyboard.type("By A");
    back();
    await expect.poll(() => stamp(page)).not.toBe(before);
    await expect.poll(() => saved(CITATION)).toBe("By A");
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator("#flash-error")).toHaveCount(0);
  });

  // The other person's date remounted the input under a new id, which the new
  // process gives it again (#3972).
  test("a half-typed date outlives a reconnect after it was remounted", async ({page}) => {
    await openPair(page);
    await openDates(page);
    await peerSetsUnpublish();
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await page.locator(UNPUBLISH).click({position: {x: 15, y: 15}});
    await page.keyboard.press("Delete");
    expect(await halfTyped(page, UNPUBLISH)).toBe(true);

    const before = await stamp(page);
    (await line.cut())();
    await expect.poll(() => stamp(page)).not.toBe(before);

    expect(await halfTyped(page, UNPUBLISH)).toBe(true);
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    expect(await savedUnpublish()).toBe(DATE);
  });

  test("a half-typed date outlives a save of another date", async ({page}) => {
    await openPair(page);
    await openDates(page);
    await halfType(page, SCHEDULED);

    await peerSetsUnpublish();

    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    expect(await halfTyped(page, SCHEDULED)).toBe(true);
    await expect(page.locator(SCHEDULED)).toBeFocused();
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
  });
});
