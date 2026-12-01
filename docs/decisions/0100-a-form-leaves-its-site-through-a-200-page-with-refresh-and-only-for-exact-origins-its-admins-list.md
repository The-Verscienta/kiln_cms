# 0100. A form leaves its site through a 200 page with `Refresh`, and only for exact origins its admins list

- **Status** — accepted (2026-12-01).
- **References** — Part of
  [#2264](https://github.com/The-Verscienta/kiln_cms/issues/2264) (owner
  decisions of 2026-12-01 on the site list, the Back button and redirect
  chains); [#3549](https://github.com/The-Verscienta/kiln_cms/pull/3549); `KilnCMS.Forms.Redirect`, `KilnCMS.CMS.SiteFormRedirects`,
  `KilnCMS.CMS.Changes.NormalizeFormRedirect`, `KilnCMSWeb.FormController`,
  `KilnCMSWeb.FormHTML.continue/1`.
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added ([long form](../changelog/unreleased.md#form-redirects)) and
  Upgrade notes
  ([long form](../changelog/unreleased.md#form-redirects-upgrade)).

## The problem

After a visitor submits a form, its admin may want to send them to a page on
this site or another one. There are three problems:

- **A redirect can become an open redirect**, sending visitors wherever an
  attacker chooses. A public form must never let a visitor choose the address.
- **Form pages use `form-action 'self'`.** Chromium also applies it to the
  redirects that follow a form submission, so it can block a redirect to
  another site.
- **The entry is already saved.** If checking the redirect gave an error
  page, the visitor might send the form again.

## What the browsers did

There were two kinds of test. Neither covered real Safari, HTTPS, custom
domains, a slow destination or Firefox on macOS.

**A small copy of Kiln's form setup.** It used the pages' security policy with
two local HTTP origins, and JavaScript was off. It didn't run Kiln's pages. The
browsers were headless Chromium 149.0.7827.55, WebKit 26.5, and Firefox 151 on
Linux.

| Test | Chromium | WebKit | Firefox |
| --- | --- | --- | --- |
| A `303` to another origin | Blocked by `form-action 'self'` | Followed | Followed |
| A `200` page with `Refresh: 0` to another origin | Worked; no referrer. Back showed the form, with no second submission | Same | Same |
| Back after using the page's link, with `no-store` | An error page (`ERR_CACHE_MISS`) | A second submission | An error page (`NS_ERROR_DOCUMENT_NOT_CACHED`) |
| Back after using the page's link, with `max-age=0, private, must-revalidate` | The success page, with no second submission | A second submission | The success page, with no second submission |
| A `303` to a page on this site, which then redirects to another origin | Blocked: the form was sent once, and the visitor stayed on the form | Followed | Not tested |

**Kiln's real pages.** They were tested in headless Chromium 149.0.7827.55,
WebKit 26.5 and Firefox 151 (on Linux, in CI), with JavaScript off, over
local HTTP. All three met the Back rule below.

- **After an automatic redirect**, Back went to the form, and no second entry
  was stored.
- **After Continue**, the first Back went to the other site once more, and the
  second Back showed the form. To keep the page open so that **Continue**
  could be used, the test made the automatic move fail with a `204`. The
  success page for a form without a redirect doesn't send visitors away
  again.
- **After leaving the success page, Back stored a second entry in WebKit.**
  This happened after **Continue** on Kiln's own page and in an embed, and
  also without a redirect. Playwright may skip a confirmation that Safari
  shows, so Safari may behave differently.

None of this shows that a form can be sent only once.

## Decision

**On Kiln's own page, visitors leave for another origin from a `200` page.**
This includes other sites and any of this site's hosts that didn't serve the
form. The page has the success message, a **Continue** link and the exact
address. Its `Refresh: 0` header starts a separate page load, not a redirect
of the form submission. It needs no JavaScript and leaves `form-action 'self'`
unchanged. Every browser gets the same page. `refresh_header/1` checks the
address again when it builds the header. The page sends no referrer. A listed
address always uses this page, even if it's another of this site's hosts and
that host served the form.

**That page doesn't send `no-store`**, which made Back show an error page in
Chromium and Firefox. It uses Plug's default,
`max-age=0, private, must-revalidate`. `private` still stops shared caches
from storing the response.

**Paths keep the `303`**, which does send `no-store`. So does a full address
on the site's main address, if its host and port are where the form was
served. If the page there redirects to another origin, Chromium may block
it, as it did in the small copy. Admins are warned to enter the final address
in full instead, and to list its site unless it's this site's main address.

**The extra trip after Back is accepted, but only from the Continue page.**
The first Back may go to the other site once more. The second must show the
form. No press of Back may store more entries than it does on today's success
page. A worse result in any browser, including Firefox, needs a new decision.

**Each site's admins list its exact origins, with no operator setting.**
`KilnCMS.CMS.SiteFormRedirects` holds up to 16 origins. Each is an exact
scheme, host and port. An empty list means this site only. The list affects
only that site's visitors, so that site's admins decide. Site admins manage
the list, and the `:forms` system actor can only read it. Security log events
don't include it.

**Kiln checks again after the entry is stored.** On save,
`Redirect.for_save/2` runs after Kiln checks that the person may change the
form. Otherwise, someone without permission could use its answer to learn
which sites are listed. After a submission, `Redirect.after_submission/3`
reads the form again, and the list too if it needs it. Then it makes the same
checks. A stored value that doesn't exactly match its checked form is never
used, so JSON returns exactly the text Kiln checked. If the redirect check
fails, the entry stays stored, the visitor sees the normal success message,
and a warning is logged without answers or the URL. Errors outside the
redirect check aren't covered. A list that can't be read is never treated as
empty.

**A full address on this site stays a full address.** One site can have
several hosts, and a path opens on whichever one the visitor is using. The
main address needs no listing, but its path must still pass the path checks.
The address comes only from a loaded organization whose ID matches the
form's. Kiln never uses just an ID, because `Tenant.base_url/1` returns the
default site's address for an ID it doesn't know. If this site's main address
changes, Kiln stops using redirects to the old one unless it's listed. The
form builder says so, and visitors see the success message.

**Embeds and JSON never move by themselves.** An embed shows a link that
opens in the top window. It also shows the address as text, because a
sandboxed frame can block the link. An app using JSON decides whether to
follow the address. A path belongs to the site showing the form, and the app
checks a full address against its own list.

## Rejected

- **A `303` to another origin.** Chromium blocked it in the small copy.
- **Loosening `form-action`.** That would let a form page submit to other
  sites just so that a redirect could work.
- **Only a Continue link, or a redirect that needs JavaScript.** The first
  adds a step for everyone. The second doesn't work with JavaScript off.
  `Refresh` worked in all three browsers in the small copy.
- **Different responses for different browsers.** Browser detection would
  mean more versions to test, and one might be wrong.
- **`no-store` on the Continue page.** It made Back show an error page in
  Chromium and Firefox.
- **Using the Continue page for paths too.** That avoids the blocked redirect
  chain in the small copy, but the extra trip after Back could then affect
  paths as well.
- **A success page with its own URL: POST, then a `303`, then a GET.** This
  may reduce repeat submissions, but it would change every form and needs its
  own design.
- **Wildcards, or matching part of a host.** They would allow sites the admin
  didn't choose.
- **An operator list, limit or environment variable.** A shared list would
  either include every site's partners or stop admins from making their own
  choice. The cost is that nothing limits an admin's choice, or someone using
  an admin's account.
- **Checking only on save.** A site removed from the list, or a changed main
  address, would still be used.
- **An error page when the check fails.** The entry is already stored, and an
  error would invite the visitor to send it again.
- **Saving a full address on this site as a path.** It would lose its host,
  and could open the wrong page on a site with several hosts.

## Consequences

- Kiln can't control a listed site, including its own redirects. Removing a
  site stops new redirects from the next check, but can't change a page
  already shown.
- A full address on a listed host that also belongs to this site is treated
  as another site. Kiln doesn't check whether it's the form's own submission
  address.
- Some valid URLs are refused, including any with an encoded slash, even in a
  query: `?next=/page` works, but `?next=%2Fpage` doesn't.
- International (Punycode) host names weren't compared with real browsers.
- Duplicate entries are still possible. Don't use a redirect to limit how
  often someone can send a form.
