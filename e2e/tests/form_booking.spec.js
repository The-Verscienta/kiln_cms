// @ts-check
//
// A booking request form: a Time and a Date and time field. The browser's
// own picker decides what is posted, and a condition compares that text on
// both sides (in the form script and on the server), so only a real browser
// shows that the two agree.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

test("a visitor picks a time and a date and time, and a condition on the time agrees on both sides", async ({ page }) => {
  await signInAsAdmin(page);
  await page.goto("/editor/forms");
  await waitForLiveConnected(page);
  const slug = `e2e-booking-${Date.now()}`;
  await page.fill("#form-name", "E2E booking");
  await page.fill('input[name="form[slug]"]', slug);
  await page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
  await expect(page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
  await waitForLiveConnected(page);
  const builder = page.url();

  await page.locator('button[phx-click="add_field"][phx-value-type="time"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("time");
  await page.locator('button[phx-click="add_field"][phx-value-type="datetime"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("datetime");
  await page.locator('input[type="checkbox"][name="field[required]"]').check();
  await expect(page.locator("#field-settings-status")).toContainText("Saved.");

  // Shown only for 14:30, set with the builder's own time picker.
  await page.locator('button[phx-click="add_field"][phx-value-type="string"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("string");
  await page.getByRole("button", { name: "Add a condition" }).click();
  const value = page.locator("#fs-condition-value-0");
  await expect(value).toHaveAttribute("type", "time");
  await value.fill("14:30");
  await value.blur();
  await page.reload();
  await waitForLiveConnected(page);
  await page.locator('button[phx-click="select_field"]').last().click();
  await expect(value).toHaveValue("14:30");

  const prefix = `kiln-form-${slug}`;
  await page.goto(`/forms/${slug}`);
  const form = page.locator("form.kiln-form");
  await expect(form).toHaveAttribute("data-kiln-enhanced", "");
  const time = page.locator(`#${prefix}-time`);
  const slot = page.locator(`#${prefix}-datetime`);
  const extra = page.locator(`#${prefix}-string`);

  await expect(time).toHaveAttribute("type", "time");
  await expect(slot).toHaveAttribute("type", "datetime-local");
  await expect(extra).toBeHidden();
  await time.fill("09:00");
  await expect(extra).toBeHidden();
  await time.fill("14:30");
  await expect(extra).toBeVisible();
  await extra.fill("Window seat");

  // Required: the browser holds the submit until a slot is picked.
  await form.locator("button[type=submit]").click();
  await expect(page).toHaveURL(new RegExp(`/forms/${slug}$`));
  await slot.fill("2028-02-29T14:30");
  await page.screenshot({ path: test.info().outputPath("booking.png") });
  await form.locator("button[type=submit]").click();
  await expect(page.getByRole("heading", { name: /thank/i })).toBeVisible();

  // Stored as picked, and the server kept the conditional answer too.
  await page.goto(builder);
  await waitForLiveConnected(page);
  await page.getByRole("tab", { name: /Entries/ }).click();
  await expect(page.getByText("2028-02-29T14:30")).toBeVisible();
  await expect(page.getByText("Window seat")).toBeVisible();
});
