// @ts-check
// Approving a page address for read-back checks on /editor/webhooks (#3951),
// with the keyboard. `webhook_readback_targets_test.exs` covers what is saved
// and who is refused; this is the half it cannot reach: where the focus goes
// when the form opens, is refused, is cancelled, is saved or makes way for
// another, and that a refused form shows the values it now stands for, the
// focused field included.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

// Needs no DNS, and nobody answers: the retired 6to4 relay range (RFC 7526).
// `SafeUrl` refuses the documentation ranges.
const ADDRESS = "https://192.88.99.40/blog/{slug}";

async function openWebhooks(page) {
  await page.goto("/editor/webhooks");
  await waitForLiveConnected(page);
}

function parts(page, host) {
  const row = page.locator("li[id^='webhook-']").filter({ hasText: host });
  return {
    row,
    heading: row.getByRole("heading", { name: /Page checks/ }),
    add: row.getByRole("button", { name: /Add a page address/ }),
    edit: row.getByRole("button", { name: /^Edit the page address/ }),
    form: row.locator("form[id*='-readback-']"),
    type: row.getByLabel("Content type"),
    address: row.getByLabel("Page address", { exact: true }),
    condition: row.getByLabel("When an item is withdrawn"),
    save: row.getByRole("button", { name: /^Save/ }),
    remove: row.getByRole("button", { name: /^Remove the page address/ }),
    cancel: row.locator("form[id*='-readback-']").getByRole("button", { name: "Cancel" }),
  };
}

// An endpoint of its own for each test, removed again whatever happens.
async function withEndpoint(page, host, run) {
  await signInAsAdmin(page);
  await openWebhooks(page);

  const create = page.locator("#new-webhook-form");
  await create.locator("input[name$='[url]']").fill(`https://${host}/hook`);
  await create.locator("button[type='submit']").click();

  const ui = parts(page, host);
  await expect(ui.row).toBeVisible();

  try {
    await run(ui);
  } finally {
    page.removeAllListeners("dialog");
    page.on("dialog", dialog => dialog.accept());
    await ui.row.getByRole("button", { name: /^Delete webhook/ }).click();
    await expect(page.getByText(host)).toHaveCount(0);
  }
}

