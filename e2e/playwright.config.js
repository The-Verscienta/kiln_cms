// @ts-check
const { defineConfig } = require("@playwright/test");

// The Phoenix endpoint reads its port from PORT (config/runtime.exs), so the
// server and the baseURL stay in sync via this one value. fixtures.js reads
// the resolved address back off this config, so its server-identity check
// (#1353) always interrogates the same server the specs hit.
const PORT = process.env.PORT || "4002";
const BASE_URL = process.env.E2E_BASE_URL || `http://localhost:${PORT}`;

// By default Playwright boots the Phoenix server itself (`mix e2e.server`,
// which builds assets, sets up the DB + demo seeds, then serves). In CI the
// server is started separately, so set E2E_NO_WEBSERVER=1 to skip that.
const webServer = process.env.E2E_NO_WEBSERVER
  ? undefined
  : {
      // Build assets + set up the DB/seeds, then serve in a fresh VM. Two steps
      // because `mix run seeds.exs` (inside e2e.setup) halts the VM, so the
      // server must be a separate invocation. PHX_SERVER=true turns serving on.
      command: `cd .. && MIX_ENV=e2e mix e2e.setup && MIX_ENV=e2e PHX_SERVER=true PORT=${PORT} mix phx.server`,
      url: BASE_URL,
      reuseExistingServer: !process.env.CI,
      // Generous: a cold run compiles the app in :e2e + downloads the
      // esbuild/tailwind binaries + builds assets before serving. CI now
      // pre-compiles :e2e in a separate step (see .github/workflows/ci.yml), so
      // this mainly covers cold *local* runs; kept high as defense-in-depth.
      timeout: 600_000,
      stdout: "pipe",
      stderr: "pipe",
    };

module.exports = defineConfig({
  testDir: "./tests",
  // The journeys touch persistent (non-sandboxed) data, so run serially.
  fullyParallel: false,
  workers: 1,
  forbidOnly: !!process.env.CI,
  retries: process.env.CI ? 1 : 0,
  timeout: 30_000,
  expect: { timeout: 10_000 },
  // CI adds the JSON report so retried-then-passed ("flaky") tests are
  // COUNTED, not silently absorbed by `retries: 1` (#1353): the workflow
  // reads it into the job summary and uploads it as an artifact on every
  // run, so flake frequency is measurable instead of invisible until a
  // spec fails twice in a row.
  reporter: process.env.CI
    ? [["github"], ["list"], ["json", { outputFile: "playwright-report/results.json" }]]
    : "list",
  use: {
    baseURL: BASE_URL,
    headless: true,
    trace: "on-first-retry",
    screenshot: "only-on-failure",
  },
  // Use Playwright's bundled Chromium (no system Chrome required).
  //
  // WebKit runs five specs, not the suite: `focus_trap.spec.js` is about where
  // `document.activeElement` lands, and Safari not focusing a `<button>` on
  // click is the case that motivated #1046 — a Chromium-only run would leave
  // the reported symptom untested; `csp.spec.js` is about how the engine
  // matches a CSP source (see its project below), `form_redirects.spec.js`,
  // `field_layout.spec.js` and `confirm_dialog.spec.js` (see theirs). The rest of the journeys are
  // engine-agnostic and doubling their runtime buys nothing.
  projects: [
    {
      name: "chromium",
      use: { browserName: "chromium", viewport: { width: 1280, height: 900 } },
    },
    {
      name: "webkit-focus",
      testMatch: /focus_trap\.spec\.js/,
      use: { browserName: "webkit", viewport: { width: 1280, height: 900 } },
    },
    // `csp.spec.js` rests on CSP3 matching `'self'` to `ws:`/`wss:` on the
    // page's own host (#1615), which WebKit is the engine that got late —
    // so the claim is checked there too, not only in Chromium.
    {
      name: "webkit-csp",
      testMatch: /csp\.spec\.js/,
      use: { browserName: "webkit", viewport: { width: 1280, height: 900 } },
    },
    // `form_redirects.spec.js` (#2264) is about what each engine does after a
    // form's POST: whether `form-action 'self'` blocks the way on, and what
    // Back does. They differ, so it runs on all three.
    {
      name: "webkit-form-redirects",
      testMatch: /form_redirects\.spec\.js/,
      use: { browserName: "webkit", viewport: { width: 1280, height: 900 } },
    },
    // `field_layout.spec.js` (#2654): the field grid's breakpoint, the tab
    // keys and the reveal of a required field hidden in a closed tab or
    // accordion lean on the engine's layout, focus and `invalid` event, so
    // they are checked in Safari's engine too.
    {
      name: "webkit-field-layout",
      testMatch: /field_layout\.spec\.js/,
      use: { browserName: "webkit", viewport: { width: 1280, height: 900 } },
    },
    // `confirm_dialog.spec.js`: a modal `<dialog>`, where focus starts and where
    // it returns to are the engine's work, and Safari doesn't focus the button
    // that was clicked.
    {
      name: "webkit-confirm-dialog",
      testMatch: /confirm_dialog\.spec\.js/,
      use: { browserName: "webkit", viewport: { width: 1280, height: 900 } },
    },
    // Firefox only when it's asked for, so a machine or CI job that hasn't
    // installed it has no project that needs it. To run it:
    // `npx playwright install firefox`, then set `E2E_FIREFOX=1`.
    ...(process.env.E2E_FIREFOX
      ? [
          {
            name: "firefox-form-redirects",
            testMatch: /form_redirects\.spec\.js/,
            use: { browserName: "firefox", viewport: { width: 1280, height: 900 } },
          },
        ]
      : []),
  ],
  webServer,
});
