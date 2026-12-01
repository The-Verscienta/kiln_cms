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

test("limits hold in the browser and on the server, and slots count the same in both", async ({ page }) => {
  await signInAsAdmin(page);
  await page.goto("/editor/forms");
  await waitForLiveConnected(page);
  const slug = `e2e-booking-limits-${Date.now()}`;
  await page.fill("#form-name", "E2E booking limits");
  await page.fill('input[name="form[slug]"]', slug);
  await page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
  await expect(page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
  await waitForLiveConnected(page);

  const status = page.locator("#field-settings-status");
  // Each setting saves by itself. "Saved." can be left over from the one
  // before, so a reload checks them all at the end.
  const set = async (id, value) => {
    await page.fill(id, value);
    await page.locator(id).blur();
    await expect(status).toContainText("Saved.");
  };

  // A time: slots from midnight, and a default between two of them. With no
  // `min`, the browser would count its slots from that default.
  await page.locator('button[phx-click="add_field"][phx-value-type="time"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("time");
  await expect(page.locator("#fs-no_past")).toHaveCount(0);
  await set("#fs-slot_minutes", "30");
  await set("#fs-default", "10:10");

  // A date and time: not in the past, 09:15 to 17:00, every 45 minutes.
  await page.locator('button[phx-click="add_field"][phx-value-type="datetime"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("datetime");
  await page.locator("#fs-no_past").check();
  await expect(status).toContainText("Saved.");
  await set("#fs-earliest_time", "09:15");
  await set("#fs-latest_time", "17:00");
  await set("#fs-slot_minutes", "45");
  await set("#fs-latest_date", "2099-12-31");

  // Typed a key at a time, slower than the other settings' 300 ms debounce:
  // the year's first digits are valid years too, and must not be saved.
  const max = page.locator('input[type="datetime-local"]').first();
  await expect(max).toHaveAttribute("max", "2099-12-31T17:00");
  await page.locator("#fs-latest_date").focus();
  await page.locator("#fs-latest_date").pressSequentially("12302098", { delay: 450 });
  await expect(page.locator("#fs-latest_date")).toHaveValue("2098-12-30");
  await expect(max).toHaveAttribute("max", "2099-12-31T17:00");
  await set("#fs-latest_date", "2099-12-31");

  // A slot length that can't repeat each day is refused beside its input.
  await page.fill("#fs-slot_minutes", "50");
  await page.locator("#fs-slot_minutes").blur();
  await expect(page.locator("#fs-slot_minutes-error")).toContainText("24 hours");

  await page.reload();
  await waitForLiveConnected(page);
  await page.locator('button[phx-click="select_field"]').last().click();
  await expect(page.locator("#fs-no_past")).toBeChecked();
  await expect(page.locator("#fs-earliest_time")).toHaveValue("09:15");
  await expect(page.locator("#fs-latest_time")).toHaveValue("17:00");
  await expect(page.locator("#fs-slot_minutes")).toHaveValue("45");
  await expect(page.locator("#fs-latest_date")).toHaveValue("2099-12-31");

  const prefix = `kiln-form-${slug}`;
  await page.goto(`/forms/${slug}`);
  const time = page.locator(`#${prefix}-time`);
  const slot = page.locator(`#${prefix}-datetime`);
  const valid = (input) => input.evaluate((el) => el.validity.valid);
  const post = async (data) => {
    const response = await page.request.post(`/api/forms/${slug}`, { data });
    // Not a 429, which would read as a wrong answer below.
    expect([200, 422]).toContain(response.status());
    return (await response.json()).errors || {};
  };

  await expect(time).toHaveAttribute("min", "00:00");
  await expect(time).toHaveValue("10:10");
  expect(await valid(time)).toBe(false);

  // The browser's answer and the server's, for the same value.
  for (const [value, ok] of [
    ["10:30", true],
    ["10:40", false],
    ["00:00", true],
  ]) {
    await time.fill(value);
    expect(await valid(time), `browser: ${value}`).toBe(ok);
    expect("time" in (await post({ time: value })), `server: ${value}`).toBe(!ok);
  }
  expect(await post({ time: "10:40" })).toEqual({
    time: "must be a time every 30 minutes from 00:00",
  });

  // Slots still line up many days after `min`.
  for (const [value, ok] of [
    ["2098-03-01T09:15", true],
    ["2098-03-02T10:00", true],
    ["2098-03-02T10:15", false],
    ["2001-01-01T09:15", false],
    ["2100-01-01T09:15", false],
  ]) {
    await slot.fill(value);
    expect(await valid(slot), `browser: ${value}`).toBe(ok);
    expect("datetime" in (await post({ datetime: value })), `server: ${value}`).toBe(!ok);
  }

  // HTML has no daily hours, so the browser sends this one and the server
  // refuses it with a sentence, keeping what was picked.
  await time.fill("10:30");
  await slot.fill("2098-03-02T18:15");
  expect(await valid(slot)).toBe(true);
  await page.locator("form.kiln-form button[type=submit]").click();
  await expect(page.locator(`#${prefix}-datetime-error`)).toContainText(
    "Choose a time no later than 17:00.",
  );
  await expect(slot).toHaveValue("2098-03-02T18:15");
  await page.screenshot({ path: test.info().outputPath("booking-limits.png") });

  await slot.fill("2098-03-02T16:45");
  expect(await valid(slot)).toBe(true);
  await page.locator("form.kiln-form button[type=submit]").click();
  await expect(page.getByRole("heading", { name: /thank/i })).toBeVisible();
});