test.describe("page checks on a webhook endpoint", () => {
  test("the form takes the focus and gives it back", async ({ page }) => {
    await withEndpoint(page, "192.88.99.39", async ui => {
      await ui.add.focus();
      await page.keyboard.press("Enter");
      await expect(ui.type).toBeFocused();

      await ui.cancel.press("Enter");
      await expect(ui.form).toHaveCount(0);
      await expect(ui.add).toBeFocused();

      await ui.add.press("Enter");
      await expect(ui.type).toBeFocused();
      await ui.address.fill("http://192.88.99.40/{slug}");
      await ui.address.press("Enter");
      await expect(ui.form).toContainText("must start with https://");
      await expect(ui.address).toHaveValue("http://192.88.99.40/{slug}");

      await ui.address.fill(ADDRESS);
      await ui.address.press("Enter");
      await expect(ui.form).toHaveCount(0);
      await expect(ui.row).toContainText(ADDRESS);
      await expect(ui.add).toBeFocused();
      await expect(page.getByText("Couldn't save that page address.")).toHaveCount(0);

      await ui.edit.press("Enter");
      await expect(ui.address).toBeFocused();
      await ui.condition.selectOption("marker");
      await ui.save.press("Enter");
      await expect(ui.row).toContainText("carries the withdrawn marker");
      await expect(ui.edit).toBeFocused();
    });
  });

  test("a form that makes way for another leaves the focus to it", async ({ page }) => {
    await withEndpoint(page, "192.88.99.41", async ui => {
      await ui.add.press("Enter");
      await ui.address.fill(ADDRESS);
      await ui.address.press("Enter");
      await expect(ui.form).toHaveCount(0);

      // Edit while Add is open, and the way back is to Edit.
      await ui.add.press("Enter");
      await expect(ui.type).toBeFocused();
      await ui.edit.press("Enter");
      await expect(ui.form).toHaveCount(1);
      await expect(ui.address).toBeFocused();
      await ui.cancel.press("Enter");
      await expect(ui.form).toHaveCount(0);
      await expect(ui.edit).toBeFocused();

      // Add while Edit is open, and then Add again while it is.
      await ui.edit.press("Enter");
      await expect(ui.address).toBeFocused();
      await ui.add.press("Enter");
      await expect(ui.type).toBeFocused();
      await ui.add.press("Enter");
      await expect(ui.type).toBeFocused();
      await ui.cancel.press("Enter");
      await expect(ui.form).toHaveCount(0);
      await expect(ui.add).toBeFocused();
    });
  });

  test("removing an address leaves the focus at the heading", async ({ page }) => {
    page.on("dialog", dialog => dialog.accept());

    await withEndpoint(page, "192.88.99.44", async ui => {
      for (let n = 0; n < 2; n++) {
        await ui.add.press("Enter");
        await expect(ui.type).toBeFocused();
        await ui.address.fill(ADDRESS);
        await ui.address.press("Enter");
        await expect(ui.form).toHaveCount(0);
        await expect(ui.remove).toHaveCount(n + 1);
      }

      // With the other address's form open, which keeps what was typed.
      await ui.edit.nth(1).press("Enter");
      await expect(ui.address).toBeFocused();
      await ui.address.fill("https://192.88.99.40/typed/{slug}");
      await ui.remove.first().press("Enter");
      await expect(ui.remove).toHaveCount(1);
      await expect(ui.heading).toBeFocused();
      await expect(ui.address).toHaveValue("https://192.88.99.40/typed/{slug}");

      // And again, for the last one, with its own form open.
      await ui.address.focus();
      await ui.remove.press("Enter");
      await expect(ui.remove).toHaveCount(0);
      await expect(ui.form).toHaveCount(0);
      await expect(ui.heading).toBeFocused();
    });
  });

  test("with no content type left to add, the focus goes to the heading", async ({ page }) => {
    await withEndpoint(page, "192.88.99.42", async ui => {
      const types = await (async () => {
        await ui.add.press("Enter");
        await expect(ui.type).toBeFocused();
        return ui.type.locator("option").count();
      })();

      for (let left = types; left > 0; left--) {
        await ui.address.fill(ADDRESS);
        await ui.address.press("Enter");
        await expect(ui.form).toHaveCount(0);
        await expect(ui.edit).toHaveCount(types - left + 1);

        if (left > 1) {
          await expect(ui.add).toBeFocused();
          await ui.add.press("Enter");
          await expect(ui.type).toBeFocused();
        }
      }

      await expect(ui.add).toHaveCount(0);
      await expect(ui.heading).toBeFocused();
    });
  });

  test("a form refused as out of date shows what is stored", async ({ page, context }) => {
    const host = "192.88.99.43";

    await withEndpoint(page, host, async ui => {
      await ui.add.press("Enter");
      await ui.address.fill(ADDRESS);
      await ui.address.press("Enter");
      await ui.edit.press("Enter");
      await expect(ui.address).toBeFocused();

      const otherPage = await context.newPage();
      await openWebhooks(otherPage);
      const other = parts(otherPage, host);
      await other.edit.press("Enter");
      await other.address.fill("https://192.88.99.40/elsewhere/{slug}");
      await other.address.press("Enter");
      await expect(other.form).toHaveCount(0);
      await otherPage.close();

      // Enter in the field itself: LiveView leaves a focused input's value to
      // the browser, so the old address would stay on screen.
      await ui.address.press("Enter");
      await expect(page.getByText(/changed since you opened it/)).toBeVisible();
      await expect(ui.address).toHaveValue("https://192.88.99.40/elsewhere/{slug}");
      await expect(ui.address).toBeFocused();

      await ui.address.press("Enter");
      await expect(ui.form).toHaveCount(0);
      await expect(ui.row).toContainText("https://192.88.99.40/elsewhere/{slug}");
      await expect(ui.edit).toBeFocused();
    });
  });
});
