// @ts-check
//
// Rendered text contrast on public pages, in both themes (#2394).
//
// test/kiln_cms_web/muted_text_contrast_test.exs guards the class names a
// template uses (#2163). It cannot see what a browser paints: colours defined
// in CSS, translucent surfaces stacked over each other, or markup from
// plugins and block content. axe-core's `color-contrast` rule measures the
// rendered result, which is how #2163 was found.
//
// A serious or critical violation fails the spec, unless it is in `KNOWN`.
// `KNOWN` is a ratchet: an entry that no longer occurs also fails, so fixing
// one means deleting its line. Add to it only with a reason and an issue.
const { test, expect } = require("./fixtures");
const { AxeBuilder } = require("@axe-core/playwright");

const PAGES = ["/", "/search", "/developers", "/blog"];

// `${theme} ${path} ${css selector}` for violations already known. Keep it
// empty when you can.
const KNOWN = new Set([]);

const BLOCKING = new Set(["serious", "critical"]);

for (const theme of ["light", "dark"]) {
  test.describe(`public pages, ${theme} theme`, () => {
    // A visitor without a stored choice gets the system theme, so emulating
    // the system setting is the visitor's experience.
    test.use({ colorScheme: theme });

    for (const path of PAGES) {
      test(`${path} has no serious contrast violation`, async ({ page }) => {
        const response = await page.goto(path);
        expect(response?.status(), `GET ${path}`).toBe(200);
        await expect(page.locator("html")).toHaveAttribute("data-theme", theme);
        // Webfonts change glyph metrics, and axe samples what is painted.
        await page.evaluate(() => document.fonts.ready);

        const { violations, passes, incomplete } = await new AxeBuilder({ page })
          .withRules(["color-contrast"])
          .analyze();

        // A page axe measured nothing on would pass vacuously.
        const measured = [...passes, ...violations, ...incomplete].reduce(
          (n, r) => n + r.nodes.length,
          0,
        );
        expect(measured, `axe measured no text on ${path}`).toBeGreaterThan(0);

        const found = violations
          .filter((v) => BLOCKING.has(v.impact ?? ""))
          .flatMap((v) =>
            v.nodes.map((node) => ({
              key: `${theme} ${path} ${node.target.join(" ")}`,
              summary: node.failureSummary?.split("\n").slice(1).join(" ").trim(),
              html: node.html.slice(0, 160),
            })),
          );

        const unknown = found.filter((f) => !KNOWN.has(f.key));
        const stale = [...KNOWN].filter(
          (key) => key.startsWith(`${theme} ${path} `) && !found.some((f) => f.key === key),
        );

        expect(
          unknown.map((f) => `${f.key}\n    ${f.summary}\n    ${f.html}`),
          "contrast below WCAG AA (fix it, or add the key to KNOWN with an issue)",
        ).toEqual([]);
        expect(stale, "KNOWN entries that no longer occur: delete them").toEqual([]);
      });
    }
  });
}

// The check itself: axe runs under the public pages' CSP and flags text that
// fails. Without this, a broken injection would look like a clean page.
test("axe flags low-contrast text on a public page", async ({ page }) => {
  await page.goto("/blog");
  await page.evaluate(() => {
    const p = document.createElement("p");
    p.id = "e2e-low-contrast";
    p.textContent = "Barely there";
    p.style.cssText = "color:#bbbbbb;background:#ffffff;font-size:14px";
    document.body.prepend(p);
  });

  const { violations } = await new AxeBuilder({ page })
    .withRules(["color-contrast"])
    .analyze();

  const targets = violations.flatMap((v) => v.nodes.map((n) => n.target.join(" ")));
  expect(targets).toContain("#e2e-low-contrast");
});
