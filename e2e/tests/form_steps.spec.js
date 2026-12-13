// @ts-check
//
// Multi-step public forms (#2266). The builder adds a page break; the public
// page's form script then shows one step at a time: Next checks the step's
// own fields, focus moves to each step's heading, the progress line counts,
// Enter in an earlier step moves on instead of submitting, and a refused
// submission reopens the step with the error. With JavaScript off every step
// shows and the form posts once. Each step is scanned with axe.
//
// LiveViewTest covers the markup and the server
// (test/kiln_cms_web/controllers/form_steps_test.exs); only a browser runs
// the script.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");
const { AxeBuilder } = require("@axe-core/playwright");

const BLOCKING = new Set(["serious", "critical"]);

// A required text field, a page break, then a required email and a textarea.
async function steppedForm(page) {
  await signInAsAdmin(page);
  await page.goto("/editor/forms");
  await waitForLiveConnected(page);
  const slug = `e2e-steps-${Date.now()}`;
  await page.fill("#form-name", "E2E steps");
  await page.fill('input[name="form[slug]"]', slug);
  await page.locator('form[phx-submit="create_form"] button[type="submit"]').click();
  await expect(page).toHaveURL(/\/editor\/forms\/[0-9a-f-]{36}$/);
  await waitForLiveConnected(page);

  await page.locator('button[phx-click="add_field"][phx-value-type="string"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("string");
  await page.locator('input[type="checkbox"][name="field[required]"]').check();
  await expect(page.locator("#field-settings-status")).toContainText("Saved.");

  await page.locator("#add-page-break").click();
  await expect(page.locator("#fs-label")).toHaveValue("New step");
  await page.fill("#fs-label", "Contact details");
  await expect(page.locator("[id^=canvas-page-break-]")).toContainText("Contact details");

  await page.locator('button[phx-click="add_field"][phx-value-type="email"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("email");
  await page.locator('input[type="checkbox"][name="field[required]"]').check();
  await expect(page.locator("#field-settings-status")).toContainText("Saved.");

  await page.locator('button[phx-click="add_field"][phx-value-type="text"]').click();
  await expect(page.locator("#fs-name")).toHaveValue("text");

  return slug;
}

async function axe(page, label) {
  const { violations } = await new AxeBuilder({ page }).include("form.kiln-form").analyze();
  const blocking = violations.filter((v) => BLOCKING.has(v.impact ?? ""));
  expect(blocking.map((v) => `${label}: ${v.id} ${v.nodes.map((n) => n.target).join(", ")}`)).toEqual([]);
}

test("steps through with Next, Back and Enter, checking each step", async ({ page }) => {
  const slug = await steppedForm(page);
  const prefix = `kiln-form-${slug}`;

  await page.goto(`/forms/${slug}`);
  const form = page.locator("form.kiln-form");
  await expect(form).toHaveAttribute("data-kiln-steps-enhanced", "");

  const step1 = page.locator(`#${prefix}-step-1`);
  const step2 = page.locator(`#${prefix}-step-2`);
  const progress = page.locator(`#${prefix}-step-progress`);
  const next = page.locator("[data-kiln-step-next]");
  const back = page.locator("[data-kiln-step-back]");
  const submit = form.locator("button[type=submit]");

  await expect(step1).toBeVisible();
  await expect(step2).toBeHidden();
  await expect(progress).toHaveText("Step 1 of 2");
  await expect(back).toBeHidden();
  await expect(submit).toBeHidden();
  await axe(page, "step 1");

  // Next holds on an empty required field and points at it.
  await next.click();
  await expect(step1).toBeVisible();
  await expect(page.locator(`#${prefix}-string`)).toBeFocused();

  // Enter in an earlier step moves on, and focus lands on the heading.
  await page.fill(`#${prefix}-string`, "Ada");
  await page.press(`#${prefix}-string`, "Enter");
  await expect(step2).toBeVisible();
  await expect(step1).toBeHidden();
  await expect(page.locator(`#${prefix}-step-2-title`)).toBeFocused();
  await expect(page.locator(`#${prefix}-step-2-title`)).toHaveText("Contact details");
  await expect(progress).toHaveText("Step 2 of 2");
  await expect(submit).toBeVisible();
  await expect(next).toBeHidden();
  await axe(page, "step 2");

  // Enter in a textarea is a newline, not a step.
  await page.fill(`#${prefix}-text`, "line one");
  await page.press(`#${prefix}-text`, "Enter");
  await expect(page.locator(`#${prefix}-text`)).toHaveValue("line one\n");

  // Back keeps what was typed.
  await back.click();
  await expect(page.locator(`#${prefix}-step-1-title`)).toBeFocused();
  await expect(page.locator(`#${prefix}-string`)).toHaveValue("Ada");
  await next.click();

  await page.fill(`#${prefix}-email`, "ada@example.com");
  const posted = page.waitForRequest((r) => r.method() === "POST" && r.url().includes(`/forms/${slug}`));
  await submit.click();
  const body = (await posted).postData() || "";
  expect(body).toContain("string=Ada");
  expect(body).toContain("email=ada%40example.com");
  await expect(page.getByRole("heading", { name: /thank/i })).toBeVisible();
});

test("a refused submission opens the step with the error", async ({ page }) => {
  const slug = await steppedForm(page);
  const prefix = `kiln-form-${slug}`;

  await page.goto(`/forms/${slug}`);
  await page.fill(`#${prefix}-string`, "Ada");
  await page.locator("[data-kiln-step-next]").click();
  // An address the browser accepts and the server refuses.
  await page.fill(`#${prefix}-email`, "ada@example");
  await page.locator("form.kiln-form button[type=submit]").click();

  await expect(page.locator("[role=alert]")).toBeVisible();
  await expect(page.locator(`#${prefix}-step-2`)).toBeVisible();
  await expect(page.locator(`#${prefix}-step-1`)).toBeHidden();
  await expect(page.locator(`#${prefix}-email`)).toHaveValue("ada@example");
});

test("with JavaScript off every step shows and the form posts once", async ({ page, browser }) => {
  const slug = await steppedForm(page);
  const prefix = `kiln-form-${slug}`;

  const context = await browser.newContext({ javaScriptEnabled: false, baseURL: page.url().replace(/\/editor.*$/, "") });
  const visitor = await context.newPage();
  await visitor.goto(`/forms/${slug}`);

  await expect(visitor.locator(`#${prefix}-step-1`)).toBeVisible();
  await expect(visitor.locator(`#${prefix}-step-2`)).toBeVisible();
  await expect(visitor.locator("[data-kiln-step-nav]")).toBeHidden();

  await visitor.fill(`#${prefix}-string`, "Ada");
  await visitor.fill(`#${prefix}-email`, "ada@example.com");
  await visitor.locator("form.kiln-form button[type=submit]").click();
  await expect(visitor.getByRole("heading", { name: /thank/i })).toBeVisible();

  await context.close();
});
