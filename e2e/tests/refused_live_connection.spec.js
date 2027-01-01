// @ts-check
// A page the admin allowlist admits while its live connection is refused (#4093):
// a network with IPv4 and IPv6 can use a different address for each. The page
// settles on one that says so, and unsaved text keeps it where it is instead.
//
// The refusals are the server's own: a proxy in front of it names a listed address
// for pages and another for WebSocket handshakes, and `/dev/e2e-allowlist`
// (KilnCMSWeb.Plugs.E2EAllowlist) puts a list and that proxy in force. Both are
// for the whole server, so the teardown puts them back whatever happened, from
// outside the proxy and without the page, which may be anywhere by then.
const {
  test: base,
  expect,
  ADMIN,
  signInAsAdmin,
  newDraftPage,
  addBlock,
  save,
  deleteContentById,
  waitForLiveConnected,
  acceptConfirm,
} = require("./fixtures");
const { startSplitProxy } = require("./split_proxy");

const LISTED = "203.0.113.9";
const UNLISTED = "198.51.100.9";
const REFUSED_PAGE = "/editor/connection-refused";
const REFUSED_TITLE = "The console can't connect from this network";
const TITLE = 'input[name="form[title]"]';
const SLUG = 'input[name="form[slug]"]';
const RICH = '[phx-hook="RichText"] .ProseMirror';

const pathOf = page => new URL(page.url()).pathname;
const notice = page => page.locator("#refused-notice");

// `site`: the proxy, and the signed-in admin's calls around it. They have cookies of
// their own, since a test may clear the page's.
const test = base.extend({
  site: async ({ page, playwright, baseURL }, use) => {
    await signInAsAdmin(page);
    const token = await page.locator('meta[name="csrf-token"]').getAttribute("content");
    const admin = await playwright.request.newContext({ storageState: await page.context().storageState() });
    const post = async (path, data) => {
      const answer = await admin.post(baseURL + path, { headers: { "x-csrf-token": token }, data });
      expect(answer.status(), await answer.text()).toBe(200);
      return (await answer.json()).was;
    };
    const proxy = await startSplitProxy(baseURL, { pageIp: LISTED, socketIp: LISTED });
    const drafts = [];
    // Run from the last to the first, and none of them keeps another from running.
    const undo = [() => proxy.close()];
    // From here on the console is only reached through the proxy.
    const enforce = async () => {
      await page.goto("about:blank");
      const was = await post("/dev/e2e-allowlist", {
        cidrs: ["203.0.113.0/24"],
        trusted_proxies: ["127.0.0.1/32"],
        address: LISTED,
      });
      undo.push(() => post("/dev/e2e-allowlist", { ...was, address: LISTED }));
    };
    try {
      await use({ proxy, post, enforce, drafts, undo });
    } finally {
      const failed = [];
      const step = run => run().catch(error => failed.push(error));
      page.removeAllListeners("dialog");
      page.on("dialog", dialog => dialog.accept().catch(() => {}));
      await step(() => page.unrouteAll({ behavior: "ignoreErrors" }));
      await step(() => page.goto("about:blank"));
      for (const run of undo.reverse()) await step(run);
      for (const id of drafts) await step(() => deleteContentById(page, "page", id));
      await admin.dispose();
      expect(failed).toEqual([]);
    }
  },
});

// The paths the page was loaded at from now on, and the questions it asked.
function watch(page) {
  const seen = { loads: [], questions: 0 };
  page.on("request", request => {
    if (request.isNavigationRequest() && request.frame() === page.mainFrame())
      seen.loads.push(new URL(request.url()).pathname);
  });
  page.on("dialog", dialog => {
    seen.questions += 1;
    dialog.dismiss().catch(() => {});
  });
  return seen;
}

// Phoenix would otherwise go over to long polling, whose requests come from the
// page's address and are let in.
const withoutFallback = page =>
  page.evaluate(() => (/** @type {any} */ (window).liveSocket.socket.longPollFallbackMs = null));

// A saved draft, opened through the proxy.
async function openDraft(page, { proxy, drafts, enforce }, { block } = /** @type {{block?: string}} */ ({})) {
  drafts.push(await newDraftPage(page));
  if (block) await addBlock(page, block);
  await page.fill(TITLE, "Before");
  await save(page);
  const path = pathOf(page);
  await enforce();
  return { path, open: () => page.goto(proxy.url + path) };
}

