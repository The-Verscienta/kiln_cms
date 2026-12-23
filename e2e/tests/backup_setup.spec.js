// @ts-check
//
// The backup setup page (/editor/backups/setup, part of #2231): an admin
// opens it, picks a schedule preset, keeps backups local for now, and reaches
// the first-backup step. Idempotent: each step is acted on only when it is
// still open, so a rerun against the same database (or one where an earlier
// run's cleanup didn't happen) passes too, and the schedule this run adds is
// deleted at the end.
//
// Two things it never does: click Back up now (the e2e server may have no
// pg_dump, and a real backup isn't this journey's to take), and assert the
// schedule step is done: config/e2e.exs turns the in-app scheduler off
// (backup_scheduler_cron: false), so a schedule can't fire there and the step
// rightly stays open.
const fs = require("fs");
const {test, expect, signInAsAdmin} = require("./fixtures");

const SETUP = "/editor/backups/setup";
const SCHEDULES = "/editor/backups/schedules";

async function scheduleIds(page) {
  await page.goto(SCHEDULES);
  // The list comes from a status read in the background; wait for it.
  await expect(page.locator("#schedule-status-pending")).toHaveCount(0);
  return page.locator("li[id^='backup-schedule-']").evaluateAll(els => els.map(el => el.id));
}

async function openSetup(page, query = "") {
  await page.goto(SETUP + query);
  await expect(page.locator("#setup-steps")).toBeVisible();
}

test("an admin walks through backup setup up to the first backup", async ({page}) => {
  await signInAsAdmin(page);

  const before = await scheduleIds(page);
  let added = [];
  let clicked = false;

  try {
    await openSetup(page);

    // The stepper: five steps, one of them current.
    await expect(page.locator("#setup-steps > li")).toHaveCount(5);
    await expect(page.locator("#setup-steps a[aria-current='step']")).toHaveCount(1);

    // Schedule: a preset, only while nothing is scheduled.
    await page.locator("#setup-step-schedule a").click();
    await expect(page.locator("#setup-panel")).toHaveAttribute("data-step", "schedule");

    const preset = page.locator("#setup-preset-daily");
    if ((await preset.isVisible()) && (await preset.isEnabled())) {
      await preset.click();
      clicked = true;
      // Record what the click added before asserting anything, so the
      // cleanup below always has it. The flash says the write landed; a
      // missing one fails the assertion further down, not this wait.
      const flashed = await page
        .getByText("Schedule added.")
        .waitFor({state: "visible"})
        .then(() => true)
        .catch(() => false);
      added = (await scheduleIds(page)).filter(id => !before.includes(id));

      expect(flashed).toBe(true);
      expect(added.length).toBe(1);
      // No second preset beside an enabled schedule.
      await openSetup(page, "?step=schedule");
      await expect(preset).toHaveCount(0);
    }

    // The scheduler is off here: the step says why rather than "done".
    await expect(page.locator("#setup-step-schedule")).not.toHaveAttribute("data-state", "done");
    await expect(page.locator("#setup-schedule [data-role=reason]")).toContainText(
      "KILN_BACKUP_SCHEDULER_CRON",
    );

    // Off-site: "Not now", when no destination is set up yet.
    await page.locator("#setup-step-destination a").click();
    await expect(page.locator("#setup-panel")).toHaveAttribute("data-step", "destination");

    const later = page.locator("#setup-offsite-later");
    if (await later.isVisible()) {
      await later.click();
      await expect(page).toHaveURL(/offsite=later/);
      await expect(page.locator("#setup-local-only")).toBeVisible();
      await expect(page.locator("#setup-step-destination")).toHaveAttribute(
        "data-state",
        "skipped",
      );
      await expect(page.locator("#setup-step-test")).toHaveAttribute("data-state", "skipped");
    }

    // The first backup's step, with its button. Never clicked.
    await page.locator("#setup-step-backup a").click();
    await expect(page.locator("#setup-panel")).toHaveAttribute("data-step", "backup");
    await expect(
      page.locator("#setup-backup-now, #setup-backup [data-role=done]").first(),
    ).toBeVisible();

    // A reload shows the same steps: nothing is kept but the URL.
    const states = await page
      .locator("#setup-steps > li")
      .evaluateAll(els => els.map(el => el.dataset.state));
    await page.reload();
    await expect(page.locator("#setup-steps")).toBeVisible();
    await expect
      .poll(() =>
        page.locator("#setup-steps > li").evaluateAll(els => els.map(el => el.dataset.state)),
      )
      .toEqual(states);

    // Skip setup leads to the Backups tab.
    await page.locator("#setup-skip").click();
    await expect(page).toHaveURL(/\/editor\/backups$/);
  } finally {
    // The preset was clicked but reading what it added failed: read again.
    if (clicked && added.length === 0) {
      added = (await scheduleIds(page)).filter(id => !before.includes(id));
    }

    for (const id of added) {
      await page.goto(SCHEDULES);
      const del = page.locator(`#${id} [data-role=delete]`);
      if ((await del.count()) === 0) continue;
      page.once("dialog", dialog => dialog.accept());
      await del.click();
      await expect(page.locator(`#${id}`)).toHaveCount(0);
    }
  }
});

// The backup key is shown once (#3824), so the two things only a browser can
// break are checked here: what Download saves, and that a tick for one key
// doesn't carry over to the next. config/e2e.exs says this node can encrypt,
// whatever OpenSSL it has: making a key doesn't need ML-KEM. Nothing is kept.
test("a generated backup key downloads whole, and each key needs its own tick", async ({page}) => {
  await signInAsAdmin(page);
  await openSetup(page, "?step=encryption");

  const text = page.locator("#setup-key-text");
  const box = page.locator("#setup-key-reveal input[type=checkbox]");

  await page.locator("#setup-generate-key").click();
  await expect(text).toBeVisible();
  const first = await text.inputValue();
  await box.check();

  await page.locator("#setup-generate-key").click();
  await expect(text).not.toHaveValue(first);
  await expect(box).not.toBeChecked();

  const second = await text.inputValue();
  expect(second).toContain("AGE-SECRET-KEY-PQ-1");
  const [download] = await Promise.all([
    page.waitForEvent("download"),
    page.locator("#setup-key-download").click(),
  ]);
  const keyId = await page.locator("#setup-key-reveal [data-role=key-id]").innerText();
  expect(download.suggestedFilename()).toBe(`kiln-backup-${keyId.trim()}.key`);
  expect(fs.readFileSync(await download.path(), "utf8")).toBe(second);

  await box.check();
  await page.locator("#setup-key-continue").click();
  await expect(text).toHaveCount(0);
  await expect(page.locator("#setup-encryption-next [data-role=key-id]")).toHaveText(keyId.trim());
});
