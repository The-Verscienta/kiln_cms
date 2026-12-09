# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Breaking

<a id="delete-takes-no-attributes"></a>

- **Trashing content takes no content attributes, so GraphQL's `deletePage(id:)`, `deletePost(id:)`, `deleteEntry(id:)` and each generated type's `delete<Type>(id:)` need no `input` (#3579).** The `:destroy` action declared no `accept`, so it inherited the content resource's `default_accept`: the 17 attributes `:update` takes. AshArchival turns that destroy into an `UPDATE` that sets `archived_at`, so every value sent was written onto the row as it was trashed, past everything `:update` attaches (the optimistic lock, `SlugAvailable`, `PathAliasValid`, `SeoUrls`, `RecordSlugRedirect`, the search text), and came back with the row on restore. GraphQL derived the delete input from those attributes, so it *required* `title` and `slug` (and `typeDefinitionId` for an entry): a client that only wanted to trash a record had to send its current values.
  - **Now.** `:destroy` has `accept []`. The GraphQL input holds only the optional `expectedLockVersion`, so `input` can be left out. A query that still names an attribute fails GraphQL validation (`Argument "input" has invalid value … In field "title": Unknown field.`) and trashes nothing; a code-interface call that names one is refused with `NoSuchInput`. JSON:API `DELETE` never passed attributes to the action and is unchanged.
  - **Why a minor release.** [ADR 0084](../decisions/0084-a-minor-release-may-tighten-a-documented-write-when-the-old-input-corrupted-data-or-bypassed-review.md): the old input changed content with none of the checks an edit runs. Only admins can trash, and they can write those fields through `update*`, so nothing was exposed that an admin could not already change; the bug was the shape of the API and unchecked writes.
  - **What to do.** Drop `input` from delete mutations, or keep only `expectedLockVersion` in it. To change a record and trash it, update it first.
  - **Before and after.**

    ```graphql
    # Before: the input was required, and its attributes were written.
    mutation ($id: ID!, $input: DeletePageInput!) {
      deletePage(id: $id, input: $input) { result { id } errors { message } }
    }
    # variables: {"id": "…", "input": {"title": "About", "slug": "about"}}

    # After: the id alone.
    mutation ($id: ID!) {
      deletePage(id: $id) { result { id } errors { message } }
    }
    ```

## Changed

<a id="dependency-refresh-2026-12"></a>

- **Dependency refresh: every dependency that can move does (#3723).** A full audit of the core, the plugin SDK, the Elixir and JS clients, the e2e suite and the two examples.
  - **What moved.** All in-range Elixir updates (65 packages, among them `ash_oban` 0.10, `ash_state_machine` 0.3, `ash_ai` 1.5, `absinthe` 1.14, `ecto`/`ecto_sql` 3.15, `postgrex` 0.23, `bandit` 1.15, `vix` 0.44), and these major or out-of-range bumps: `sentry` 14.1, `peep` 6.0, `image` 1.0, `y_ex` 0.14, `phoenix_live_dashboard` 0.9, `dns_cluster` 0.3, `makeup_html` 1.0. The JS client moves to ESLint 10 and TypeScript 6.0, the Astro example to TypeScript 6.0, the e2e suite to Playwright 1.65; TipTap, Yjs and everything else within range. The plugin SDK, `kiln_client` and the Phoenix showcase locks are refreshed too.
  - **The ML stack (`KILN_ML=1`) no longer needs `override: true` on Nx and EXLA.** `image` 1.0 accepts Nx 1.x and no longer depends on EXLA. The versions are unchanged.
  - **GraphQL schema export.** `absinthe` 1.14 prints default values in the SDL, so `docs/api/schema.graphql` now shows `order: SortOrder = ASC` on every sort input and `limit: Int = 25` on the list queries. The server applied those defaults before; a client generated from the file may now carry them as defaults too.
  - **Prometheus labels.** `peep` 6 exports the bounds of its default exponential buckets without rounding: `le="1.222222"` is now `le="1.2222222222222223"`. A query or alert that selects one bucket by its label string must use the new string. `histogram_quantile` and rates over the whole histogram are unaffected, but a window that spans the deploy sees two sets of series.
  - **Sentry.** `sentry` 14 removes `:enable_logs` and `:enable_metrics`; Kiln set neither and calls no `Sentry.Metrics`, so nothing new is sent. Its scrubber now writes `[Filtered]` for redacted values and adopts Sentry's data-collection denylist.
  - **Images.** `image` 1.0 renamed `Image.flatten/2`'s `:background_color` option to `:background` and ignores a key it does not know, so a transparent upload rendered as JPEG would have been flattened onto black. `KilnCMS.ImageProcessor` passes `:background`, and the existing derivative test caught it.
  - **Held, and why.** `bcrypt_elixir` 4: `ash_authentication` still requires `~> 3.0`. `gettext` 1.1: `cinder` requires `~> 1.0.0`. `zoi`, `llm_db` and `ex_hash_ring`: their parents (`req_llm`, `cachex`) pin them. EXLA 1.1 (with Nx 1.1, `xla` 0.11, `fine` 0.2 and `lazy_html` 0.1.14+): it builds with clang, but `xla` 0.11's headers do not compile with GCC, which CI, the release image and overlay deploys use; the `fine` pin and the `lazy_html` cap from #2213 stay until an EXLA release does. TypeScript 7: `typescript-eslint` supports up to 6.0. `@types/node` 26: CI and the image run Node 22.
  - **Upgrade.** No migration, config or API change. Rolling the pin back is safe.

<a id="security-md-warnings-fail"></a>

- **A Markdown warning in `.github/SECURITY.md` stops the security-page publisher (#3603).** `scripts/publish_security.exs` renders SECURITY.md as the policy part of kilncms.dev/security. earmark_parser reports problems such as an unclosed code fence or a stray bracket as warnings and renders anyway, and the publisher used to print those warnings and carry on, so a broken policy could reach the page a reporter reads to learn how to disclose. Now any warning in that file raises, naming the file, line and message, and the run exits non-zero. That covers the dry run the required `docs` CI job runs on every pull request and the real publish, and a GitHub outage that downgrades the advisory fetch to a notice doesn't excuse it.
  - **Still lenient.** Advisory descriptions, guides and release notes go through the same parser and still only log their warnings: an advisory is written in GitHub's advisory form, which no pull request can fix, and one bad advisory shouldn't hold back the policy page and every other notice.
  - **If CI turns red on it.** Fix the Markdown at the line the message names. The current SECURITY.md renders with no warnings.

## Fixed

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.

<a id="audiences-save-keeps-later-changes"></a>

- **An audiences save on the Accounts page writes only the boxes the admin changed (#3394).** The panel posted the boxes it showed and `SiteAudiences.set/4` stored exactly that set, so anything written to the membership after the page rendered was overwritten: a second admin's save, a billing recompute, an approval.
  - Each box now has a hidden `shown_<audience>` twin recording what it showed. The save sends the difference (`SiteAudiences.change/5`) to a new `OrgMembership` action, `:change_audiences`, which locks the account's row, then re-reads the membership `FOR UPDATE`, and adds and removes on the row as it stands. Its session eviction is sent after the commit. A save that changes nothing writes nothing ("No audiences changed."); an account with no membership on the site still gets one on the first save.
  - A payload without the `shown_*` keys (a page loaded before the upgrade) is refused with an "out of date" error and the panel reloads with the stored audiences.
  - Like every membership write, `:change_audiences` is a standing platform admin's alone: site admins, temporary platform admins, the account itself and system actors are refused (`docs/policy-matrix.md`). The code interface is `Accounts.change_membership_audiences/3`.
  - Billing's recompute (`KilnCMS.Billing.Entitlements`) now reads the account's memberships `FOR UPDATE`, in id order, after the account's row, so it and a console save take turns on a row instead of writing over each other.
  - `SiteAudiences.set/4`, which writes an exact set, is unchanged for remote-console use.

## Security

<a id="libvips-untrusted-loaders"></a>

- **Image processing blocks libvips' untrusted loaders for the whole VM (#3728).**
  - **What.** libvips marks the loaders it has not fuzzed as untrusted: in the libvips `vix` bundles, SVG, CSV, raw and libvips' own `.v` format; in a libvips built with more, ImageMagick, MATLAB, FITS and others. `KilnCMS.Application` now calls `Vix.Vips.block_untrusted_set(true)` before any child starts, and the Docker image also exports `VIPS_BLOCK_UNTRUSTED=1` so the block is in place from the moment libvips loads.
  - **Why.** libvips picks a loader by sniffing the bytes, not by the file name, so `Image.open/1` handed an upload to whichever loader claimed it before `KilnCMS.ImageProcessor.validate_upload/1` checked the format against JPEG, PNG, WebP and GIF. The `:image` application used to set `VIPS_BLOCK_UNTRUSTED` from Elixir at startup, but libvips reads it only when it initializes, which had already happened; `image` 1.0 stopped setting it and says so. Nothing Kiln accepts needs an untrusted loader: uploads are JPEG, PNG, WebP and GIF (animated included), app icons PNG and JPEG, and every derivative is written, not loaded, as WebP or AVIF.
  - **No opt-out.** There is no setting to unblock them. Kiln has no feature that needs one, and a plugin that wants to read SVG should rasterize it some other way.
  - **Boot check.** On libvips older than 8.13, which cannot block them, the application refuses to boot and says why. `vix`'s precompiled libvips, which the Docker image and a default build use, is 8.18.
  - **Static analysis.** `sobelow` moves from 0.14 to 0.19. Each of the 43 findings its new checks raised was reviewed and is either annotated with the reason it does not apply or, for two `raw/1` calls in templates, moved into a helper so the annotation can name one call. Two files whose skip comments carried trailing prose could not be parsed by sobelow and were silently left out of every scan; the comments are fixed and both files are scanned again. The presentation console's inline rich-text region now renders through `KilnCMS.HTMLSanitizer`, as delivery does.
  - **Upgrade.** Nothing to do. Rolling the pin back is safe.
