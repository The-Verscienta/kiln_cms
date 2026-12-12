// @ts-check
//
// Site invitations, end to end (#2455). An admin invites an address that has
// no account from /editor/team; the invitee follows the emailed link, sets a
// password and signs in to the console. The LiveView tests cover each piece
// (`AddOrInvite`, `InviteLive`'s branches), but not the hand-offs between
// them that only a browser crosses: the invitation mail actually leaving
// through Oban's :mail queue, the link in it opening `InviteLive` on this
// host, the redirect to /sign-in carrying its flash through the auth layout,
// and the new password then working on the real sign-in form.
//
// The mail is read off the Swoosh mailbox config/e2e.exs mounts at
// /dev/mailbox (as comments_mention.spec.js does). The link in it is built for
// the invited tier's host (`ConsoleHost.tier_url/3`), which need not be the
// port this run serves on, so only its path is kept and opened against
// baseURL — in a fresh context, since the invitee is not the signed-in admin.
//
// Each run invites a new address, so the persistent database never offers an
// account or a pending invitation from an earlier run. The accepted account is
// left behind: an editor with a unique address that no other spec looks for.
const {
  test,
  expect,
  newGuardedContext,
  signInAsAdmin,
  waitForLiveConnected,
} = require("./fixtures");

test.describe("team invitations", () => {
  test("admin invites an address → the invitee sets a password from the mail → signs in to the console", async ({
    page,
    browser,
  }) => {
    // A mail-worker round-trip and a second session on top of the invite.
    test.slow();

    const stamp = String(Date.now());
    const email = `invitee-${stamp}@example.test`;
    const password = `Invited-${stamp}-pass`;

    await signInAsAdmin(page);
    await page.goto("/editor/team");

    const form = page.locator("#add-member-form");
    await form.locator('input[name="member[email]"]').fill(email);
    await form.locator('select[name="member[role]"]').selectOption("editor");
    await form.getByRole("button", { name: "Add or invite" }).click();

    // No account behind the address, so it is invited rather than added.
    await expect(page.locator("#flash-info")).toContainText(`Invitation sent to ${email}.`);
    const pending = page.locator("#team-invitations");
    await expect(pending.locator("#team-invitations-heading")).toContainText("Pending invitations");
    const row = pending.locator('li[id^="invitation-"]').filter({ hasText: email });
    await expect(row).toHaveCount(1);
    await expect(row).toContainText("Editor");

    // The invitation mail, delivered by the :mail queue's worker.
    /** @type {string | null} */
    let invitePath = null;
    await expect
      .poll(
        async () => {
          const res = await page.request.get("/dev/mailbox/json");
          if (!res.ok()) return null;
          const { data } = await res.json();
          const mail = data.find(m => m.to.some(to => to.includes(email)));
          const match = mail?.html_body?.match(/\/auth\/invite\/[^"'\s<]+/);
          invitePath = match ? match[0] : null;
          return invitePath;
        },
        { timeout: 20_000 },
      )
      .not.toBeNull();

    const { context, page: invitee } = await newGuardedContext(browser);
    try {
      await invitee.goto(/** @type {string} */ (invitePath));
      await expect(invitee.locator("#invite-valid")).toContainText("You've been invited to");
      await expect(invitee.locator("#invite-valid")).toContainText(email);

      const inviteForm = invitee.locator("#invite-form");
      await inviteForm.locator("#invite-name").fill(`E2E Invitee ${stamp}`);
      await inviteForm.locator("#invite-password").fill(password);
      await inviteForm.locator("#invite-password-confirmation").fill(password);
      await inviteForm.getByRole("button", { name: "Set up my account" }).click();

      // The page does not sign anyone in: it sends the invitee to /sign-in
      // with a flash saying the account is ready.
      await expect(invitee).toHaveURL(/\/sign-in$/);
      await expect(invitee.locator("#flash-info")).toContainText("Your account is ready");

      // The new password works. Not `signInAs`: that pins the landing to the
      // console overview, which is where a *platform* editor goes. A site
      // editor's platform tier is viewer, so `sign_in_destination/2` sends
      // them to /account; leaving /sign-in is what says the password worked.
      // The redirect was not a `goto`, so wait for the join here.
      await waitForLiveConnected(invitee);
      await invitee.fill('input[name="user[email]"]', email);
      await invitee.fill('input[name="user[password]"]', password);
      await invitee.getByRole("button", { name: /sign in/i }).click();
      await expect(invitee).not.toHaveURL(/\/sign-in/);

      // And the editor tier opens the console on this site.
      await invitee.goto("/editor/overview");
      await expect(invitee).toHaveURL("/editor/overview");
      await expect(invitee.locator("#overview-summary")).toBeVisible();
    } finally {
      await context.close();
    }

    // Accepted: the address is no longer pending on the admin's Team page.
    await page.reload();
    await expect(page.locator('li[id^="invitation-"]').filter({ hasText: email })).toHaveCount(0);
  });

  test("a made-up invitation link shows the no-longer-valid page", async ({ page }) => {
    await page.goto(`/auth/invite/not-a-token-${Date.now()}`);
    const invalid = page.locator("#invite-invalid");
    await expect(invalid).toContainText("This invitation is no longer valid");
    await expect(page.locator("#invite-form")).toHaveCount(0);
  });
});
