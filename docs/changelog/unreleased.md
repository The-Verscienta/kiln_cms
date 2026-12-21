# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="visual-editing-locale-answers"></a>

- **`GET /api/visual-editing/:type/:slug` answers a request without `?locale=` differently (#3886).** It used to look only for the default locale's variant, so a post that existed only in French was a `404`. A request that names a locale finds the same variant as before, and so does one with a preview token, which names its own document.
  - **One readable variant, not in the default locale:** `200` with that variant; it was `404` `not_found`. A front end that took the `404` to mean "no preview in this language" now renders French on its English page. Send `?locale=` (`KilnBridge.fetchPreview(type, slug, locale)`), or compare the response's `locale` with the page's language.
  - **Several readable variants, none in the default locale:** still `404`, but the code is `ambiguous_locale` instead of `not_found`, with `source.parameter: "locale"`. Send `?locale=`.
  - **The default-locale variant is readable:** no change; it answers, however many others there are.
  - **The database is unreachable:** `503` `temporarily_unavailable` with `Retry-After: 2`; it was `404` `not_found`, which told a front end that the document was gone. This applies with or without a locale. Retry it.
  - Only variants the caller can read count, so an anonymous caller cannot tell from the answer that a draft exists in another language.
  - No migration and no setting. Rolling back restores the old answers. See [Which language you get](../visual-editing-bridge.md#which-language-you-get).

## Fixed

<a id="presentation-only-variant"></a>

- **The Presentation console opens a slug's only language version, and asks when there are several (#3886).** `/editor/presentation/:type/:slug` without `?locale=` looked only for the default locale's variant. A page that existed only in French said "No such content to edit.", though the in-context editor opened it. Both now follow one rule (`KilnCMSWeb.VariantLookup`): with one variant you can read, it opens, whatever its language.
  - **With several, it asks.** You go back to `/editor` with "This content exists in more than one language (en, fr). Add the one you want to the end of the Presentation address, for example ?locale=fr." Before, the default locale's variant opened. The variants of a document can share block ids, so a guess could save an edit into the wrong language. **Add `?locale=` to bookmarks and to links your front end builds.**
  - **A second site's own content types open.** The console looked types up without the site, so on another site's host a type defined only there was "No such content to edit."
  - **A database outage says so.** Presentation and the in-context editor now answer "Couldn't open this content just now. Please try again in a moment." instead of "No such content to edit."
  - See [Which language the console opens](../visual-editing-bridge.md#which-language-the-console-opens).

<a id="closed-form-rename-warning"></a>

- **Renaming an inactive form that has a closed message warns about the links it breaks (#3894).** Such a form answers at `/forms/<slug>` with its message (#2264), so changing its slug breaks links and embed code as it does for an active form. The save went only by whether the form was active, and said "Saved.".
  - The message now goes by whether the old address answered before the save. It names the new address only if that one answers afterwards: a save that also turns the form off, with no closed message, names only the old one.
  - An inactive form with no closed message had no public address, so its save still says "Saved.".
  - Kiln still leaves no redirect behind. Update the links before you change the slug of a form you have shared ([forms guide](../forms.md)).

<a id="indexnow-dropped-reasons"></a>

- **The IndexNow page's Dropped count gives both reasons a URL is dropped (#3895).** The count takes in URLs that waited more than a week and URLs whose host is no longer the site's, but the page said they all "waited more than a week". After a change of domain, that sent an admin looking for an engine that refused for a week.
  - It now reads "2 URLs were dropped: they waited more than a week, or their host is no longer this site's.", with a proper singular, in English, French and Spanish.
  - The page can't say which reason applies to which URL: one number is stored for both. What is counted has not changed, and there is no migration.
