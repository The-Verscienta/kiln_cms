// @ts-check
//
// Where a form sends a visitor after a submission (#2264), on Kiln's real
// pages, as a visitor with JavaScript off.
//
// ConnCase tests cover the responses. Only a browser shows what it does with
// them, and the engines differ:
//
//   * Chromium applies the pages' `form-action 'self'` to where a form's
//     answer redirects, so a cross-origin 303 is blocked there. The page for
//     another site is a 200 with a `Refresh` header instead, and every engine
//     must follow it with no CSP violation.
//   * Back to the answer to a POST may send that POST again. The new pages must
//     never do that more often than today's success page does, which the last
//     two tests compare. One thing is worse than today's page, and accepted:
//     after the on-site Continue link, the first Back may lead to the other
//     site once more. Nothing beyond that is. These tests compare pages in one
//     browser and are NOT a promise that a form can't be sent twice. Playwright
//     may also skip a confirmation that Safari shows, so WebKit's numbers may
//     not be Safari's.
//
// What counts as "sent" is what Kiln stored: the entries in the form's CSV
// export, read as the admin.
const http = require("http");
const {
  test,
  expect,
  signInAsAdmin,
  waitForLiveConnected,
  holdsAcross,
} = require("./fixtures");
const config = require("../playwright.config");

const KILN = config.use.baseURL;
const SECRET = "secret-answer";

// ── another site ─────────────────────────────────────────────────────────────