// A load that does not wait for its live connection.
const load = (page, url) => page.evaluate(to => void (window.location.href = to), url);

test("a refused live connection settles once on a page that says why", async ({ page, site }) => {
  const { path } = await openDraft(page, site);
  site.proxy.socketIp = UNLISTED;
  const seen = watch(page);
  await load(page, site.proxy.url + path);

  await expect(page).toHaveURL(site.proxy.url + REFUSED_PAGE);
  await expect(page.getByRole("heading", { name: REFUSED_TITLE })).toBeVisible();
  await expect(page.locator("body")).not.toContainText(LISTED);
  await expect(page.locator("body")).not.toContainText(UNLISTED);

  // It stays there, and asks nothing.
  const sockets = site.proxy.sockets;
  await page.waitForTimeout(2500);
  expect(seen).toEqual({ loads: [path, REFUSED_PAGE], questions: 0 });
  expect(sockets).toBe(1);
  expect(site.proxy.sockets).toBe(1);
  expect(site.proxy.longPolls).toBe(0);

  // "Try again" opens the console once the connection is let in.
  site.proxy.socketIp = LISTED;
  await page.getByRole("link", { name: "Try again" }).click();
  await expect(page).toHaveURL(site.proxy.url + "/editor");
  await waitForLiveConnected(page);
});

test("an unsaved title holds the page, and is saved once the connection is let in", async ({ page, site }) => {
  const { path, open } = await openDraft(page, site);
  await open();
  await withoutFallback(page);
  const seen = watch(page);

  site.proxy.cut();
  await page.fill(TITLE, "Typed on the wrong network");
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();

  await expect(notice(page)).toBeVisible();
  await expect(notice(page)).toContainText(REFUSED_TITLE);
  await expect(page.locator("#client-error")).toBeHidden();
  await expect(page.locator("#server-error")).toBeHidden();

  // Leaving is the browser's question; whoever stays is not asked again, and the
  // page goes on trying.
  await notice(page).getByRole("button", { name: "Leave this page" }).click();
  await expect.poll(() => seen.questions).toBe(1);
  const sockets = site.proxy.sockets;
  await expect.poll(() => site.proxy.sockets, { timeout: 15_000 }).toBeGreaterThan(sockets + 1);
  expect(seen.questions).toBe(1);
  expect(pathOf(page)).toBe(path);
  await expect(page.locator(TITLE)).toHaveValue("Typed on the wrong network");

  site.proxy.socketIp = LISTED;
  await waitForLiveConnected(page);
  await expect(notice(page)).toBeHidden();
  await expect(page.locator(TITLE)).toHaveValue("Typed on the wrong network");
  await save(page);
  expect(seen.loads.filter(at => at !== REFUSED_PAGE)).toEqual([]);
  expect(site.proxy.longPolls).toBe(0);
  await page.reload();
  await expect(page.locator(TITLE)).toHaveValue("Typed on the wrong network");
});

test("what was typed before a refused first connection comes through when it is let in", async ({ page, site }) => {
  const { path } = await openDraft(page, site);
  site.proxy.socketIp = UNLISTED;
  await page.addInitScript(() => {
    // Before the page's own scripts run: no long polling here either.
    const once = setInterval(() => {
      const live = /** @type {any} */ (window).liveSocket;
      if (live) (live.socket.longPollFallbackMs = null), clearInterval(once);
    }, 1);
  });
  site.proxy.cut();
  await load(page, site.proxy.url + path);
  await page.waitForURL(site.proxy.url + path);
  await page.fill(TITLE, "Typed early");
  // Not the field LiveView leaves alone for having the focus.
  await page.locator(TITLE).blur();
  site.proxy.restore();

  await expect(notice(page)).toBeVisible();
  await page.fill(TITLE, "Typed early, and more");
  await page.locator(TITLE).blur();
  site.proxy.socketIp = LISTED;
  await waitForLiveConnected(page);
  await expect(page.locator(TITLE)).toHaveValue("Typed early, and more");
  await save(page);
  await page.reload();
  await expect(page.locator(TITLE)).toHaveValue("Typed early, and more");
});

