// @ts-check
//
// Sections laid out as tabs, accordions and fieldsets in the Custom fields
// panel (#2280). What `FieldLayoutTest` cannot see, because it reads the
// server's render only: the arrow keys move between tabs (the shared
// `TabKeys` hook), a tab picked with a `JS` command stays picked across the
// patches typing brings, an input in an unselected tab still saves, a
// required field left empty in an unselected tab or a collapsed accordion is
// shown when the browser refuses the save over it
// (assets/js/reveal_invalid_field.js) rather than the Save button silently
// doing nothing, and half- and third-width fields stack below the `sm`
// breakpoint without the page scrolling sideways (#2654).
//
// It also runs in WebKit (the `webkit-field-layout` project in
// playwright.config.js, #2654).
const { test, expect, signInAsAdmin, newDraftContent, saveDraft, holdsAcross } = require("./fixtures");

test.describe("custom field layout", () => {
  /** @type {string} */
  let stamp;
  /** @type {string} */
  let name;

  test.beforeEach(async ({ page }) => {
    stamp = String(Date.now());
    name = `e2e_tabs_${stamp}`;
    await signInAsAdmin(page);
  });

  test.afterEach(async ({ page }) => {
    // The narrow-screen test shrinks the page; the clean-up below needs the
    // desktop layout's bulk actions.
    await page.setViewportSize({ width: 1280, height: 900 });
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
      page.once("dialog", dialog => dialog.accept());
      await type.getByRole("button", { name: "Archive content type" }).click();
      await expect(type).toHaveCount(0);
    }
  });

  /**
   * Add a text field to the type open in the fields admin.
   * @param {import("@playwright/test").Page} page
   * @param {string} label
   * @param {string} section
   * @param {{required?: boolean, width?: "full" | "half" | "third"}} [opts]
   */
  async function addField(page, label, section, { required = false, width = "full" } = {}) {
    const field = `${name}_${label.toLowerCase()}`;
    await page.fill('#new-field-form input[name="field_definition[label]"]', label);
    await page.fill('#new-field-form input[name="field_definition[name]"]', field);
    await page.fill('#new-field-form input[name="field_definition[section]"]', section);
    await page.selectOption('#new-field-form select[name="field_definition[width]"]', width);
    if (required) await page.check('#new-field-form input[type=checkbox][name="field_definition[required]"]');
    await page.locator("#new-field-form button[type=submit]").click();
    await expect(page.locator(`code:text-is("${field}")`)).toBeVisible();
  }

  /**
   * Lay a section of the type open in the fields admin out as `display`,
   * through the fields admin's Sections panel.
   * @param {import("@playwright/test").Page} page
   * @param {string} section
   * @param {"accordion" | "fieldset" | "tab"} display
   * @param {"auto" | "expanded" | "collapsed"} [initially] an accordion's
   *   starting state
   */
  async function layOut(page, section, display, initially) {
    // Scoped to this run's type: earlier runs leave archived types carrying
    // sections of the same names on the page.
    const row = page
      .locator(`[data-field-group="E2E Tabs ${stamp}"] [data-field-section]`)
      .filter({ hasText: section });
    await row.locator('select[name$="[display]"]').selectOption(display);
    await expect(row.locator('select[name$="[display]"]')).toHaveValue(display);
    if (initially) {
      await expect(row.locator('select[name$="[initially]"]')).toBeEnabled();
      await row.locator('select[name$="[initially]"]').selectOption(initially);
      await expect(row.locator('select[name$="[initially]"]')).toHaveValue(initially);
    }
  }

  /**
   * An empty dynamic type, left open in the fields admin.
   * @param {import("@playwright/test").Page} page
   */
  async function createEmptyType(page) {
    await page.goto("/editor/types");
    await page.fill('#new-type-form input[name="type_definition[label]"]', `E2E Tabs ${stamp}`);
    await page.fill('#new-type-form input[name="type_definition[plural_label]"]', `E2E Tabs ${stamp}s`);
    await page.fill('#new-type-form input[name="type_definition[name]"]', name);
    await page.locator("#new-type-form").getByRole("button", { name: "Create content type" }).click();
    await expect(page).toHaveURL(/\/editor\/fields\?type=def/);
  }

  /**
   * A dynamic type whose Identity and Dosing sections are tabs.
   * @param {import("@playwright/test").Page} page
   */
  async function createType(page) {
    await createEmptyType(page);
    await addField(page, "Latin", "Identity");
    await addField(page, "Notes", "Dosing");
    await layOut(page, "Identity", "tab");
    await layOut(page, "Dosing", "tab");
    return page.url();
  }

  test("arrow keys move between tabs, and the choice survives typing", async ({ page }) => {
    await createType(page);
    await newDraftContent(page, name);

    const identity = page.getByRole("tab", { name: "Identity" });
    const dosing = page.getByRole("tab", { name: "Dosing" });
    const identityPanel = page.getByRole("tabpanel", { name: "Identity" });
    const dosingPanel = page.getByRole("tabpanel", { name: "Dosing" });

    await expect(identity).toHaveAttribute("aria-selected", "true");
    await expect(identityPanel).toBeVisible();
    await expect(dosingPanel).toBeHidden();

    await identity.focus();
    await page.keyboard.press("ArrowRight");
    await expect(dosing).toBeFocused();
    await expect(dosing).toHaveAttribute("aria-selected", "true");
    await expect(dosing).toHaveAttribute("tabindex", "0");
    await expect(identity).toHaveAttribute("aria-selected", "false");
    await expect(identity).toHaveAttribute("tabindex", "-1");
    await expect(dosingPanel).toBeVisible();
    await expect(identityPanel).toBeHidden();

    // Wraps at the ends; Home and End jump there.
    await page.keyboard.press("ArrowRight");
    await expect(identity).toBeFocused();
    await expect(identity).toHaveAttribute("aria-selected", "true");
    await page.keyboard.press("End");
    await expect(dosing).toBeFocused();
    await page.keyboard.press("Home");
    await expect(identity).toBeFocused();
    await page.keyboard.press("ArrowLeft");
    await expect(dosing).toHaveAttribute("aria-selected", "true");

    // Every keystroke in the form is a patch of the panel; the tab stays picked.
    await page.locator(`#custom-field-${name}_notes`).pressSequentially("Twice a day");
    await page.locator('input[name$="[title]"]').pressSequentially("typing patches");
    await holdsAcross(
      page,
      async () => ({
        selected: await dosing.getAttribute("aria-selected"),
        shown: await dosingPanel.isVisible(),
        other: await identityPanel.isVisible(),
      }),
      { selected: "true", shown: true, other: false }
    );
  });

  test("an input in an unselected tab still saves", async ({ page }) => {
    await createType(page);
    await newDraftContent(page, name);

    await page.getByRole("tab", { name: "Dosing" }).click();
    await page.locator(`#custom-field-${name}_notes`).fill("With food");
    await page.getByRole("tab", { name: "Identity" }).click();
    await expect(page.locator(`#custom-field-${name}_notes`)).toBeHidden();

    await saveDraft(page, { title: `Tabs ${stamp}`, slug: `tabs-${stamp}` });
    await page.reload();
    await expect(page.locator(`#custom-field-${name}_notes`)).toHaveValue("With food");
  });

  test("a required field left empty in an unselected tab is shown on save", async ({ page }) => {
    const fieldsUrl = await createType(page);
    const id = await newDraftContent(page, name);
    await saveDraft(page, { title: `Tabs ${stamp}`, slug: `tabs-${stamp}` });

    // Required only once the record exists, so the draft could be created.
    await page.goto(fieldsUrl);
    await addField(page, "Dose", "Dosing", { required: true });
    await page.goto(`/editor/content/${name}/${id}`);

    const dosing = page.getByRole("tab", { name: "Dosing" });
    const dose = page.locator(`#custom-field-${name}_dose`);
    await expect(page.getByRole("tab", { name: "Identity" })).toHaveAttribute("aria-selected", "true");
    await expect(dose).toBeHidden();
    await expect(dose).toHaveJSProperty("required", true);

    // The browser refuses the save; its message needs the field on screen.
    await page.getByRole("button", { name: /^save draft$/i }).click();
    await expect(dosing).toHaveAttribute("aria-selected", "true");
    await expect(dose).toBeVisible();
    await expect(dose).toBeFocused();
    expect(await dose.evaluate(el => /** @type {HTMLInputElement} */ (el).validity.valueMissing)).toBe(true);

    // It stays shown through the patches typing brings, and then saves.
    await dose.pressSequentially("3 g");
    await holdsAcross(page, async () => await dose.isVisible(), true);
    await saveDraft(page, { title: `Tabs ${stamp}`, slug: `tabs-${stamp}` });
    await page.reload();
    await expect(page.locator(`#custom-field-${name}_dose`)).toHaveValue("3 g");
  });

  test("a required field left empty in a collapsed accordion is shown on save", async ({ page }) => {
    await createEmptyType(page);
    await addField(page, "Latin", "Identity");
    await addField(page, "Notes", "Dosing");
    await layOut(page, "Dosing", "accordion", "collapsed");
    const fieldsUrl = page.url();
    const id = await newDraftContent(page, name);
    await saveDraft(page, { title: `Accordion ${stamp}`, slug: `accordion-${stamp}` });

    // Required only once the record exists, so the draft could be created.
    await page.goto(fieldsUrl);
    await addField(page, "Dose", "Dosing", { required: true });
    await page.goto(`/editor/content/${name}/${id}`);

    const section = page.locator("[data-cf-section-toggle]").filter({ hasText: "Dosing" });
    const dose = page.locator(`#custom-field-${name}_dose`);
    await expect(section).toHaveAttribute("aria-expanded", "false");
    await expect(dose).toBeHidden();
    await expect(dose).toHaveJSProperty("required", true);

    // The browser refuses the save; its message needs the field on screen.
    await page.getByRole("button", { name: /^save draft$/i }).click();
    await expect(section).toHaveAttribute("aria-expanded", "true");
    await expect(dose).toBeVisible();
    await expect(dose).toBeFocused();
    expect(await dose.evaluate(el => /** @type {HTMLInputElement} */ (el).validity.valueMissing)).toBe(true);

    // It stays open through the patches typing brings, and then saves.
    await dose.pressSequentially("3 g");
    await holdsAcross(page, async () => await dose.isVisible(), true);
    await saveDraft(page, { title: `Accordion ${stamp}`, slug: `accordion-${stamp}` });
    await page.reload();
    await expect(page.locator(`#custom-field-${name}_dose`)).toHaveValue("3 g");
  });

  test("narrow fields stack on a phone and nothing scrolls sideways on a tablet", async ({ page }) => {
    // Half- and third-width fields in each layout: an accordion, a fieldset
    // and a tab.
    await createEmptyType(page);
    await addField(page, "Latin", "Identity", { width: "half" });
    await addField(page, "Common", "Identity", { width: "half" });
    await addField(page, "Dose", "Dosing", { width: "third" });
    await addField(page, "Route", "Dosing", { width: "third" });
    await addField(page, "Timing", "Dosing", { width: "third" });
    await addField(page, "Origin", "Sourcing", { width: "half" });
    await addField(page, "Grade", "Sourcing", { width: "third" });
    await layOut(page, "Identity", "accordion", "expanded");
    await layOut(page, "Dosing", "fieldset");
    await layOut(page, "Sourcing", "tab");
    await newDraftContent(page, name);

    const sections = {
      Identity: ["latin", "common"],
      Dosing: ["dose", "route", "timing"],
      Sourcing: ["origin", "grade"],
    };
    const cell = (/** @type {string} */ field) => page.locator(`#cf-cell-${name}_${field}`);

    /**
     * Neither a field grid nor the page is wider than its box. When the page
     * is, the failure names the elements that reach furthest past its edge.
     */
    async function expectNoSidewaysScroll() {
      const overflow = await page.evaluate(() => {
        const root = document.documentElement;
        const wide = (/** @type {Element} */ el) => el.scrollWidth > el.clientWidth + 1;
        const grids = [...document.querySelectorAll("[id^='cf-cell-']")].map(c => c.parentElement);
        const furthest = [...document.body.querySelectorAll("*")]
          .map(el => ({ el, right: Math.round(el.getBoundingClientRect().right) }))
          .filter(({ right }) => right > root.clientWidth + 1)
          .sort((a, b) => b.right - a.right)
          .slice(0, 8)
          .map(({ el, right }) => `${el.tagName.toLowerCase()}#${el.id}.${el.getAttribute("class")} ends at ${right}`);
        return {
          page: wide(root) ? { width: root.scrollWidth, fits: root.clientWidth, furthest } : null,
          grids: grids.filter(g => g && wide(g)).map(g => g?.firstElementChild?.id),
        };
      });
      expect(overflow).toEqual({ page: null, grids: [] });
    }

    /**
     * Put a box wider than any phone, which scrolls inside itself, at the top
     * of the content column and of the inspector rail. Whether the editor's
     * own text is wider than 375px depends on the platform's fonts (#3935:
     * Linux, not macOS), so this asks the same question everywhere: does the
     * layout hold the viewport whatever is in it?
     */
    async function widenColumns() {
      await page.evaluate(() => {
        const rail = document.getElementById("inspector-tabs")?.parentElement;
        for (const column of [rail, rail?.previousElementSibling]) {
          if (!column) throw new Error("no editor columns");
          const box = document.createElement("div");
          box.dataset.e2eWide = "";
          box.style.overflowX = "auto";
          const pre = document.createElement("pre");
          pre.textContent = "x".repeat(1500);
          box.appendChild(pre);
          column.prepend(box);
        }
      });
      await expect(page.locator("[data-e2e-wide]")).toHaveCount(2);
    }

    // Phone: below `sm` every cell takes the grid's full width, one per row.
    await page.setViewportSize({ width: 375, height: 812 });
    for (const [section, fields] of Object.entries(sections)) {
      await expect(cell(fields[0]), section).toBeVisible();
      const grid = await cell(fields[0]).locator("xpath=..").boundingBox();
      if (!grid) throw new Error(`no grid for ${section}`);
      let bottom = -Infinity;
      for (const field of fields) {
        const box = await cell(field).boundingBox();
        if (!box) throw new Error(`no box for ${field}`);
        expect(Math.abs(box.x - grid.x), `${field} starts at the grid's edge`).toBeLessThanOrEqual(1);
        expect(Math.abs(box.width - grid.width), `${field} takes the full row`).toBeLessThanOrEqual(1);
        expect(box.y, `${field} sits below the field before it`).toBeGreaterThanOrEqual(bottom);
        bottom = box.y + box.height;
      }
    }
    await expectNoSidewaysScroll();
    await widenColumns();
    await expectNoSidewaysScroll();
    await page.evaluate(() => document.querySelectorAll("[data-e2e-wide]").forEach(el => el.remove()));

    // Tablet: past `sm` the narrow fields share rows, and still fit.
    await page.setViewportSize({ width: 768, height: 1024 });
    for (const fields of Object.values(sections)) await expect(cell(fields[0])).toBeVisible();
    const latin = await cell("latin").boundingBox();
    const common = await cell("common").boundingBox();
    expect(Math.abs((latin?.y ?? 0) - (common?.y ?? -100)), "half-width fields share a row").toBeLessThanOrEqual(1);
    await expectNoSidewaysScroll();
  });
});
