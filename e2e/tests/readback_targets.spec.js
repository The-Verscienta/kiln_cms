// @ts-check
// Approving a page address for read-back checks on /editor/webhooks (#3951),
// with the keyboard. `webhook_readback_targets_test.exs` covers what is saved
// and who is refused; this is the half it cannot reach: where the focus goes
// when the form opens, is refused, is cancelled and is saved.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

test.describe("page checks on a webhook endpoint", () => {
  test("the form takes the focus and gives it back", async ({ page }) => {
    // Needs no DNS, and nobody answers: the retired 6to4 relay range (RFC 7526).
    // `SafeUrl` refuses the documentation ranges.
    const host = "192.88.99.39";
    await signInAsAdmin(page);
    await page.goto("/editor/webhooks");
    await waitForLiveConnected(page);

    const create = page.locator("#new-webhook-form");
    await create.locator("input[name$='[url]']").fill(`https://${host}/hook`);
    await create.locator("button[type='submit']").click();

    const row = page.locator("li[id^='webhook-']").filter({ hasText: host });
    await expect(row).toBeVisible();

    try {
      const add = row.getByRole("button", { name: /Add a page address/ });
      const form = row.locator("form[id^='new-readback-']");
      const type = form.getByLabel("Content type");
      const address = form.getByLabel("Page address");

      await add.focus();
      await page.keyboard.press("Enter");
      await expect(type).toBeFocused();

      await form.getByRole("button", { name: "Cancel" }).press("Enter");
      await expect(form).toHaveCount(0);
      await expect(add).toBeFocused();

      await add.press("Enter");
      await expect(type).toBeFocused();
      await address.fill("http://192.88.99.40/{slug}");
      await address.press("Enter");
      await expect(form).toContainText("must start with https://");
      await expect(address).toHaveValue("http://192.88.99.40/{slug}");

      await address.fill("https://192.88.99.40/blog/{slug}");
      await address.press("Enter");
      await expect(form).toHaveCount(0);
      await expect(row).toContainText("https://192.88.99.40/blog/{slug}");
      await expect(add).toBeFocused();
      await expect(page.getByText("Couldn't save that page address.")).toHaveCount(0);

      const edit = row.getByRole("button", { name: /^Edit the page address/ });
      await edit.press("Enter");
      const condition = row.getByLabel("When an item is withdrawn");
      await expect(row.getByLabel("Page address", { exact: true })).toBeFocused();
      await condition.selectOption("marker");
      await row.getByRole("button", { name: "Save", exact: true }).press("Enter");
      await expect(row).toContainText("carries the withdrawn marker");
      await expect(edit).toBeFocused();
    } finally {
      page.on("dialog", dialog => dialog.accept());
      await row.getByRole("button", { name: /^Delete webhook/ }).click();
      await expect(page.getByText(host)).toHaveCount(0);
    }
  });
});
