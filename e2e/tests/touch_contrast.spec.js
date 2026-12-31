// @ts-check
//
// Rendered checks for three rules in docs/design-language.md that a class-name
// scan can't see: touch target sizes under `pointer: coarse`, the pressed
// state, and `prefers-contrast: more`.
const { test, expect, signInAsAdmin, waitForLiveConnected } = require("./fixtures");

const FLOOR = 28;

/** Visible controls smaller than `floor` either way. A checkbox counts by its
 *  own box, a link only when it is not inline text. */
const undersized = (page, floor) =>
  page.evaluate((min) => {
    const controls = document.querySelectorAll(
      'button, summary, select, textarea, input:not([type="hidden"]), a[href]',
    );
    return [...controls]
      .filter((el) => el.checkVisibility({ opacityProperty: true, visibilityProperty: true }))
      .filter((el) => !el.closest(".sr-only"))
      // A link in running text is exempt, as in WCAG 2.5.8.
      .filter((el) => el.tagName !== "A" || getComputedStyle(el).display !== "inline")
      .map((el) => ({ el, box: el.getBoundingClientRect() }))
      .filter(({ box }) => box.width > 1 && box.height > 1)
      .filter(({ box }) => box.width < min - 0.5 || box.height < min - 0.5)
      .map(({ el, box }) => {
        const name = el.getAttribute("aria-label") || el.textContent?.trim() || el.id;
        return `${Math.round(box.width)}x${Math.round(box.height)} ${name}`;
      });
  }, floor);

// The seeded post, which has a rich-text block. By name: other specs leave
// newer documents at the top of the list.
const openSeededPost = async (page) => {
  await page.goto("/editor?q=Hello%2C+World");
  await page.getByRole("link", { name: "Hello, World", exact: true }).click();
  await expect(page.locator("[data-toolbar] .btn").first()).toBeVisible();
};

test.describe("on a touch screen", () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });

  test("controls are big enough to tap and nothing overflows", async ({ page }) => {
    await page.goto("/sign-in");
    expect(await undersized(page, FLOOR), "sign-in").toEqual([]);

    await signInAsAdmin(page);
    const overflow = () =>
      page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);

    for (const path of ["/editor", "/media", "/editor/settings", "/editor/backups"]) {
      await page.goto(path);
      await waitForLiveConnected(page);
      expect(await page.locator("button").count(), path).toBeGreaterThan(0);
      expect(await undersized(page, FLOOR), path).toEqual([]);
      expect(await overflow(), path).toBeLessThanOrEqual(0);
    }

    await openSeededPost(page);
    expect(await undersized(page, FLOOR), "editor").toEqual([]);
    expect(await overflow(), "editor").toBeLessThanOrEqual(0);
    const save = await page.locator(".btn-primary").first().boundingBox();
    expect(save?.height).toBeGreaterThanOrEqual(44);
  });
});

test("a mouse layout keeps the compact sizes", async ({ page }) => {
  await signInAsAdmin(page);
  await openSeededPost(page);
  const bold = await page.locator("[data-toolbar] .btn").first().boundingBox();
  expect(bold?.height).toBeLessThan(FLOOR);
});

test("a pressed button looks pressed", async ({ page }) => {
  await signInAsAdmin(page);
  await page.goto("/editor");
  const button = page.locator(".btn-primary").first();
  const shadow = () => button.evaluate((el) => getComputedStyle(el).boxShadow);
  await button.hover();
  const before = await shadow();
  expect(before).not.toContain("inset");
  await page.mouse.down();
  expect(await shadow()).toContain("inset");
  // Let go elsewhere, so the button's own action never runs.
  await page.mouse.move(700, 880);
  await page.mouse.up();
});

for (const colorScheme of /** @type {const} */ (["light", "dark"])) {
  test(`Increase Contrast strengthens text and borders (${colorScheme})`, async ({ page }) => {
    await page.emulateMedia({ colorScheme });
    await signInAsAdmin(page);
    await page.goto("/editor");
    const read = () =>
      page.evaluate(() => {
        const css = (/** @type {string} */ s) => getComputedStyle(document.querySelector(s));
        return {
          utility: css("main .text-base-content\\/70").color,
          kit: css(".stat-label").color,
          border: css(".stat:not([aria-current])").borderTopColor,
          body: css("body").color,
        };
      });
    const normal = await read();
    expect(normal.utility).not.toBe(normal.body);
    await page.emulateMedia({ colorScheme, contrast: "more" });
    await expect.poll(async () => (await read()).utility).toBe(normal.body);
    await expect.poll(async () => (await read()).border).not.toBe(normal.border);
    expect((await read()).kit).not.toBe(normal.kit);
  });
}