test("a form that sends nothing until it is submitted holds the page too", async ({ page, site }) => {
  await site.enforce();
  await page.goto(site.proxy.url + "/editor/security-txt");
  const contacts = page.locator("#security-txt-form textarea").first();
  await expect(contacts).toBeVisible();
  await withoutFallback(page);
  const seen = watch(page);

  await contacts.fill("Typed, not submitted");
  await contacts.blur();
  site.proxy.cut();
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();
  await expect(notice(page)).toBeVisible();

  site.proxy.socketIp = LISTED;
  await waitForLiveConnected(page);
  await expect(notice(page)).toBeHidden();
  await expect(contacts).toHaveValue("Typed, not submitted");
  await expect(page.locator("#flash-error")).toHaveCount(0);
  expect(seen).toEqual({ loads: [], questions: 0 });
});

test("a form that was submitted and saved does not hold the page", async ({ page, site }) => {
  await site.enforce();
  await page.goto(site.proxy.url + "/editor/security-txt");
  // Last, when the page can be reached without the proxy.
  site.undo.unshift(async () => {
    await page.goto("/editor/security-txt");
    const remove = page.getByRole("button", { name: "Remove security.txt" });
    if (await remove.count()) {
      await remove.click();
      await acceptConfirm(page);
    }
    await expect(remove).toHaveCount(0);
  });
  await page.getByLabel("Preferred languages").fill("en");
  await page.locator("#security-txt-form").getByRole("button", { name: "Save" }).click();
  await expect(page.locator("#flash-info")).toContainText("saved");
  await withoutFallback(page);
  const seen = watch(page);

  site.proxy.cut();
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();
  await expect(page).toHaveURL(site.proxy.url + REFUSED_PAGE);
  expect(seen).toEqual({ loads: [REFUSED_PAGE], questions: 0 });
});

// It is written at once, so it is not sent late, over a move somebody else made. The
// field in use keeps its value through LiveView's patches.
test("another parent chosen with nobody to take it goes back to what is saved", async ({ page, site }) => {
  const parent = await newDraftPage(page);
  site.drafts.push(parent);
  const { open } = await openDraft(page, site);
  await open();
  await waitForLiveConnected(page);
  await page.locator('#inspector-tabs button[phx-value-tab="settings"]').click();
  const select = page.locator("#parent-select");
  await expect(select).toBeVisible();
  await withoutFallback(page);

  site.proxy.cut();
  await select.focus();
  await select.selectOption(parent);
  await expect(select).toBeFocused();
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();
  await expect(notice(page)).toBeVisible();
  await expect(select).toHaveValue(parent);

  site.proxy.socketIp = LISTED;
  await waitForLiveConnected(page);
  await expect(notice(page)).toBeHidden();
  await expect(page.locator("#flash-error")).toContainText("some could not be restored");
  await expect(select).toHaveValue("");
  await page.reload();
  await waitForLiveConnected(page);
  await expect(select).toHaveValue("");
});

// The page that comes back is a new one, without what a click had opened.
test("what was typed into a form that does not come back is said to be lost", async ({ page, site }) => {
  await site.enforce();
  await page.goto(site.proxy.url + "/editor/team");
  const name = `Reviewer ${Date.now()}`;
  const add = page.locator("form", { has: page.getByRole("button", { name: "Add role" }) });
  await add.getByLabel("Name", { exact: true }).fill(name);
  await add.getByRole("button", { name: "Add role" }).click();
  const edit = page.getByRole("button", { name: `Edit role ${name}` });
  await expect(edit).toBeVisible();
  site.undo.unshift(async () => {
    await page.goto("/editor/team");
    await page.getByRole("button", { name: `Delete role ${name}` }).click();
    await acceptConfirm(page);
    await expect(page.getByRole("button", { name: `Delete role ${name}` })).toHaveCount(0);
  });
  // The form to add one, which does come back, has inputs of the same names.
  await edit.click();
  const form = page.locator('form[id^="edit-role-"]');
  await form.getByLabel("Description", { exact: true }).fill("Typed, not saved");
  await withoutFallback(page);

  site.proxy.cut();
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();
  await expect(notice(page)).toBeVisible();

  site.proxy.socketIp = LISTED;
  await waitForLiveConnected(page);
  await expect(notice(page)).toBeHidden();
  await expect(form).toHaveCount(0);
  await expect(page.locator("#flash-error")).toContainText("some could not be restored");
});

