// @ts-check
//
// The passkey step-up on the second-factor prompt, /sign-in/verify (#2247,
// #2829). The controller tests cover each route; these check what only a
// browser can: that `initPasskeyStepUp` (assets/js/passkeys.js) reveals the
// button on the code prompt, that a real WebAuthn ceremony through it signs
// the account in, that none of it trips the page's CSP, and that a pending
// sign-in that is already over sends the page back to /sign-in rather than
// leaving it stuck.
//
// The account is `PASSKEY_EDITOR`, seeded for the e2e database only
// (priv/repo/seeds.exs): the authenticator app and one passkey, so the prompt
// is the code prompt with the passkey beside it. Never the demo admin — the
// database is shared by every spec and kept between runs.
//
// The ceremony runs against a Chromium virtual authenticator (CDP's WebAuthn
// domain) loaded with the private half of the seeded passkey. Other engines
// have no such authenticator, so the ceremony tests skip there; the button
// test runs wherever WebAuthn exists.
//
// The account is created by `mix e2e.setup`. A local run that reuses a server
// started before this spec existed has no such account: restart that server
// (it reruns the seeds) or run `MIX_ENV=e2e mix e2e.reset`.
//
// No assertion here is about layout (widths, scroll): only text, roles, URLs
// and the server's answers, which render the same on every OS.
const { test, expect, PASSKEY_EDITOR } = require("./fixtures");

// TEST-ONLY key material. A P-256 key made for this spec, whose public half is
// the passkey `priv/repo/seeds.exs` registers in the e2e database and nowhere
// else. It is public in this repository, so it protects nothing and must never
// be registered on a real account.
const TEST_ONLY_CREDENTIAL_ID = "a2lsbi1lMmUtcGFzc2tleQ=="; // "kiln-e2e-passkey"
const TEST_ONLY_PRIVATE_KEY =
  "MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQg8cEZyGoJlho9bfWMEiQZg52HVdPHcM2Tf/uUwwQ3UHeh" +
  "RANCAARFFi5cnSUZ8PraH/qBp3JSRZ6jIJNxwAYGi5YiP20lvAOYwv3ty94iPOIgdyICaJVg+jmKAe+1+htxi1Q6GQzG";

const passkeyButton = (page) => page.getByRole("button", { name: "Use a passkey" });

// Every CSP violation the page reports, from the DOM event and the console.
function watchCsp(page) {
  const logged = [];
  page.on("console", (msg) => {
    if (/Content Security Policy/i.test(msg.text())) logged.push(msg.text());
  });
  return {
    install: () =>
      page.addInitScript(() => {
        document.addEventListener("securitypolicyviolation", (e) =>
          // @ts-ignore
          (window.__csp = (window.__csp || []).concat(e.effectiveDirective)),
        );
      }),
    assertNone: async () => {
      // @ts-ignore
      expect(await page.evaluate(() => window.__csp || [])).toEqual([]);
      expect(logged).toEqual([]);
    },
  };
}

// The server's answer to the next POST to `path`: its status and JSON body.
// Taken through a pass-through route rather than `waitForResponse`, because
// the script follows a `redirect_to` at once, and a page that has navigated
// away no longer has the body to read.
function captureAnswer(page, path) {
  return new Promise((resolve) => {
    page.route(`**${path}`, async (route) => {
      const response = await route.fetch();
      const body = await response.json().catch(() => null);
      await route.fulfill({ response });
      await page.unroute(`**${path}`);
      resolve({ status: response.status(), body });
    });
  });
}

// The first factor, which stops at the code prompt for this account.
async function reachPrompt(page) {
  await page.goto("/sign-in");
  await page.fill('input[name="user[email]"]', PASSKEY_EDITOR.email);
  await page.fill('input[name="user[password]"]', PASSKEY_EDITOR.password);
  await page.getByRole("button", { name: /sign in/i }).click();
  await expect(page).toHaveURL(/\/sign-in\/verify$/);
}

// A virtual authenticator on `page` holding the seeded passkey. The counter
// starts from the clock: the database outlives the run, and the server refuses
// an assertion whose counter does not pass the one it stored last time (a
// cloned credential), so a fixed start would pass once and then fail. Tenths of
// a second since 2026 rather than seconds, so a CI retry (a new worker, with
// none of this module's state) cannot land on the counter the failed attempt
// left behind, and still well inside the authenticator's 32-bit counter. Two
// authenticators in one run also start each past the last.
const COUNTER_EPOCH = Date.UTC(2026, 0, 1);
let lastSignCount = 0;

