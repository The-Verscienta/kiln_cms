// @ts-check
//
// The content list's person picker (#3937): the value of a condition on a
// person field is picked from the site's people. The LiveView tests cover
// who is offered and what is refused; this covers what only a browser has:
// the combobox keys, focus after a pick, the browser's own "pick a person"
// validation, and the popup at a 320 px viewport.
//
// The spec defines a type with one person field and removes both afterwards.
// It searches for the seeded admin by their whole email, which finds them
// whether or not the account has a name; the label is read from the option.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

const ADMIN_EMAIL = "admin@kiln.test";

test.describe("content list person filter", () => {
  /** @type {string} */
  let typeName;
  /** @type {string} */
  let fieldName;

  test.beforeEach(async ({ page }) => {
    const stamp = String(Date.now());
    typeName = `e2e_pf_${stamp}`;
    fieldName = `owner_${stamp}`;
    await signInAsAdmin(page);

    await page.goto("/editor/types");
    await page.fill('#new-type-form input[name="type_definition[label]"]', `Pf ${typeName}`);
    await page.fill('#new-type-form input[name="type_definition[plural_label]"]', `Pf ${typeName}s`);
    await page.fill('#new-type-form input[name="type_definition[name]"]', typeName);
    await page.locator("#new-type-form").getByRole("button", { name: "Create content type" }).click();
    await expect(page.locator("#flash-info")).toContainText("Content type created.");

    await page.goto("/editor/fields");
    await page.locator("#new-field-form").getByRole("checkbox", { name: `Pf ${typeName}`, exact: true }).check();
    await page.selectOption('#new-field-form select[name="field_definition[field_type]"]', "user");
    await page.fill('#new-field-form input[name="field_definition[label]"]', "Owner");
    await page.fill('#new-field-form input[name="field_definition[name]"]', fieldName);
    await page.locator("#new-field-form button[type=submit]").click();
    await expect(page.locator("#flash-info")).toContainText("Field added.");

    await page.goto(`/editor?type=${typeName}`);
    await waitForLiveConnected(page);
    await page.locator("#toggle-filters").click();
    await expect(page.locator("#field-filter-person")).toBeVisible();
  });

  test.afterEach(async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });

    await page.goto("/editor/fields");
    const field = page.locator('li[id^="field-"]').filter({ has: page.locator(`code:text-is("${fieldName}")`) });
    if (await field.count()) {
      page.once("dialog", dialog => dialog.accept());
      await field.getByRole("button", { name: "Delete field" }).click();
      await expect(field).toHaveCount(0);
    }

    await page.goto("/editor/types");
    const type = page.locator("li[id^='type-']").filter({ hasText: typeName });
    if (await type.count()) {
      page.once("dialog", dialog => dialog.accept());
      await type.getByRole("button", { name: "Archive content type" }).click();
      await expect(type).toHaveCount(0);
    }
  });

  const input = page => page.locator("#field-filter-person-input");
  const listbox = page => page.locator("#field-filter-person-listbox");
  const options = page => page.locator("#field-filter-person-listbox [role=option]");
  const hidden = page => page.locator("#field-filter-person-value");

  test("keyboard only: type, ArrowDown, Enter picks, Enter adds the condition", async ({ page }) => {
    await input(page).focus();
    await expect(listbox(page)).toBeVisible();
    await expect(input(page)).toHaveAttribute("aria-expanded", "true");

    await page.keyboard.type(ADMIN_EMAIL);
    await expect(options(page)).toHaveCount(1);
    const label = ((await options(page).first().textContent()) ?? "").trim();
    expect(label).not.toBe("");

    await page.keyboard.press("ArrowDown");
    await expect(options(page).first()).toHaveAttribute("aria-selected", "true");
    const optionId = await options(page).first().getAttribute("id");
    await expect(input(page)).toHaveAttribute("aria-activedescendant", optionId ?? "");

    // Enter picks; it does not add a condition while the list is open.
    await page.keyboard.press("Enter");
    await expect(listbox(page)).toHaveCount(0);
    await expect(input(page)).toHaveAttribute("aria-expanded", "false");
    await expect(input(page)).toHaveValue(label);
    await expect(hidden(page)).not.toHaveValue("");
    await expect(input(page)).toBeFocused();
    await expect(page.locator("#field-filter-chip-0")).toHaveCount(0);

    // Focus never left the input, so the list stays closed and Enter submits.
    await page.keyboard.press("Enter");
    await expect(page.locator("#field-filter-chip-0")).toContainText(`Owner is ${label}`);
    await expect(page).toHaveURL(/cf=/);
    await expect(input(page)).toHaveValue("");
  });

  test("a click picks without taking focus, and Enter then adds the condition", async ({ page }) => {
    await input(page).focus();
    await page.keyboard.type(ADMIN_EMAIL);
    await expect(options(page)).toHaveCount(1);
    const label = ((await options(page).first().textContent()) ?? "").trim();

    await options(page).first().click();
    await expect(listbox(page)).toHaveCount(0);
    await expect(input(page)).toHaveValue(label);
    await expect(input(page)).toBeFocused();

    await page.keyboard.press("Enter");
    await expect(page.locator("#field-filter-chip-0")).toContainText(`Owner is ${label}`);
  });

  test("Escape closes the list and nothing else", async ({ page }) => {
    await input(page).focus();
    await expect(listbox(page)).toBeVisible();

    await page.keyboard.press("Escape");
    await expect(listbox(page)).toHaveCount(0);
    await expect(input(page)).toHaveAttribute("aria-expanded", "false");
    await expect(page.locator("#field-filters")).toBeVisible();
    await expect(input(page)).toBeFocused();

    // ArrowDown opens it again.
    await page.keyboard.press("ArrowDown");
    await expect(listbox(page)).toBeVisible();
  });

  test("text that is not a pick is not sent: the browser asks for a person", async ({ page }) => {
    await input(page).focus();
    await page.keyboard.type("nobody by this name");
    await expect(page.locator("#field-filter-person-empty")).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(listbox(page)).toHaveCount(0);

    await page.keyboard.press("Enter");
    const message = await input(page).evaluate(el => /** @type {HTMLInputElement} */ (el).validationMessage);
    expect(message).toBe("Pick a person from the list");
    await expect(page.locator("#field-filter-chip-0")).toHaveCount(0);
    await expect(page).not.toHaveURL(/cf=/);
  });

  test("at 320 px the popup stays inside the viewport", async ({ page }) => {
    await page.setViewportSize({ width: 320, height: 720 });
    await input(page).scrollIntoViewIfNeeded();
    await input(page).focus();
    await expect(listbox(page)).toBeVisible();

    const box = await listbox(page).boundingBox();
    expect(box).not.toBeNull();
    if (!box) return;
    expect(box.x).toBeGreaterThanOrEqual(0);
    expect(box.x + box.width).toBeLessThanOrEqual(320);
  });
});