test("text the collaboration room has not confirmed holds the page too", async ({ page, site }) => {
  // The wait before a try can be half a minute by the time it is let in.
  test.setTimeout(90_000);
  const collabWas = await site.post("/dev/e2e-collab", { enabled: true });
  site.undo.push(() => site.post("/dev/e2e-collab", { enabled: collabWas }));
  const { path, open } = await openDraft(page, site, { block: "rich_text" });
  await open();
  const editor = page.locator(RICH).first();
  await expect(editor).toHaveAttribute("contenteditable", "true");
  await withoutFallback(page);
  const seen = watch(page);

  await editor.click();
  site.proxy.cut();
  await page.keyboard.type("Only in this tab");
  site.proxy.socketIp = UNLISTED;
  site.proxy.restore();

  await expect(notice(page)).toBeVisible();
  // Longer than the refused collaboration connection waits for a save.
  await page.waitForTimeout(11_000);
  expect(pathOf(page)).toBe(path);
  expect(seen).toEqual({ loads: [], questions: 0 });
  await expect(editor).toContainText("Only in this tab");

  // The room refused the page as well, so once the text is saved, which the autosave
  // sees to, it loads itself again to join it (#3941). Nothing is pressed here: that
  // load can come at any moment after a save, over whatever the test does next.
  const loaded = page.waitForEvent("load", { timeout: 60_000 });
  site.proxy.socketIp = LISTED;
  await expect(notice(page)).toBeHidden({ timeout: 35_000 });
  await loaded;
  expect(seen).toEqual({ loads: [path], questions: 0 });
  await waitForLiveConnected(page);
  // From another load, without the room.
  await site.post("/dev/e2e-collab", { enabled: false });
  await page.goto(site.proxy.url + path);
  await expect(page.locator(RICH).first()).toContainText("Only in this tab");
});

test("the sign-in page settles, filled in or not", async ({ page, site }) => {
  await site.enforce();
  await page.context().clearCookies();
  await page.addInitScript(() => {
    const once = setInterval(() => {
      const live = /** @type {any} */ (window).liveSocket;
      if (live) (live.socket.longPollFallbackMs = null), clearInterval(once);
    }, 1);
  });
  const seen = watch(page);
  site.proxy.socketIp = UNLISTED;
  site.proxy.cut();
  await load(page, site.proxy.url + "/sign-in");
  await page.waitForURL(site.proxy.url + "/sign-in");
  await page.fill('input[name="user[email]"]', ADMIN.email);
  await page.fill('input[name="user[password]"]', ADMIN.password);
  site.proxy.restore();

  await expect(page).toHaveURL(site.proxy.url + REFUSED_PAGE);
  await expect(page.getByRole("heading", { name: REFUSED_TITLE })).toBeVisible();
  await page.waitForTimeout(1500);
  expect(seen).toEqual({ loads: ["/sign-in", REFUSED_PAGE], questions: 0 });
});

// The server gives this answer when its socket can't see the client and the page
// is over five minutes old (`admin_allowlist_test.exs`), which is too long to
// wait here, so the test answers in its place.
test("a page whose stamp ran out is loaded again once, then settles", async ({ page, site }) => {
  const { path } = await openDraft(page, site);
  await page.routeWebSocket(/\/live\/websocket/, ws =>
    ws.onMessage(message => {
      const [joinRef, ref, topic, event] = JSON.parse(String(message));
      if (event !== "phx_join") return;
      const response = { redirect: { to: `${REFUSED_PAGE}?reason=stale` } };
      ws.send(JSON.stringify([joinRef, ref, topic, "phx_reply", { status: "error", response }]));
    }),
  );
  const seen = watch(page);
  await load(page, site.proxy.url + path);

  await expect(page).toHaveURL(`${site.proxy.url}${REFUSED_PAGE}?reason=stale`);
  await expect(page.getByRole("heading", { name: "Kiln can't check this connection right now" })).toBeVisible();
  await page.waitForTimeout(1500);
  expect(seen).toEqual({ loads: [path, path, REFUSED_PAGE], questions: 0 });
});