async function addSeededPasskey(page) {
  lastSignCount = Math.max(Math.floor((Date.now() - COUNTER_EPOCH) / 100), lastSignCount + 1);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("WebAuthn.enable");

  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: {
      protocol: "ctap2",
      transport: "internal",
      hasResidentKey: true,
      hasUserVerification: true,
      isUserVerified: true,
      automaticPresenceSimulation: true,
    },
  });

  await cdp.send("WebAuthn.addCredential", {
    authenticatorId,
    credential: {
      credentialId: TEST_ONLY_CREDENTIAL_ID,
      isResidentCredential: false,
      rpId: new URL(page.url()).hostname,
      privateKey: TEST_ONLY_PRIVATE_KEY,
      signCount: lastSignCount,
    },
  });
}

test.describe("passkey step-up on the code prompt (#2829)", () => {
  test("offers the passkey beside the code, with no CSP violation", async ({ page }) => {
    const csp = watchCsp(page);
    await csp.install();

    await reachPrompt(page);

    const hasWebAuthn = await page.evaluate(() => typeof window.PublicKeyCredential !== "undefined");
    test.skip(!hasWebAuthn, "this engine exposes no PublicKeyCredential");

    await expect(page.getByLabel("Authentication code", { exact: true })).toBeVisible();
    await expect(passkeyButton(page)).toBeVisible();
    await expect(page.getByText("You can also use a passkey.")).toBeVisible();
    // Only where no button could be shown.
    await expect(page.locator("#two-factor-passkey-unsupported")).toHaveCount(0);

    await csp.assertNone();
  });

  test("completes the sign-in with the passkey", async ({ page, browserName }) => {
    test.skip(browserName !== "chromium", "needs Chromium's virtual authenticator");

    const csp = watchCsp(page);
    await csp.install();

    await reachPrompt(page);
    await addSeededPasskey(page);

    const verified = captureAnswer(page, "/sign-in/verify/passkey");
    await passkeyButton(page).click();

    const { status, body } = await verified;
    expect(status).toBe(200);
    expect(body).toEqual({ redirect_to: expect.any(String) });

    await expect(page).toHaveURL("/editor/overview");
    await csp.assertNone();
  });

  // A refusal with text and no way onward (a spent budget's 429) is shown on
  // the page, not swallowed. The answer is stubbed: spending the real budget
  // would lock this account for fifteen minutes in a database every later run
  // shares, and the controller tests pin the server's 429 itself.
  test("a refusal's text is shown on the prompt", async ({ page }) => {
    await reachPrompt(page);

    const hasWebAuthn = await page.evaluate(() => typeof window.PublicKeyCredential !== "undefined");
    test.skip(!hasWebAuthn, "this engine exposes no PublicKeyCredential");

    const text = "Too many attempts. Wait a few minutes and try again.";
    await page.route("**/sign-in/verify/passkey/options", (route) =>
      route.fulfill({
        status: 429,
        contentType: "application/json",
        headers: { "retry-after": "900" },
        body: JSON.stringify({ error: text }),
      }),
    );

    await passkeyButton(page).click();

    await expect(page.locator("#two-factor-passkey [data-role=passkey-status]")).toHaveText(text);
    await expect(page).toHaveURL(/\/sign-in\/verify$/);
  });

  test("a prompt whose sign-in is already over goes back to /sign-in", async ({ page, browserName }) => {
    test.skip(browserName !== "chromium", "needs Chromium's virtual authenticator");

    // Two tabs of one browser, one pending sign-in. The second finishes it
    // with the passkey, so the first is now a prompt for a sign-in that is
    // over: its click must be answered with the start-over, and followed.
    await reachPrompt(page);
    const stale = page;

    const fresh = await page.context().newPage();
    await fresh.goto("/sign-in/verify");
    await addSeededPasskey(fresh);
    await passkeyButton(fresh).click();
    await expect(fresh).toHaveURL("/editor/overview");

    const startOver = captureAnswer(stale, "/sign-in/verify/passkey/options");
    await passkeyButton(stale).click();

    const { status, body } = await startOver;
    expect(status).toBe(401);
    expect(body).toMatchObject({ redirect_to: "/sign-in" });

    // Followed: the page leaves the prompt. Where it lands after /sign-in
    // (the sign-in form, or onward for a session that is now signed in) is
    // the sign-in page's business, not this one's.
    await expect(stale).not.toHaveURL(/\/sign-in\/verify/);
    await fresh.close();
  });
});