// A second origin: 127.0.0.1 on its own port, where Kiln is on localhost. It
// serves the page a redirect leads to, and pages that frame a form. It records
// what it was asked for. `stay(1)` answers the next `/thanks` with a 204, on
// which a browser stays where it is. That keeps the thank-you page up, so its
// link can be used. (Leaving the request unanswered would too, but Playwright
// won't touch a page whose navigation is pending.)
async function startOtherSite() {
  const seen = [];
  const parents = [];
  let staying = 0;

  const server = http.createServer((req, res) => {
    const url = new URL(req.url, "http://127.0.0.1");
    const html = (body) => {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8" });
      res.end(`<!doctype html><html lang="en"><title>Other site</title>${body}</html>`);
    };

    if (url.pathname === "/thanks") {
      seen.push({ method: req.method, url: req.url, referer: req.headers.referer || null });
      if (staying > 0) {
        staying -= 1;
        res.writeHead(204);
        return res.end();
      }
      return html("<h1>Other site</h1>");
    }

    // Only pages the tests made, found by number: nothing in the request goes
    // into the HTML.
    const parent = parents.find((page) => page.path === url.pathname);
    if (parent) return html(parent.body);

    res.writeHead(404);
    res.end();
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", () => resolve(undefined)));
  // @ts-ignore
  const origin = `http://127.0.0.1:${server.address().port}`;

  return {
    origin,
    seen,
    // Make a page that frames the form with this slug, and return its address.
    frame: (slug, sandbox = "") => {
      const path = `/parent/${parents.length + 1}`;
      parents.push({
        path,
        body:
          `<h1>Parent</h1><a id="leave" href="/thanks">Leave</a>` +
          `<iframe title="Form" width="600" height="500" ${sandbox} src="${KILN}/forms/${slug}/embed"></iframe>`,
      });
      return origin + path;
    },
    stay: (count) => {
      staying = count;
    },
    reset: () => {
      seen.length = 0;
      staying = 0;
    },
    close: () => {
      server.closeAllConnections();
      return new Promise((resolve) => server.close(() => resolve(undefined)));
    },
  };
}

// ── the admin's side ─────────────────────────────────────────────────────────

// Save the site's list of redirect sites. Returns what it was before.
async function saveRedirectSites(page, text) {
  await page.goto("/editor/forms/settings");
  const box = page.locator("#redirect-origins");
  const before = await box.inputValue();
  await box.fill(text);
  await page.locator('#form-redirects-form button[type="submit"]').click();
  await expect(page.locator("#flash-info")).toContainText("Redirect sites saved.");
  return before;
}

// Open a builder tab, fill it in, save it, and wait for this save's own
// "Saved.". An older message is dismissed AFTER typing, so its "Saved." can't
// pass for this one. Dismissing it patches the page, which must keep what was
// typed (#3552).
async function saveTab(page, tab, fill) {
  const flash = page.locator("#flash-info");
  await page.locator(`#form-builder-tab-${tab}`).click();
  await expect(page.locator(`#form-builder-tab-${tab}`)).toHaveAttribute("aria-selected", "true");
  await fill();
  if (await flash.isVisible()) {
    await flash.click();
    await expect(flash).toBeHidden();
  }
  await page.locator('form[phx-submit="save_form"] button[type="submit"]').click();
  await expect(flash).toContainText("Saved.");
}

// A form with one text field. `redirect` and `embed` are optional.
async function newForm(page, { redirect, embed } = {}) {
  await page.goto("/editor/forms");
  const slug = `e2e-redirect-${Date.now()}-${Math.floor(Math.random() * 1e6)}`;
  await page.fill("#form-name", "E2E redirect");
  await page.fill('input[name="form[slug]"]', slug);
  await page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
  await expect(page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
  await waitForLiveConnected(page);
  const id = new URL(page.url()).pathname.split("/").pop();

  await page.locator('button[phx-click="add_field"][phx-value-type="string"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("string");

  await saveTab(page, "confirmations", async () => {
    await page.fill("#cf-success", "Merci!");
    if (redirect) await page.fill("#cf-redirect", redirect);
  });
  await expect(page.locator("#cf-redirect")).toHaveValue(redirect || "");

  if (embed) {
    await saveTab(page, "embed", async () => {
      await page.locator('input[name="form[embed_mode]"][value="list"]').check();
      await page.fill("#cf-embed-origins", embed);
    });
  }

  // How many entries Kiln has stored. Every answer here is one line.
  const entries = async () => {
    const response = await page.request.get(`/editor/forms/${id}/entries/export.csv`);
    expect(response.status()).toBe(200);
    expect(response.headers()["content-type"]).toContain("csv");
    return (await response.text()).split(SECRET).length - 1;
  };

  return { slug, entries };
}

// ── the visitor's side ───────────────────────────────────────────────────────

// A signed-out visitor with JavaScript off, and any CSP message they cause.
async function newVisitor(browser) {
  const context = await browser.newContext({ javaScriptEnabled: false, baseURL: KILN });
  const visitor = await context.newPage();
  const violations = [];
  visitor.on("console", (message) => {
    if (/content.security.policy|form-action|refused to/i.test(message.text())) {
      violations.push(message.text());
    }
  });
  return { context, visitor, violations };
}

// Fill in the form in `root` (a page or a frame) and send it with the keyboard.
async function send(root) {
  await root.locator('input[name="string"]').fill(SECRET);
  const button = root.locator("form.kiln-form button[type=submit]");
  await button.focus();
  await button.press("Enter", { noWaitAfter: true });
}

async function follow(link) {
  await link.focus();
  await link.press("Enter", { noWaitAfter: true });
}

// Go back, and then wait until nothing has changed for a while. What happens
// is what's being measured, so there's nothing to wait *for*: some engines stay
// where Back lands, some send the form again, and a page with a `Refresh`
// header can move on again. An error page from Back is a result too.
async function back(visitor, entries) {
  const error = await visitor.goBack({ timeout: 8_000 }).then(
    () => null,
    (e) => String(e.message).split("\n")[0],
  );

  let last = "";
  for (let same = 0; same < 6; ) {
    const now = JSON.stringify([visitor.url(), await entries()]);
    same = now === last ? same + 1 : 0;
    last = now;
    await visitor.waitForTimeout(250);
  }

  return { url: visitor.url(), error, entries: await entries() };
}

// What a page or a frame shows. The form and its thank-you page share a URL, so
// the URL alone can't tell them apart. An error page shows neither.
async function shows(root) {
  if (await root.locator("form.kiln-form").isVisible()) return "form";
  if (await root.getByText("Merci!").isVisible()) return "thanks";
  return "neither";
}

// Press Back `times` times, from a visit with one entry stored. Each result
// also has what `root` shows after that press, and the entries that press added.
async function pressBack({ times, visitor, root, form, report }) {
  const results = [];
  let before = 1;
  for (let press = 1; press <= times; press++) {
    const result = await back(visitor, form.entries);
    const full = { ...result, shown: await shows(root), added: result.entries - before };
    before = result.entries;
    report(`Back ${press}`, full);
    results.push(full);
  }
  return results;
}

// Press by press: no more entries than today's page added, and no error unless
// today's page has one at the same press. Totals alone would miss a page that
// sends the form on a later press than today's does.
function expectNoWorse(now, today) {
  now.forEach((result, index) => {
    const press = `Back ${index + 1}`;
    expect.soft(result.added, `entries added by ${press}`).toBeLessThanOrEqual(today[index].added);
    expect.soft(result.entries, `entries after ${press}`).toBeLessThanOrEqual(today[index].entries);
    if (!today[index].error) expect.soft(result.error, `error from ${press}`).toBeNull();
  });
}

// Keep a measurement with the test's results, and print it.
function record(testInfo, browser, label, result) {
  const where = result.url.replace(/127\.0\.0\.1:\d+/, "OTHER").replace(KILN, "KILN");
  const text =
    `${browser.browserType().name()} ${browser.version()} | ${label} | ` +
    `entries=${result.entries} | back=${where.replace(/e2e-redirect-[\d-]+/, "FORM")}` +
    (result.shown ? ` | shows=${result.shown}` : "") +
    (result.error ? ` | error=${result.error}` : "");
  testInfo.annotations.push({ type: "back", description: text });
  console.log(`[back] ${text}`);
}

// ── tests ────────────────────────────────────────────────────────────────────

test.describe("form redirects (#2264)", () => {
  /** @type {Awaited<ReturnType<typeof startOtherSite>>} */
  let other;

  test.beforeAll(async () => {
    other = await startOtherSite();
  });

  test.afterAll(async () => {
    await other.close();
  });

  // Each test signs in and lists the other site, whose port is new each run,
  // and puts the site's list back.
  let previous = "";

  test.beforeEach(async ({ page }) => {
    test.setTimeout(120_000);
    other.reset();
    await signInAsAdmin(page);
    previous = await saveRedirectSites(page, other.origin);
  });

  test.afterEach(async ({ page }) => {
    await saveRedirectSites(page, previous);
  });

  // Dismissing a message patches the page. Before #3552 that put unfocused
  // inputs back to their stored values, and the next save stored those.
  test("values typed after a save survive dismissing its message, and are saved", async ({
    page,
  }) => {
    await newForm(page);
    const flash = page.locator("#flash-info");
    await expect(flash).toContainText("Saved.");

    await page.fill("#cf-success", "Thanks again");
    await page.fill("#cf-redirect", "/typed");
    await flash.click();
    await expect(flash).toBeHidden();
    await expect(page.locator("#cf-success")).toHaveValue("Thanks again");
    await expect(page.locator("#cf-redirect")).toHaveValue("/typed");

    await page.locator('#form-confirmations button[type="submit"]').click();
    await expect(flash).toContainText("Saved.");

    await page.reload();
    await waitForLiveConnected(page);
    await page.locator("#form-builder-tab-confirmations").click();
    await expect(page.locator("#cf-success")).toHaveValue("Thanks again");
    await expect(page.locator("#cf-redirect")).toHaveValue("/typed");
  });

  test("a path: goes there by itself, and Back returns to the form", async ({
    page,
    browser,
  }, testInfo) => {
    const form = await newForm(page, { redirect: "/blog?from=form" });
    const { context, visitor, violations } = await newVisitor(browser);

    await visitor.goto(`/forms/${form.slug}`);
    await send(visitor);
    await expect(visitor).toHaveURL(`${KILN}/blog?from=form`);
    expect(await form.entries()).toBe(1);

    const result = await back(visitor, form.entries);
    record(testInfo, browser, "on-site, path, 303", result);
    expect(result).toEqual({ url: `${KILN}/forms/${form.slug}`, error: null, entries: 1 });
    await expect(visitor.locator("form.kiln-form")).toBeVisible();
    expect(violations).toEqual([]);
    await context.close();
  });

  test("another site: goes there by itself, and Back returns to the form", async ({
    page,
    browser,
  }, testInfo) => {
    const form = await newForm(page, { redirect: `${other.origin}/thanks?a=1&b=2` });
    const { context, visitor, violations } = await newVisitor(browser);

    await visitor.goto(`/forms/${form.slug}`);
    const answer = visitor.waitForResponse((r) => r.request().method() === "POST");
    await send(visitor);

    const headers = await (await answer).allHeaders();
    expect((await answer).status()).toBe(200);
    expect(headers["content-security-policy"]).toContain("form-action 'self'");
    expect(headers["cache-control"]).toContain("private");
    expect(headers["cache-control"]).not.toContain("no-store");

    await expect(visitor).toHaveURL(`${other.origin}/thanks?a=1&b=2`);
    await expect(visitor.getByRole("heading", { name: "Other site" })).toBeVisible();
    expect(other.seen).toEqual([{ method: "GET", url: "/thanks?a=1&b=2", referer: null }]);
    expect(await form.entries()).toBe(1);

    const result = await back(visitor, form.entries);
    record(testInfo, browser, "on-site, other site, automatic", result);
    expect(result).toEqual({ url: `${KILN}/forms/${form.slug}`, error: null, entries: 1 });
    await expect(visitor.locator("form.kiln-form")).toBeVisible();
    expect(violations).toEqual([]);
    await context.close();
  });

  test("an embed: never moves by itself, and its link leaves the frame", async ({
    page,
    browser,
  }) => {
    const form = await newForm(page, {
      redirect: `${other.origin}/thanks`,
      embed: other.origin,
    });
    const { context, visitor, violations } = await newVisitor(browser);
    const parent = other.frame(form.slug);

    await visitor.goto(parent);
    const frame = visitor.frameLocator("iframe");
    await send(frame);

    const link = frame.getByRole("link", { name: "Continue" });
    await expect(frame.getByText("Merci!")).toBeVisible();
    await expect(link).toHaveAttribute("target", "_top");
    await expect(frame.locator("[data-role=redirect-address]")).toHaveText(
      `${other.origin}/thanks`,
    );
    await holdsAcross(
      visitor,
      async () => [visitor.url(), other.seen.length, await link.isVisible()],
      [parent, 0, true],
      { windowMs: 2_000 },
    );

    await follow(link);
    await expect(visitor).toHaveURL(`${other.origin}/thanks`);
    expect(other.seen).toEqual([{ method: "GET", url: "/thanks", referer: null }]);
    expect(await form.entries()).toBe(1);
    expect(violations).toEqual([]);
    await context.close();
  });

  test("an embed in a sandboxed frame: the link is blocked, and the address is shown", async ({
    page,
    browser,
  }) => {
    const form = await newForm(page, {
      redirect: `${other.origin}/thanks`,
      embed: other.origin,
    });
    const { context, visitor } = await newVisitor(browser);
    // May send forms, but not move its parent.
    const parent = other.frame(form.slug, 'sandbox="allow-forms allow-same-origin"');

    await visitor.goto(parent);
    const frame = visitor.frameLocator("iframe");
    await send(frame);

    const address = frame.locator("[data-role=redirect-address]");
    await expect(address).toHaveText(`${other.origin}/thanks`);
    await follow(frame.getByRole("link", { name: "Continue" }));
    await holdsAcross(
      visitor,
      async () => [visitor.url(), other.seen.length, await address.isVisible()],
      [parent, 0, true],
      { windowMs: 2_000 },
    );

    expect(await form.entries()).toBe(1);
    await context.close();
  });

  // ── Back after a link, next to today's page ────────────────────────────────

  // The thank-you page's `Refresh` runs again when Back returns to it, so the
  // first Back may end on the other site. That one trip is accepted (#2264).
  // The second Back must show the form itself, and no press may store more
  // entries than today's page does. Back is pressed three times, because one
  // press can't show a page that sends the visitor on every time.
  test("on-site: Back after the Continue link leads away at most once, then to the form", async ({
    page,
    browser,
  }, testInfo) => {
    const presses = (label, visitor, form) =>
      pressBack({
        times: 3,
        visitor,
        root: visitor,
        form,
        report: (press, result) => record(testInfo, browser, `${label}, ${press}`, result),
      });

    // Today's page, for a form with no redirect, left for the other site.
    const plain = await newForm(page);
    const first = await newVisitor(browser);
    await first.visitor.goto(`/forms/${plain.slug}`);
    await send(first.visitor);
    await expect(first.visitor.getByText("Merci!")).toBeVisible();
    await first.visitor.goto(`${other.origin}/thanks`);
    expect(await plain.entries()).toBe(1);
    const today = await presses("on-site, today's page", first.visitor, plain);
    await first.context.close();

    // The new page, kept up so its link can be used.
    const form = await newForm(page, { redirect: `${other.origin}/thanks` });
    const { context, visitor } = await newVisitor(browser);
    await visitor.goto(`/forms/${form.slug}`);
    other.reset();
    other.stay(1);
    await send(visitor);
    await expect.poll(() => other.seen.length).toBe(1);
    const link = visitor.getByRole("link", { name: "Continue" });
    await expect(link).toBeVisible();
    await expect(visitor.locator("[data-role=redirect-address]")).toHaveText(
      `${other.origin}/thanks`,
    );

    await follow(link);
    await expect(visitor.getByRole("heading", { name: "Other site" })).toBeVisible();
    expect(other.seen.map((hit) => hit.referer)).toEqual([null, null]);
    expect(await form.entries()).toBe(1);

    const now = await presses("on-site, Continue link", visitor, form);
    await context.close();

    // Today's page never leads away, so any trip below is the new page's.
    const away = (result) => result.url.startsWith(other.origin);
    expect(today.filter(away)).toEqual([]);

    expectNoWorse(now, today);

    // The first Back: the accepted trip, or this form or its thank-you page.
    // Not an error page, a blank one or anywhere else.
    const formUrl = `${KILN}/forms/${form.slug}`;
    if (away(now[0])) {
      expect.soft(now[0].url, "where the first Back leads").toBe(`${other.origin}/thanks`);
    } else {
      expect.soft(now[0].url, "where the first Back leads").toBe(formUrl);
      expect.soft(["form", "thanks"], "what the first Back shows").toContain(now[0].shown);
    }
    expect.soft(now[1].url, "where the second Back leads").toBe(formUrl);
    expect.soft(now[1].shown, "what the second Back shows").toBe("form");
    expect.soft(now.slice(1).filter(away), "trips away after the first Back").toEqual([]);
  });

  test("an embed: Back after the Continue link is no worse than today's page", async ({
    page,
    browser,
  }, testInfo) => {
    const measure = async (label, redirect, leave) => {
      const form = await newForm(page, { redirect, embed: other.origin });
      const { context, visitor } = await newVisitor(browser);
      const parent = other.frame(form.slug);
      await visitor.goto(parent);
      const frame = visitor.frameLocator("iframe");
      await send(frame);
      await expect(frame.getByText("Merci!")).toBeVisible();
      await follow(leave(visitor, frame));
      await expect(visitor).toHaveURL(`${other.origin}/thanks`);
      expect(await form.entries()).toBe(1);
      const results = await pressBack({
        times: 2,
        visitor,
        root: frame,
        form,
        report: (press, result) => record(testInfo, browser, `${label}, ${press}`, result),
      });
      await context.close();
      // Each form has its own parent page, so compare which page it is, not
      // its address.
      return results.map((r) => ({ ...r, place: r.url === parent ? "parent" : r.url }));
    };

    // Today's embed has no link, so someone leaves it by one on the page
    // around it.
    const today = await measure("embed, today's page, the parent's link", undefined, (visitor) =>
      visitor.locator("#leave"),
    );
    const now = await measure(
      "embed, other site, Continue link",
      `${other.origin}/thanks`,
      (_visitor, frame) => frame.getByRole("link", { name: "Continue" }),
    );

    expectNoWorse(now, today);
    // Every press ends where today's does, with the same thing in the frame.
    const seen = (results) => results.map(({ place, shown }) => ({ place, shown }));
    expect.soft(today[0].place, "where today's first Back leads").toBe("parent");
    expect.soft(seen(now)).toEqual(seen(today));
  });
});
