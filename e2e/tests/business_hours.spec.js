// @ts-check
//
// Business hours and an address inside a repeating group's rows, the "other
// locations" of a place, in a real browser. The ExUnit tests prove the markup,
// the copy and clear events and the write; only a browser posts LiveView's
// `_unused_` markers for the inputs nobody touched, which a type refusing
// unknown keys must never see, and only a browser lays the days out.
const { test, expect, signInAsAdmin, newDraftContent, saveDraft, acceptConfirm } = require("./fixtures");

test.describe("business hours in a repeating group", () => {
  /** @type {string} */
  let stamp;
  /** @type {string} */
  let name;
  /** @type {string} */
  let field;

  test.beforeEach(async ({ page }) => {
    stamp = String(Date.now());
    name = `e2e_hours_${stamp}`;
    field = `${name}_places`;
    await signInAsAdmin(page);
  });

  test.afterEach(async ({ page }) => {
    await page.goto("/editor");
    const rows = page.locator(`li[id^="${name}-"]`).filter({ hasText: stamp });
    if (await rows.count()) {
      for (const row of await rows.all()) await row.getByRole("checkbox").check();
      await page.locator('button[phx-click="bulk"][phx-value-action="delete"]').click();
      await page.locator('button[phx-click="confirm_bulk"]').click();
      await expect(rows).toHaveCount(0);
    }

    await page.goto("/editor/types");
    const type = page.locator("li[id^='type-']").filter({ hasText: name });
    if (await type.count()) {
      await type.getByRole("button", { name: "Archive content type" }).click();
      await acceptConfirm(page);
      await expect(type).toHaveCount(0);
    }
  });

  // A content type whose "Other locations" rows have a city, an address and hours.
  const newPlaceType = async (/** @type {import("@playwright/test").Page} */ page) => {
    await page.goto("/editor/types");
    await page.fill('#new-type-form input[name="type_definition[label]"]', `E2E Hours ${stamp}`);
    await page.fill('#new-type-form input[name="type_definition[plural_label]"]', `E2E Hours ${stamp}s`);
    await page.fill('#new-type-form input[name="type_definition[name]"]', name);
    await page.locator("#new-type-form").getByRole("button", { name: "Create content type" }).click();
    await expect(page).toHaveURL(/\/editor\/fields\?type=def/);

    await page.fill('#new-field-form input[name="field_definition[label]"]', "Other locations");
    await page.fill('#new-field-form input[name="field_definition[name]"]', field);
    await page.selectOption('#new-field-form select[name="field_definition[field_type]"]', "group");
    await page.locator("#new-field-multiple-true").check();
    await page.locator("#new-field-form button[type=submit]").click();

    const group = page.locator('li[id^="field-"]').filter({ has: page.locator(`code:text-is("${field}")`) });
    await expect(group).toBeVisible();

    for (const [label, type] of [["City", "string"], ["Address", "address"], ["Hours", "business_hours"]]) {
      await group.getByRole("button", { name: "Add a field" }).first().click();
      const form = group.locator('form[id^="link-field-form-new-"]').first();
      await form.locator('input[name="link_field[label]"]').fill(label);
      await form.locator('select[name="link_field[field_type]"]').selectOption(type);
      await form.getByRole("button", { name: "Save field" }).click();
      await expect(group.locator(`code:text-is("${label.toLowerCase()}")`).first()).toBeVisible();
    }
  };

  test("each location keeps its own hours and address", async ({ page }) => {
    await newPlaceType(page);
    await newDraftContent(page, name);
    const rows = page.locator(`#custom-field-${field}-rows > li`);
    for (const count of [1, 2]) {
      await page.locator(`#custom-field-${field}-add`).click();
      await expect(rows).toHaveCount(count);
    }

    const id = (/** @type {number} */ row, /** @type {string} */ rest) => page.locator(`#custom-field-${field}-${row}-${rest}`);

    // Only some inputs are touched: the rest post `_unused_` markers.
    await id(0, "city").fill("Leeds");
    await id(0, "address-country").selectOption("GB");
    await id(0, "address-locality").fill("Leeds");
    await expect(id(0, "hours-copy-weekdays")).toBeDisabled();
    await id(0, "hours-mon_opens").fill("09:00");
    await id(0, "hours-mon_closes").fill("17:00");
    await expect(id(0, "hours-mon")).toContainText("Open");
    await id(0, "hours-copy-weekdays").click();
    await expect(id(0, "hours-fri_closes")).toHaveValue("17:00");
    await id(0, "hours-wed-clear").click();
    await expect(id(0, "hours-wed_opens")).toHaveValue("");

    await id(1, "city").fill("York");
    await id(1, "hours-fri_opens").fill("18:00");
    await id(1, "hours-fri_closes").fill("02:00");
    await expect(id(1, "hours-fri")).toContainText("Closes the next day");

    // A second break, a holiday, and the week read back as one line.
    await id(1, "hours-fri-break-add").click();
    await expect(id(1, "hours-fri_break_2_from")).toBeFocused();
    await id(1, "hours-fri_break_2_from").fill("22:00");
    await id(1, "hours-fri_break_2_to").fill("22:30");
    await id(1, "hours-special-add").click();
    await id(1, "hours-special-0-date").fill("2030-12-25");
    await id(1, "hours-special-0-closed").check();
    await expect(id(1, "hours-special-0")).toContainText("Closed");
    await expect(id(1, "hours-summary")).toHaveText(
      "Closed Mon–Thu, Fri 6 pm–2 am (closed 10 pm–10:30 pm), closed Sat–Sun, 1 special date"
    );

    // Pasted text fills in the blank days, keeps Friday's times and says what
    // it could not read.
    await id(1, "hours-paste-toggle").click();
    await expect(id(1, "hours-paste-text")).toBeFocused();
    await expect(id(1, "hours-paste-fill")).toBeDisabled();
    await id(1, "hours-paste-text").fill("Mon-Tue 9-12, 1-5\nFri 9-5\nSat by chance");
    await id(1, "hours-paste-fill").click();
    await expect(id(1, "hours-tue_closes")).toHaveValue("17:00");
    await expect(id(1, "hours-mon_break_from")).toHaveValue("12:00");
    await expect(id(1, "hours-fri_opens")).toHaveValue("18:00");
    await expect(id(1, "hours-sat_opens")).toHaveValue("");
    await expect(id(1, "hours-paste-kept")).toContainText("Fri 9–5");
    await expect(id(1, "hours-paste-unread")).toContainText("Sat by chance");

    // Hours under a heading wait until they are said to be the regular week's.
    await id(1, "hours-paste-text").fill("Christmas week:\nThu 10-2");
    await id(1, "hours-paste-fill").click();
    await expect(id(1, "hours-paste-held-0")).toContainText("Christmas week");
    await expect(id(1, "hours-thu_opens")).toHaveValue("");
    await id(1, "hours-paste-held-0-use").click();
    await expect(id(1, "hours-thu_opens")).toHaveValue("10:00");
    await expect(id(1, "hours-paste-held-0")).toHaveCount(0);
    await expect(id(1, "hours-paste-text")).toBeFocused();

    // A closure of several days, and the place's own time zone.
    await id(0, "hours-special-add").click();
    await id(0, "hours-special-0-date").fill("2030-08-01");
    await id(0, "hours-special-0-closed").check();
    await id(0, "hours-special-0-through-add").click();
    await expect(id(0, "hours-special-0-through")).toBeFocused();
    await id(0, "hours-special-0-through").fill("2030-08-15");
    await id(0, "hours-time-zone").fill("Europe/London");

    await saveDraft(page, { title: `Places ${stamp}`, slug: `places-${stamp}` });
    await page.reload();

    await expect(id(0, "hours-special-0-date")).toHaveValue("2030-08-01");
    await expect(id(0, "hours-special-0-through")).toHaveValue("2030-08-15");
    await expect(id(0, "hours-time-zone")).toHaveValue("Europe/London");
    // Which of them depends on the hour; without a time zone, none.
    await expect(id(0, "hours-open-now")).toHaveText(/^\s*((Open|Closed) now, |Closing soon, at )/);
    await expect(id(1, "hours-open-now")).toBeHidden();
    await expect(id(0, "address-country")).toHaveValue("GB");
    await expect(id(0, "address-locality")).toHaveValue("Leeds");
    await expect(id(0, "hours-tue_opens")).toHaveValue("09:00");
    await expect(id(0, "hours-wed")).toContainText("Closed");
    await expect(id(0, "hours-sat")).toContainText("Closed");
    await expect(id(1, "hours-fri_opens")).toHaveValue("18:00");
    await expect(id(1, "hours-fri_closes")).toHaveValue("02:00");
    await expect(id(1, "hours-tue_opens")).toHaveValue("09:00");
    await expect(id(1, "hours-mon_break_to")).toHaveValue("13:00");
    await expect(id(1, "hours-wed")).toContainText("Closed");
    await expect(id(1, "hours-fri_break_from")).toHaveValue("22:00");
    await expect(id(1, "hours-special-0-date")).toHaveValue("2030-12-25");
    await expect(id(1, "hours-special-0-closed")).toBeChecked();
  });

  test("one special date goes to several locations at once", async ({ page }) => {
    await newPlaceType(page);
    await newDraftContent(page, name);

    const rows = page.locator(`#custom-field-${field}-rows > li`);
    const id = (/** @type {number} */ row, /** @type {string} */ rest) => page.locator(`#custom-field-${field}-${row}-${rest}`);
    const dialog = page.getByRole("dialog");

    for (const [index, city] of ["Leeds", "York", "Hull"].entries()) {
      await page.locator(`#custom-field-${field}-add`).click();
      await expect(rows).toHaveCount(index + 1);
      await id(index, "city").fill(city);
      await id(index, "hours-mon_opens").fill("09:00");
      await id(index, "hours-mon_closes").fill("17:00");
    }

    // In the open record: two of the three, as an edit the save stores.
    await page.locator("#special-date-open").click();
    await dialog.getByLabel("Date", { exact: true }).fill("2030-12-25");
    await dialog.getByLabel("Note").fill("Christmas Day");
    await dialog.getByLabel("Other locations: Hull").uncheck();
    await dialog.getByRole("button", { name: "Preview" }).click();
    await expect(dialog.getByRole("status")).toContainText("2 locations will change.");
    await expect(dialog.getByRole("button", { name: "Back" })).toBeFocused();
    await dialog.getByRole("button", { name: "Add the date" }).click();
    await expect(dialog.getByRole("status")).toContainText("2 locations changed.");
    await dialog.getByRole("button", { name: "Done" }).click();
    await expect(dialog).toBeHidden();

    await expect(id(1, "hours-special-0-date")).toHaveValue("2030-12-25");
    await expect(id(2, "hours-special-0-date")).toHaveCount(0);
    await saveDraft(page, { title: `Places ${stamp}`, slug: `places-${stamp}` });
    await page.reload();
    await expect(id(0, "hours-special-0-date")).toHaveValue("2030-12-25");
    await expect(id(0, "hours-special-0-closed")).toBeChecked();

    // From the content list: the one without the date gets it, the others keep theirs.
    await page.goto("/editor");
    await page.locator(`li[id^="${name}-"]`).filter({ hasText: stamp }).getByRole("checkbox").check();
    await page.locator("#bulk-special-date").click();
    await dialog.getByLabel("Date", { exact: true }).fill("2030-12-25");
    await dialog.getByLabel("Closed all day").uncheck();
    await dialog.getByLabel("Opens").fill("10:00");
    await dialog.getByLabel("Closes").fill("14:00");
    await dialog.getByLabel("Replace existing entries for this date").check();
    await dialog.getByRole("button", { name: "Preview" }).click();
    await expect(dialog.getByRole("status")).toContainText("2 existing entries will be overwritten.");
    await dialog.getByRole("button", { name: "Back" }).click();
    await dialog.getByLabel("Replace existing entries for this date").uncheck();
    await dialog.getByRole("button", { name: "Preview" }).click();
    await dialog.getByRole("button", { name: "Add the date" }).click();
    await expect(dialog.getByRole("status")).toContainText("1 location changed.");
    await expect(dialog.getByRole("status")).toContainText("2 locations skipped.");
    await dialog.getByRole("button", { name: "Undo" }).click();
    await expect(dialog.getByRole("status")).toContainText("Undone at 1 location.");
    await expect(dialog.getByRole("button", { name: "Done" })).toBeFocused();
    await dialog.getByRole("button", { name: "Done" }).click();
  });
});
