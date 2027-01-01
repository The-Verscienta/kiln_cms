// @ts-check
// Live collaborative editing of a rich-text block (KilnCMS.Collab.Crdt): two
// browsers on one draft, each block bound to the same Y.Doc over /ws/collab
// (`mountCollab` in assets/js/rich_text.js, `acquireDoc` in assets/js/collab.js).
//
// Nothing else in the suite checks that the words actually travel. During the
// TipTap 3 move (#1957) y-tiptap began rendering the shared doc synchronously
// inside `new Editor`, so `onUpdate` fired before `hook.slash` existed; the
// throw aborted the constructor, no peer ever synced, and every editor spec
// still passed — each of them is one browser, and a block that renders its
// stored HTML looks the same whether or not it is wired to anybody. Only a
// second peer seeing the first one's keystrokes proves the binding is live.
//
// Two different accounts, not the admin twice: the advisory field lock (#140)
// and the remote caret's label are both per user. While A's caret is in the
// block, B's copy is `contenteditable=false` (the lock); A clicking away
// releases it, which is how the turn passes to B here.
//
// The flag is off for the rest of the suite (config/e2e.exs, as in prod), so
// this spec turns it on through the e2e-only `/dev/e2e-collab` route and puts
// it back afterwards. It is VM-global and read on every editor mount, so it is
// switched on before either peer opens the editor.
const {
  test,
  expect,
  signInAsAdmin,
  signInAsEditor,
  newDraftPage,
  addBlock,
  save,
  newGuardedContext,
  deleteContentById,
  confirmDialog,
} = require("./fixtures");

const EDITOR_SELECTOR = '[phx-hook="RichText"] .ProseMirror';

// Every uncaught error on a page, so the test can say there were none. The
// #1957 regression was exactly this: a throw inside the editor's constructor
// that broke the block without breaking anything a single-peer spec looks at.
function collectPageErrors(page) {
  const errors = [];
  page.on("pageerror", err => errors.push(err.message));
  return errors;
}

// Switch `:collab_prototype` (KilnCMSWeb.Plugs.E2ECollab), returning the value
// it had. Sent from a signed-in page, which carries the CSRF token the
// dev-tools scope's `protect_from_forgery` asks for.
async function setCollab(page, enabled) {
  const reply = await page.evaluate(async enabled => {
    const token = document.querySelector('meta[name="csrf-token"]')?.getAttribute("content");
    const res = await fetch("/dev/e2e-collab", {
      method: "POST",
      headers: {"content-type": "application/json", "x-csrf-token": token || ""},
      body: JSON.stringify({enabled}),
    });
    return {status: res.status, body: await res.json()};
  }, enabled);
  expect(reply.status).toBe(200);
  expect(reply.body.enabled).toBe(enabled);
  return reply.body.was;
}

// The document's own text. A remote caret is a widget INSIDE the editor, and
// its label holds the collaborator's initials, so `toHaveText` on the editor
// reads "Alpha from A and BDE" the moment B's caret arrives. Strip the carets
// first, polling like `toHaveText` would.
function expectDocText(editor, text) {
  return expect
    .poll(() =>
      editor.evaluate(el => {
        const copy = el.cloneNode(true);
        copy.querySelectorAll(".collaboration-carets__caret").forEach(caret => caret.remove());
        return copy.textContent;
      })
    )
    .toBe(text);
}

// The rich-text body events (`rich_text_body`, `rich_text_mirror`) a page
// sends over its LiveView socket, from now on. `count()` is both kinds,
// `count(name)` one of them. Matched on the frame text: the event name is a
// quoted string in the LiveView message either way.
function recordLiveEvents(page) {
  const sent = [];
  page.on("websocket", ws => {
    if (!ws.url().includes("/live/websocket")) return;
    ws.on("framesent", ({payload}) => {
      const text = typeof payload === "string" ? payload : payload.toString();
      for (const name of ["rich_text_body", "rich_text_mirror"]) {
        if (text.includes(`"${name}"`)) sent.push(name);
      }
    });
  });
  return {count: name => (name ? sent.filter(n => n === name).length : sent.length)};
}

// Put the caret at the end of the block's (single-line) text and type.
async function typeAtEnd(page, editor, text) {
  await editor.click();
  await expect(editor).toBeFocused();
  await page.keyboard.press("End");
  await page.keyboard.type(text);
}

