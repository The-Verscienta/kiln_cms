// @ts-check
// The API key form at /editor/api-keys (#3942). Parts of it come and go while
// it is filled in (the proxy warning, Live writes), and each such patch sets
// the fields that are not focused to what the server rendered. A field the
// server did not hold went back to its default, so a key could be minted for
// another account, or without the networks that were typed. Only a browser
// shows it: LiveViewTest has no DOM to patch.
const http = require("http");
const net = require("net");
const { test: base, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

// A reverse proxy nobody configured, in front of the server: it adds a
// forwarding header, which brings the warning up. A real one, because
// Playwright's `extraHTTPHeaders` are not sent on a WebSocket handshake, and
// the page reads the header there.
const FORWARDED = "203.0.113.9";

const test = base.extend({
  baseURL: async ({ baseURL }, use) => {
    const { hostname, port } = new URL(/** @type {string} */ (baseURL));
    const target = { host: hostname, port: Number(port) || 80 };
    const sockets = new Set();

    const proxy = http.createServer((req, res) => {
      const headers = { ...req.headers, "x-forwarded-for": FORWARDED };
      const upstream = http.request({ ...target, method: req.method, path: req.url, headers }, answer => {
        res.writeHead(answer.statusCode || 502, answer.rawHeaders);
        answer.pipe(res);
      });
      upstream.on("error", () => res.destroy());
      req.pipe(upstream);
    });

    proxy.on("connection", socket => {
      sockets.add(socket);
      socket.on("close", () => sockets.delete(socket));
    });

    proxy.on("upgrade", (req, socket, head) => {
      const upstream = net.connect(target.port, target.host, () => {
        const lines = [`${req.method} ${req.url} HTTP/1.1`, `x-forwarded-for: ${FORWARDED}`];
        for (let i = 0; i < req.rawHeaders.length; i += 2) {
          lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
        }
        upstream.write(lines.join("\r\n") + "\r\n\r\n");
        upstream.write(head);
        upstream.pipe(socket).pipe(upstream);
      });
      upstream.on("error", () => socket.destroy());
      socket.on("error", () => upstream.destroy());
    });

    await new Promise(done => proxy.listen(0, "127.0.0.1", () => done(undefined)));
    const address = /** @type {import("net").AddressInfo} */ (proxy.address());
    await use(`http://localhost:${address.port}`);
    for (const socket of sockets) socket.destroy();
    await new Promise(done => proxy.close(done));
  },
});

test("the API key form keeps every field while the warning and options come and go", async ({ page }) => {
  await signInAsAdmin(page);
  await page.goto("/editor/api-keys");
  await waitForLiveConnected(page);

  const form = page.locator("#new-api-key-form");
  const name = form.locator("input[name=name]");
  const owner = page.locator("#new-api-key-owner");
  const days = form.locator("select[name=days]");
  const access = form.locator("select[name=access]");
  const rotation = page.locator("#new-api-key-rotation");
  const networks = page.locator("#new-api-key-networks");
  const warning = page.locator("#new-api-key-proxy-warning");

  // Any account but the signed-in admin, which is the default.
  const admin = await owner.inputValue();
  const other = await owner
    .locator("option:not([disabled])")
    .evaluateAll((options, mine) => options.map(o => /** @type {any} */ (o).value).find(v => v !== mine), admin);
  expect(other).toBeTruthy();

  const keyName = `e2e-form-${Date.now()}`;
  await name.fill(keyName);
  await owner.selectOption(other);
  await days.selectOption("90");
  await rotation.selectOption("90");
  await expect(warning).toHaveCount(0);

  await networks.pressSequentially("198.51.100.0/24");
  await expect(warning).toBeVisible();

  // Moves the focus off the networks box and patches the form again.
  await access.selectOption("read_write");
  await expect(page.locator("#new-api-key-live-writes")).toBeVisible();
  await access.selectOption("read");
  await expect(page.locator("#new-api-key-live-writes")).toHaveCount(0);

  await expect(name).toHaveValue(keyName);
  await expect(owner).toHaveValue(other);
  await expect(days).toHaveValue("90");
  await expect(rotation).toHaveValue("90");
  await expect(networks).toHaveValue("198.51.100.0/24");
  await expect(warning).toBeVisible();

  await form.getByRole("button", { name: "Create key" }).click();
  await expect(page.locator("#new-key-banner")).toBeVisible();

  const row = page.locator("tr[id^=api-key-]", { hasText: keyName });
  await expect(row).toContainText("1 network");

  // The form is empty again, and the warning went with the networks.
  await expect(name).toHaveValue("");
  await expect(networks).toHaveValue("");
  await expect(owner).toHaveValue(admin);
  await expect(warning).toHaveCount(0);

  page.once("dialog", dialog => dialog.accept());
  await row.getByRole("button", { name: "Revoke" }).click();
  await expect(row).toContainText("Revoked");
});
