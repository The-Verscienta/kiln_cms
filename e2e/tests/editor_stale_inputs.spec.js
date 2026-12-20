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
  addBlock,
  save,
  deleteContentById,
  holdsAcross,
} = require("./fixtures");

const CITATION = 'input[name="form[blocks][0][citation]"]';
const NESTED = 'input[name^="col_child["][name$="[citation]"]';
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

// Hold back the LiveView events `hold` names on their way to the server, from
// the pages loaded after this call; `release` sends them on, in order.
// `received` is whether the server has sent a frame holding some text. `cut`
// drops the line and keeps it down until the function it returns is called.
// `slow` makes every frame take that many milliseconds, each way. `linger` is
// how long the server takes to notice that the line is gone.
async function controlLine(page) {
  const line = {hold: [], held: [], down: null, received: [], latency: 0, linger: 0};
  const later = send => (line.latency ? setTimeout(send, line.latency) : send());
  await page.routeWebSocket(/\/live\/websocket/, async ws => {
    if (line.down) await line.down;
    const server = ws.connectToServer();
    ws.onClose(() => setTimeout(() => server.close(), line.linger));
    ws.onMessage(message => {
      const frame = typeof message === "string" ? JSON.parse(message) : null;
      if (frame?.[3] === "event" && line.hold.includes(frame[4].event)) {
        line.held.push(() => server.send(message));
      } else {
        later(() => server.send(message));
      }
    });
    server.onMessage(message => {
      line.received.push(String(message));
      later(() => ws.send(message));
    });
  });
  return {
    hold: (...events) => (line.hold = events),
    slow: ms => (line.latency = ms),
    linger: ms => (line.linger = ms),
    held: () => line.held.length,
    received: text => line.received.some(message => message.includes(text)),
    release: () => {
      line.hold = [];
      line.held.splice(0).forEach(send => send());
    },
    cut: async () => {
      let restore;
      line.down = new Promise(resolve => (restore = resolve));
      // An abnormal close, as a lost network gives: see editor_body_upload.spec.js.
      await page.evaluate(() =>
        /** @type {any} */ (window).liveSocket.socket.conn.onclose({
          code: 1006,
          reason: "abnormal",
          wasClean: false,
        })
      );
      return () => {
        line.down = null;
        restore();
      };
    },
  };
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
      await input.click();
      const before = await stamp(page);

      await peerSaves({field, value: "From B", title: "Title by B"});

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
      await input.click();
      // Held, so the typing stays unsent for as long as the peer needs.
      line.hold("validate");
      await page.keyboard.type("Typed by A");
      await expect.poll(() => line.held()).toBeGreaterThan(0);

      await peerSaves({field, value: "From B"});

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

      // The message that came with the banner lies over its button.
      await page.locator("#flash-group").getByRole("button", {name: "close"}).first().click();
      page.once("dialog", dialog => dialog.accept());
      await page.getByRole("button", {name: "Reload latest"}).click();
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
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
    // Typing within the input's 300 ms debounce would cancel the focus event,
    // and with it the lock.
    await expect(input).toHaveAttribute("readonly", /.*/);
    await held.fill("Words by B");

    await input.click();
    await page.locator("#takeover-confirm").click();
    await expect(input).toHaveValue("Words by B");
    await expect(input).toBeFocused();
    await autosaved(page, async () => {
      await caretToEnd(input);
      await page.keyboard.type(", and A");
    });
    await expect.poll(() => saved(field)).toBe("Words by B, and A");
  });

  test("an idle caret sees what was saved while the line was down", async ({page}) => {
    await openPair(page);
    const input = page.locator(CITATION);
    await input.click();
    const restore = await line.cut();
    await peerSaves({field: CITATION, value: "From B"});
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
    await input.click();
    const restore = await line.cut();
    await page.keyboard.type("Typed offline");
    await peerSaves({field: CITATION, value: "From B"});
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
    await input.click();
    const restore = await line.cut();
    await page.keyboard.type("Typed offline");
    await peerSaves({field: CITATION, value: "From B"});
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
    line.hold("presence_focus");
    await input.click();
    await expect.poll(() => line.held()).toBeGreaterThan(0);
    await peerSaves({title: "Title by B"});
    await expect.poll(() => line.received(`${nonce}-${Number(generation) + 1}`)).toBe(true);
    await expect(page.locator(TITLE)).toHaveValue("Title by B");
    const restore = await line.cut();
    line.release();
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

  // A key every 60 ms for about 4 s, with the line down for 400 ms of it.
  async function typeThroughDrop(page, {latency, meanwhile = async () => {}, field = CITATION}) {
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
      await openPair(page);
      const typed = await typeThroughDrop(page, {latency});
      await expect(page.locator(CITATION)).toHaveValue(typed);

      await expect.poll(() => saved(CITATION)).toBe(typed);
      await expect(page.locator(CITATION)).toHaveValue(typed);
      await expect(page.locator("#edit-conflict")).toHaveCount(0);
      await expect(page.locator("#flash-error")).toHaveCount(0);
    });

    test(`typing through a short drop is held over a field that changed, at ${latency} ms`, async ({
      page,
    }) => {
      await openPair(page);
      await peer.page.fill(CITATION, "From B");
      const typed = await typeThroughDrop(page, {latency, meanwhile: () => save(peer.page)});

      await expect(page.locator("#edit-conflict")).toBeVisible();
      await holdsAcross(page, () => page.locator(CITATION).inputValue(), typed, {windowMs: 2500});
      expect(await saved(CITATION)).toBe("From B");
    });

    test(`typing through a short drop keeps another person's other field, at ${latency} ms`, async ({
      page,
    }) => {
      await openPair(page);
      await peer.page.fill(TITLE, "Title by B");
      const typed = await typeThroughDrop(page, {latency, meanwhile: () => save(peer.page)});

      // Whether the changes got through under the new stamp is down to timing.
      // Either they are saved, or the banner is up and the text still there.
      const input = page.locator(CITATION);
      const banner = page.locator("#edit-conflict");
      await expect
        .poll(async () => (await banner.count()) > 0 || (await saved(CITATION)) === typed)
        .toBe(true);
      await holdsAcross(page, () => input.inputValue(), typed, {windowMs: 2500});
      expect(await saved(CITATION)).toBe((await banner.count()) ? "" : typed);
      expect(await saved(TITLE)).toBe("Title by B");
    });
  }

  // The conflict in one field, the typing in another: only the old process and
  // the banner knew of it, and the page's inputs still hold this person's text
  // over the content the next process starts from.
  const TEXT = 'textarea[name="form[blocks][0][text]"]';

  // Typing that the form rebuilt from B's save overtakes: never 300 ms apart, so
  // this debounced field sends none of it before the new form is on the page.
  async function typeOverRebuild(page) {
    await page.locator(TEXT).click();
    const [nonce, generation] = (await stamp(page)).split("-");
    await peer.page.fill(TEXT, "From B");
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
      await page.locator(TEXT).click();
      const restore = await line.cut();
      await typeOffline(page, "Mine");
      await peerSaves({field: TEXT, value: "From B"});
      restore();
      await expect.poll(() => stamp(page)).not.toBe(before);
    },
  };

  for (const [how, conflict] of Object.entries(conflicted)) {
    for (const latency of [0, 60, 150]) {
      test(`a conflict met ${how} outlives typing elsewhere through a drop, at ${latency} ms`, async ({
        page,
      }) => {
        await openPair(page);
        await conflict(page);
        await expect(page.locator("#edit-conflict")).toBeVisible();
        await page.keyboard.type("y");
        await page.waitForTimeout(1000);

        await page.locator(CITATION).click();
        await page.waitForTimeout(600);
        const typed = await typeThroughDrop(page, {latency, field: CITATION});
        // Past an autosave.
        await page.waitForTimeout(4000);
        line.slow(0);
        await expect(page.locator(CITATION)).toHaveValue(typed);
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
      await openPair(page);
      line.hold("unsent_field", "validate");
      await typeOverRebuild(page);
      await expect(page.locator("#edit-conflict")).toHaveCount(0);

      // No answer from here on: one would give the field left B's text. What was
      // held goes with the line.
      line.slow(2000);
      await page.locator(CITATION).click();
      const typed = await typeThroughDrop(page, {latency, field: CITATION, meanwhile: async () => line.release()});
      await page.waitForTimeout(4000);
      line.slow(0);
      await expect(page.locator(CITATION)).toHaveValue(typed);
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
    // The toast over the button.
    await page.locator("#flash-error button").first().click();
    await page.locator('button[phx-click="reload_conflict"]').click();

    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await page.waitForTimeout(500);
    await expect(page.locator("#flash-error")).toHaveCount(0);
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
    // The inspector opens on its first tab again, which takes the caret but not
    // the digits.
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
    await page.locator("#flash-error button").first().click();
    await page.locator('button[phx-click="reload_conflict"]').click();
    await expect(page.locator("#edit-conflict")).toHaveCount(0);
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);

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
  // process, counting from zero, does not give it again: the digits go.
  test("a half-typed date the new process can't keep is at least said", async ({page}) => {
    await openPair(page);
    await openDates(page);
    await peerSetsUnpublish();
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
    await page.locator(UNPUBLISH).click({position: {x: 15, y: 15}});
    await page.keyboard.press("Delete");
    expect(await halfTyped(page, UNPUBLISH)).toBe(true);

    (await line.cut())();

    await expect(page.locator("#edit-conflict")).toBeVisible();
    await expect(page.locator(UNPUBLISH)).toHaveValue(DATE);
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