test.describe("live collaborative editing", () => {
  test("two peers see each other's typing, and the other's caret", async ({page, browser}) => {
    const errorsA = collectPageErrors(page);
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;
    const peer = await newGuardedContext(browser);
    const errorsB = collectPageErrors(peer.page);

    try {
      id = await newDraftPage(page);

      // ── Peer A starts the document ──────────────────────────────────────
      await addBlock(page, "rich_text");
      const first = page.locator(EDITOR_SELECTOR).first();
      await expect(first).toBeVisible();
      await first.click();
      await page.keyboard.type("Alpha");
      await save(page);

      // A saved block has its stable id, so after the reload it binds to the
      // block's own fragment of the document's room.
      await page.reload();
      const host = page.locator('[phx-hook="RichText"]').first();
      await expect(host).toHaveAttribute("data-collab-topic", `collab:page:${id}`);
      await expect(host).toHaveAttribute("data-collab-fragment", /^block-/);
      const editorA = page.locator(EDITOR_SELECTOR).first();
      await expectDocText(editorA, "Alpha");

      // ── Peer B joins the same editor URL ────────────────────────────────
      await signInAsEditor(peer.page);
      await peer.page.goto(new URL(page.url()).pathname);
      const editorB = peer.page.locator(EDITOR_SELECTOR).first();
      await expect(editorB).toBeVisible();
      // The joiner takes the room's state rather than seeding from the stored
      // HTML too — seeding on top of the CRDT would show the prose twice.
      await expectDocText(editorB, "Alpha");
      await expectDocText(editorA, "Alpha");

      // ── A types, B sees it ──────────────────────────────────────────────
      await typeAtEnd(page, editorA, " from A");
      await expectDocText(editorB, "Alpha from A");
      // A holds the block's field lock while focused, so B's copy is read-only.
      await expect(editorB).toHaveAttribute("contenteditable", "false");

      // ── A clicks away, B takes the turn, A sees it ──────────────────────
      await page.locator('input[name$="[title]"]').click();
      await expect(editorB).toHaveAttribute("contenteditable", "true");
      await typeAtEnd(peer.page, editorB, " and B");
      await expectDocText(editorA, "Alpha from A and B");
      await expectDocText(editorB, "Alpha from A and B");

      // ── B's caret renders in A's editor, colored and labelled ───────────
      const caret = editorA.locator(".collaboration-carets__caret");
      await expect(caret).toHaveCount(1);
      const borderColor = await caret.evaluate(el => getComputedStyle(el).borderLeftColor);
      expect(borderColor).not.toBe("rgba(0, 0, 0, 0)");
      expect(borderColor).not.toBe("transparent");
      // "Demo Editor", the seeded editor (priv/repo/seeds.exs).
      await expect(caret.locator(".collaboration-carets__label")).toHaveText("DE");

      // Nothing was doubled by either join, and neither page threw.
      expect(errorsA).toEqual([]);
      expect(errorsB).toEqual([]);
    } finally {
      await peer.context.close();
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  });

  // #3462: the Yjs binding applies another peer's text as an ordinary
  // ProseMirror transaction, so TipTap's onUpdate fired for it and EVERY tab
  // in the room pushed `rich_text_body` per remote keystroke — N events for
  // one letter, and a tab nobody touched never idled out (the event counts as
  // activity). Only the elected persister's tab relays remote text now, as
  // `rich_text_mirror`; the others push nothing until their own person types.
  test("a remote edit sends no body from a tab that does not persist", async ({page, browser}) => {
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;
    const peer = await newGuardedContext(browser);

    try {
      id = await newDraftPage(page);
      await addBlock(page, "rich_text");
      const first = page.locator(EDITOR_SELECTOR).first();
      await expect(first).toBeVisible();
      await first.click();
      await page.keyboard.type("Alpha");
      await save(page);

      // From here on, count the body events each tab sends over its LiveView
      // socket. Listening before the reload and the join catches every socket.
      const sentA = recordLiveEvents(page);
      const sentB = recordLiveEvents(peer.page);
      await page.reload();
      await signInAsEditor(peer.page);
      await peer.page.goto(new URL(page.url()).pathname);

      const hostA = page.locator('[phx-hook="RichText"]').first();
      const hostB = peer.page.locator('[phx-hook="RichText"]').first();
      // Both present: exactly one of them is elected (lowest user id).
      await expect
        .poll(async () =>
          [await hostA.getAttribute("data-collab-persister"), await hostB.getAttribute("data-collab-persister")]
            .sort()
            .join(",")
        )
        .toBe("false,true");

      const aPersists = (await hostA.getAttribute("data-collab-persister")) === "true";
      const typer = aPersists ? {page, sent: sentA} : {page: peer.page, sent: sentB};
      const passive = aPersists ? {page: peer.page, sent: sentB} : {page, sent: sentA};
      const typerEditor = typer.page.locator(EDITOR_SELECTOR).first();
      const passiveEditor = passive.page.locator(EDITOR_SELECTOR).first();
      await expectDocText(passiveEditor, "Alpha");
      await expectDocText(typerEditor, "Alpha");

      // ── The persister types; the other tab only watches ─────────────────
      const passiveBefore = passive.sent.count();
      const typerBefore = typer.sent.count("rich_text_body");
      await typeAtEnd(typer.page, typerEditor, " typed");
      await expectDocText(passiveEditor, "Alpha typed");
      await expect.poll(() => typer.sent.count("rich_text_body")).toBeGreaterThan(typerBefore);
      // Past the editor's 300 ms debounce, so a push would have gone out.
      await passive.page.waitForTimeout(1_000);
      expect(passive.sent.count()).toBe(passiveBefore);

      // ── The other tab types; the persister relays it, not as its own ───
      await typer.page.locator('input[name$="[title]"]').click();
      await expect(passiveEditor).toHaveAttribute("contenteditable", "true");
      const typerBodies = typer.sent.count("rich_text_body");
      const typerMirrors = typer.sent.count("rich_text_mirror");
      await typeAtEnd(passive.page, passiveEditor, " back");
      await expectDocText(typerEditor, "Alpha typed back");
      await expect.poll(() => typer.sent.count("rich_text_mirror")).toBeGreaterThan(typerMirrors);
      expect(typer.sent.count("rich_text_body")).toBe(typerBodies);
    } finally {
      await peer.context.close();
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  });

  // #2772: the block used to wait on the collab join before mounting TipTap,
  // and a socket that never connected left it with no editor at all. Closing
  // every /ws/collab handshake stands in for an expired token after a deploy
  // or a proxy that drops WebSockets; the LiveView socket is left alone.
  test("a block whose collab socket can't connect still mounts and saves", async ({page}) => {
    const errors = collectPageErrors(page);
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;

    try {
      id = await newDraftPage(page);
      await addBlock(page, "rich_text");
      const first = page.locator(EDITOR_SELECTOR).first();
      await expect(first).toBeVisible();
      await first.click();
      await page.keyboard.type("Before");
      await save(page);

      await page.routeWebSocket(/\/ws\/collab\//, ws => ws.close());
      await page.reload();

      const host = page.locator('[phx-hook="RichText"]').first();
      await expect(host).toHaveAttribute("data-collab-topic", `collab:page:${id}`);
      const editor = page.locator(EDITOR_SELECTOR).first();
      await expect(editor).toBeVisible();
      await expect(editor).toHaveText("Before");
      await expect(host.locator("[data-collab-unavailable]")).toBeVisible();

      // Saves through the single-user path: the words survive a reload.
      await typeAtEnd(page, editor, " and after");
      await save(page);
      await page.reload();
      await expect(page.locator(EDITOR_SELECTOR).first()).toHaveText("Before and after");

      expect(errors).toEqual([]);
    } finally {
      await page.unrouteAll({behavior: "ignoreErrors"});
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  });

  // #3941: the admin allowlist refuses the collab connection. The server
  // answers every join of such a connection with this error; the test answers
  // in its place, since the e2e site has no allowlist to be outside of. A frame
  // is `[join_ref, ref, topic, event, payload]`.
  const refuseJoins = ws =>
    ws.onMessage(message => {
      const [joinRef, ref, topic, event] = JSON.parse(message.toString());
      if (event !== "phx_join") return;
      const response = {reason: "network refused"};
      ws.send(JSON.stringify([joinRef, ref, topic, "phx_reply", {status: "error", response}]));
    });

  const editorLoads = page => {
    const loads = [];
    page.on("request", request => {
      if (request.isNavigationRequest() && /\/editor\//.test(request.url())) {
        loads.push(new URL(request.url()).pathname);
      }
    });
    return loads;
  };

  const REFUSED_PAGE = "/editor/collaboration-refused";
  const REFUSED_TITLE = "Editing together isn't available from this network";

  test("a refused collab connection reloads once, then settles on a page that says so", async ({
    page,
  }) => {
    const errors = collectPageErrors(page);
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;

    try {
      id = await newDraftPage(page);
      await addBlock(page, "rich_text");
      const editor = page.locator(EDITOR_SELECTOR).first();
      await expect(editor).toBeVisible();
      await editor.click();
      await page.keyboard.type("Before");
      await save(page);

      await page.routeWebSocket(/\/ws\/collab\//, refuseJoins);
      const loads = editorLoads(page);
      const document = new URL(page.url()).pathname;
      await page.goto(document);

      await expect(page).toHaveURL(REFUSED_PAGE);
      await expect(page.getByRole("heading", {name: REFUSED_TITLE})).toBeVisible();
      // The visit, the one reload, and the page it settles on.
      expect(loads).toEqual([document, document, REFUSED_PAGE]);

      // It stays there.
      await page.waitForTimeout(1500);
      expect(loads).toHaveLength(3);
      expect(errors).toEqual([]);
    } finally {
      await page.unrouteAll({behavior: "ignoreErrors"});
      await page.goto("/editor");
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  });

  test("text the room never got is saved before a refused tab reloads", async ({page}) => {
    const errors = collectPageErrors(page);
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;

    try {
      id = await newDraftPage(page);
      await addBlock(page, "rich_text");
      const editor = page.locator(EDITOR_SELECTOR).first();
      await expect(editor).toBeVisible();
      await editor.click();
      await page.keyboard.type("Before");
      await save(page);

      // The room as it is, until `cut()`: from then on what this page types goes
      // nowhere, and the connection it makes next is refused.
      let refusing = false;
      let open = null;
      await page.routeWebSocket(/\/ws\/collab\//, ws => {
        if (refusing) return refuseJoins(ws);
        open = ws;
        const server = ws.connectToServer();
        ws.onMessage(message => refusing || server.send(message));
      });
      await page.reload();
      await expectDocText(editor, "Before");
      await expect.poll(() => open !== null).toBe(true);

      const dialogs = [];
      page.on("dialog", dialog => {
        dialogs.push(dialog.type());
        dialog.accept().catch(() => {});
      });
      const loads = editorLoads(page);

      refusing = true;
      await typeAtEnd(page, editor, " and after");
      await open.close();

      await expect(page).toHaveURL(REFUSED_PAGE, {timeout: 20_000});
      expect(loads.at(-1)).toBe(REFUSED_PAGE);
      // Nothing was left unsaved, so the browser had nothing to ask about.
      expect(dialogs).toEqual([]);

      // Without collaboration the editor shows what was saved.
      await page.unrouteAll({behavior: "ignoreErrors"});
      await page.goto("/editor");
      await setCollab(page, false);
      await page.goto(loads[0]);
      await expect(page.locator(EDITOR_SELECTOR).first()).toHaveText("Before and after");
      expect(errors).toEqual([]);
    } finally {
      await page.unrouteAll({behavior: "ignoreErrors"});
      await page.goto("/editor");
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  });

  // Two editors on one saved draft, the admin on `page` and the editor on the
  // peer. `run` gets the tab the room elected to save for everybody and the
  // other one, whose collab line `cut()` drops for good: what it makes next is
  // refused.
  async function withRefusableCoEditor({page, browser}, run) {
    await signInAsAdmin(page);
    const collabWas = await setCollab(page, true);
    let id;
    const peer = await newGuardedContext(browser);

    try {
      id = await newDraftPage(page);
      await addBlock(page, "rich_text");
      const first = page.locator(EDITOR_SELECTOR).first();
      await expect(first).toBeVisible();
      await first.click();
      await page.keyboard.type("Alpha");
      await save(page);

      const tabs = [];
      for (const tab of [page, peer.page]) {
        let refusing = false;
        let open = null;
        await tab.routeWebSocket(/\/ws\/collab\//, ws => {
          if (refusing) return refuseJoins(ws);
          open = ws;
          const server = ws.connectToServer();
          ws.onMessage(message => refusing || server.send(message));
        });
        tabs.push({
          page: tab,
          editor: tab.locator(EDITOR_SELECTOR).first(),
          title: tab.locator('input[name$="[title]"]'),
          form: tab.locator("#page-editor"),
          host: tab.locator('[phx-hook="RichText"]').first(),
          cut: async () => {
            refusing = true;
            await open.close();
          },
        });
      }
      await page.reload();
      await signInAsEditor(peer.page);
      const document = new URL(page.url()).pathname;
      await peer.page.goto(document);

      const elected = () =>
        Promise.all(tabs.map(({host}) => host.getAttribute("data-collab-persister")));
      await expect.poll(async () => (await elected()).sort().join(",")).toBe("false,true");
      const saver = tabs[(await elected()).indexOf("true")];
      const other = tabs.find(tab => tab !== saver);
      for (const {editor} of tabs) await expectDocText(editor, "Alpha");

      await run({saver, other, document});
    } finally {
      await peer.page.unrouteAll({behavior: "ignoreErrors"});
      await peer.context.close();
      await page.unrouteAll({behavior: "ignoreErrors"});
      await page.goto("/editor");
      await setCollab(page, collabWas);
      if (id) await deleteContentById(page, "page", id);
    }
  }

  // Answers every question the browser or the page asks, and keeps a list.
  function answerDialogs(page, answer) {
    const dialogs = [];
    page.on("dialog", dialog => {
      dialogs.push(dialog.type());
      dialog[answer]().catch(() => {});
    });
    return dialogs;
  }

  test("a refused tab whose text another editor saves reloads without a question", async ({
    page,
    browser,
  }) => {
    await withRefusableCoEditor({page, browser}, async ({saver, other, document}) => {
      await typeAtEnd(other.page, other.editor, " and more");
      await expectDocText(saver.editor, "Alpha and more");
      // Dirty by its own account, and nothing in it is at risk.
      await expect(other.form).toHaveAttribute("data-synced", "true");
      await expect(other.form).toHaveAttribute("data-dirty", "true");

      // A person who leaves by themselves is still asked.
      const dialogs = answerDialogs(other.page, "accept");
      await other.page.locator("a[data-phx-link][href='/editor']").first().click();
      const asked = confirmDialog(other.page);
      await expect(asked).toContainText("Leave without saving?");
      await asked.getByRole("button", {name: "Keep editing"}).click();
      await expect(asked).toHaveCount(0);
      expect(new URL(other.page.url()).pathname).toBe(document);

      await other.cut();
      await expect(other.page).toHaveURL(REFUSED_PAGE, {timeout: 20_000});
      expect(dialogs).toEqual([]);
      await expectDocText(saver.editor, "Alpha and more");
    });
  });

  test("a refused tab saves a title only it has, with the room's text beside it", async ({
    page,
    browser,
  }) => {
    await withRefusableCoEditor({page, browser}, async ({saver, other, document}) => {
      // Text the refused tab never typed, so its form never pushed it. Saved
      // and taken in there first: a save it had not seen is a conflict instead
      // (collab_persister_test.exs).
      const seen = await other.host.getAttribute("data-record-version");
      await typeAtEnd(saver.page, saver.editor, " from the room");
      await expect(other.host).not.toHaveAttribute("data-record-version", seen);
      await expectDocText(other.editor, "Alpha from the room");
      await other.title.fill("Only in the refused tab");
      await expect(other.form).toHaveAttribute("data-dirty", "true");
      await expect(other.form).toHaveAttribute("data-synced", "false");

      const dialogs = answerDialogs(other.page, "accept");
      await other.cut();

      await expect(other.page).toHaveURL(REFUSED_PAGE, {timeout: 20_000});
      // Saved by then, so there was nothing to ask about.
      expect(dialogs).toEqual([]);
      await saver.page.goto(document);
      await expect(saver.title).toHaveValue("Only in the refused tab");
      await expectDocText(saver.editor, "Alpha from the room");
    });
  });
});
