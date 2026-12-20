# 0119. A consumer's page is verified only by a revision marker it shows, and a missing marker is never proof

- **Status**: accepted (2026-12-20)
- **References**: [#3951](https://github.com/The-Verscienta/kiln_cms/issues/3951);
  [ADR 0060](0060-an-artifact-change-bumps-format-version-only-when-every-existing-document-needs-it.md)
  (`updated_at` in the `json` artifact),
  [ADR 0074](0074-a-state-transition-is-a-compare-and-swap-on-its-from-states-and-a-triggers-action-filters-on-the-triggers-where.md)
  (the compare-and-swap writes).
- **Changelog**: the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Added.

## The problem

Kiln knew when a consumer **acknowledged** a publish or a withdrawal
(`KilnCMS.Propagation`). It did not know whether the page changed. A receiver can
answer 200 and keep serving a cached page, a build can fail an hour later, and
an editor who retracted a dosage has nothing to show but "the webhook was
delivered".

So Kiln looks at the page. The question is what it may conclude. The two
mistakes are not equal: a wrong "not yet" costs someone a look at a page, while
a wrong "verified" tells an editor that a correction or a retraction landed when
it did not, and puts that in an audit record.

## Decision

**1. Only a marker that names the document proves a publish or an edit.** The
page carries `<meta name="kiln-revision" content="<document id>@<updated_at>">`,
copied from the response it was rendered from. `KilnCMS.Readback.Judge` verifies
it when the id is this document's and the revision is at least the expected one.
At least, never equal, because an artifact can be later than the webhook that
announced it. A revision newer than the document's own is refused, since Kiln
never issued it.

**2. A missing marker proves nothing, for a withdrawal least of all.** It is
recorded as `unsupported`. "The marker is gone" is not offered as a withdrawal
condition: a site that never added one would pass every time.

**3. A withdrawal is proved in the way that was agreed.** The admin who
approves the address chooses one of two: the page answers 404 or 410, or it
stays and carries `<document id>@withdrawn`. The other one is not accepted
instead.

**4. A 404 counts only where the document was last seen, and only twice.** A
mistyped address answers 404 as well. So `KilnCMS.Readback.proven?/1` asks for an
earlier check that saw this document at this exact address, with nothing learned
since that contradicts it: a 404, a redirect or a page without its marker while
the document was live takes the proof away, and so does a move to another
address. An error that says nothing about the page (a timeout, a 5xx, a 401, 403
or 429) does not. The two looks are at least 30 seconds apart, so one bad answer
during a deploy is not a withdrawal. The nightly prune keeps the checks this
rule reads, however old.

**5. A revision that can't be told from an earlier one is not verified.** When a
clock stepped back, the page from before would pass for the page from after. The
check is then capped at `unsupported`.

**6. The record claims one request.** "Kiln requested this page at 14:02 and it
showed the expected revision", never that readers saw it. The time taken is a
range between two looks, and a check that was not verified has no time at all,
rather than the two-hour limit.

**7. Saving the address is the approval, and it covers what was on the
screen.** An update is refused when the stored address, condition or switch is
not the one the admin was shown (`Changes.ReadbackTargetUnchanged`). Switching
off approves nothing and always works.

## What it costs

The consuming site has to add a tag, and one that doesn't gets **Can't tell**
for everything. That is the honest answer, and it can't be mistaken for a pass.

A change that doesn't move `updated_at`, such as an edit to an embedded fragment
or a changed setting, has no revision to look for, so it isn't checked.

A document withdrawn before any check saw its page stays unproven under the 404
condition. A site that needs proof of every withdrawal can agree on the
withdrawn marker instead.

The marker is the consumer's statement, not evidence against a dishonest one.

## Rejected

- **Treating a 2xx, or a page that answers 200, as verified.** That is the gap
  this closes.
- **Treating a missing marker as withdrawn.** See 2.
- **Accepting any 404.** One wrong address would verify every withdrawal of a
  content type.
- **Comparing the page's text or a hash of it.** Themes, cookie banners and
  personalization change the HTML with no change of content.
- **A response header as the marker.** Middleware can put a fresh header on a
  stale cached body.
- **Letting the consumer report its own state.** That is a second
  acknowledgement, and the first one is what wasn't enough.
- **Exact revision matching.** A newer edit would read as stale.
- **Following redirects.** The page reached is not the address that was
  approved.
- **More columns on `Propagation`.** It has one record per publish or
  withdrawal and none for an edit, and its published numbers would change
  meaning.
- **Counting unresolved checks at the time limit.** It invents a latency.
