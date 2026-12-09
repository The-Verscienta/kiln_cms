# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Changed

<a id="dependency-refresh-2026-12"></a>

- **Dependency refresh: every dependency that can move does (#3723).** A full audit of the core, the plugin SDK, the Elixir and JS clients, the e2e suite and the two examples.
  - **What moved.** All in-range Elixir updates (65 packages, among them `ash_oban` 0.10, `ash_state_machine` 0.3, `ash_ai` 1.5, `absinthe` 1.14, `ecto`/`ecto_sql` 3.15, `postgrex` 0.23, `bandit` 1.15, `vix` 0.44), and these major or out-of-range bumps: `sentry` 14.1, `peep` 6.0, `image` 1.0, `y_ex` 0.14, `phoenix_live_dashboard` 0.9, `dns_cluster` 0.3, `makeup_html` 1.0. The JS client moves to ESLint 10 and TypeScript 6.0, the Astro example to TypeScript 6.0; TipTap, Yjs and everything else move within range. The plugin SDK, `kiln_client` and the Phoenix showcase locks are refreshed too.
  - **The ML stack (`KILN_ML=1`) no longer needs `override: true` on Nx and EXLA.** `image` 1.0 accepts Nx 1.x and no longer depends on EXLA. The versions are unchanged.
  - **GraphQL schema export.** `absinthe` 1.14 prints default values in the SDL, so `docs/api/schema.graphql` now shows `order: SortOrder = ASC` on every sort input and `limit: Int = 25` on the list queries. The server applied those defaults before; a client generated from the file may now carry them as defaults too.
  - **Prometheus labels.** `peep` 6 exports the bounds of its default exponential buckets without rounding: `le="1.222222"` is now `le="1.2222222222222223"`. A query or alert that selects one bucket by its label string must use the new string. `histogram_quantile` and rates over the whole histogram are unaffected, but a window that spans the deploy sees two sets of series.
  - **Sentry.** `sentry` 14 removes `:enable_logs` and `:enable_metrics`; Kiln set neither and calls no `Sentry.Metrics`, so nothing new is sent. Its scrubber now writes `[Filtered]` for redacted values and adopts Sentry's data-collection denylist.
  - **Images.** `image` 1.0 renamed `Image.flatten/2`'s `:background_color` option to `:background` and ignores a key it does not know, so a transparent upload rendered as JPEG would have been flattened onto black. `KilnCMS.ImageProcessor` passes `:background`, and the existing derivative test caught it.
  - **Held, and why.** `bcrypt_elixir` 4: `ash_authentication` still requires `~> 3.0`. `gettext` 1.1: `cinder` requires `~> 1.0.0`. `zoi`, `llm_db` and `ex_hash_ring`: their parents (`req_llm`, `cachex`) pin them. EXLA 1.1 (with Nx 1.1, `xla` 0.11, `fine` 0.2 and `lazy_html` 0.1.14+): it builds with clang, but `xla` 0.11's headers do not compile with GCC, which CI, the release image and overlay deploys use; the `fine` pin and the `lazy_html` cap from #2213 stay until an EXLA release does. TypeScript 7: `typescript-eslint` supports up to 6.0. `@types/node` 26: CI and the image run Node 22. Playwright 1.65: its WebKit 27 cancels a Back press that the form-redirect E2E suite (#2264) expects to return to the form, so e2e stays on 1.61 until that behavior is decided.
  - **Upgrade.** No migration, config or API change. Rolling the pin back is safe.

<a id="security-md-warnings-fail"></a>

- **A Markdown warning in `.github/SECURITY.md` stops the security-page publisher (#3603).** `scripts/publish_security.exs` renders SECURITY.md as the policy part of kilncms.dev/security. earmark_parser reports problems such as an unclosed code fence or a stray bracket as warnings and renders anyway, and the publisher used to print those warnings and carry on, so a broken policy could reach the page a reporter reads to learn how to disclose. Now any warning in that file raises, naming the file, line and message, and the run exits non-zero. That covers the dry run the required `docs` CI job runs on every pull request and the real publish, and a GitHub outage that downgrades the advisory fetch to a notice doesn't excuse it.
  - **Still lenient.** Advisory descriptions, guides and release notes go through the same parser and still only log their warnings: an advisory is written in GitHub's advisory form, which no pull request can fix, and one bad advisory shouldn't hold back the policy page and every other notice.
  - **If CI turns red on it.** Fix the Markdown at the line the message names. The current SECURITY.md renders with no warnings.

## Fixed

<a id="collab-remote-edits-relay"></a>

- **Other peers' rich text reaches the server once, from the persisting tab, and does not count as activity (#3462).** Under collaboration the Yjs binding applies another peer's text as an ordinary ProseMirror transaction, and TipTap fires `onUpdate` for it as for local typing. Every tab in a room therefore pushed `rich_text_body` (debounced, 300 ms) for each remote change: one keystroke became one event and one form validation per open tab, and since a LiveView event is activity to `KilnCMSWeb.IdleSession`, a tab nobody touched was kept awake as long as anyone else typed. v1.15.0 shipped this as a known issue.
  - The rich-text host carries `data-collab-persister`, the same election `Session` uses for autosave (lowest user id present). A transaction from the Yjs binding (`isChangeOrigin` from `@tiptap/extension-collaboration`) is skipped by every other tab, and relayed by the persister's tab as `rich_text_mirror` (`assets/js/rich_text_push.js`).
  - `rich_text_mirror` is handled exactly as `rich_text_body`, but is listed with the other automatic events in `IdleSession.activity_event?/1`, so a passive persister idles out too.
  - A tab that skipped remote text catches its form up before it can be written: on a Save or workflow button (`data-flush-body`), on a lock takeover's `flush_body`, and when it is elected persister because the previous one left.
  - A non-persisting tab's own in-page preview, word count and SEO checks now follow other peers' text only when its person next types or saves; the pop-out preview follows the persister's broadcasts as before.

<a id="refire-change-while-running"></a>

- **A change made while a referrer's re-fire runs is no longer dropped (#3675), and the re-fire wave's bound is tested in the production report's shape (#3674).** #3360 took `:executing` out of the unique states of the workers that read the live row, and kept it on `RefireWorker` for fear of loosening the wave bound #3632 had just added. With it there, a target that changed again while one of its referrers was being re-fired queued nothing: the new job counted as a duplicate of the running one, which had read the target before the change, so the referrer kept the older expansion until something changed it again. v1.15.0 shipped this as a known issue.
  - **The new job is queued and waits.** `RefireWorker`'s unique states are now `:scheduled`, `:available`, `:retryable` and `:suspended`, and the job calls `KilnCMS.Jobs.OneAtATime.wait_turn/3` before it fires. A job for a document whose re-fire is running snoozes, costing no attempt, until that one finishes. While it waits it sits in `:scheduled`, so it absorbs every further enqueue: one re-fire runs and at most one waits per document.
  - **Pass-through and must-fire jobs take turns as well.** They stay apart in the unique key (`"through"`, from #3632), but both write the document's artifacts, so they wait for each other by `[:org_id, :type, :id]`. `OneAtATime.wait_turn/3` takes a `keys:` option for that; every other worker keeps its unique keys.
  - **The wave stays bounded.** The extra job exists only because a target fired while the document ran, so it adds at most one fire per target fire. A second fire of a document nothing changed for comes out the same and stops there, and the hop cap still applies, since the job carries the path it came by. A new test runs a complete graph of eight pages that reference each other, every artifact stale, the queue an hour behind, and a target changing under each document's first re-fire. Every document runs again after that change, and the wave ends after 23 runs, none of a document more than three times (the test allows twice the page count, where the routes of up to four hops between two pages number in the hundreds).
  - **Upgrade.** No migration, no API change; rolling the pin back is safe. Jobs queued by an older release run unchanged.

<a id="reference-id-any-case-remaining"></a>

- **The places #3631 left reading a stored reference id by its raw case now read it through `ReferenceSnapshots.canonical_id/1` too (#3627).** A save stores a reference's `"id"` in lower case; a seed, raw SQL or a restored backup may have written `ABC…`. v1.15.0 shipped this as a known issue.
  - **Custom filters.** `custom_filter` `eq`, `not_eq` and `in` on a reference field, single or `multiple`, now match a row whose *stored* id is in upper case, for a query id in either case. These filters compare the stored JSON as it is (`custom_fields @> …`) so the GIN index serves them, which rules out `lower(...)`; each id is instead probed in both forms a stored id takes in practice, lower and upper case, as two index probes. A stored id in **mixed** case (`AbC…`, only from a hand-edited value) is still not matched; lowercase it in the stored value. Rewriting every stored value to one case would be a content-row migration this fix does not make.
  - **GraphQL** `ReferenceValue.ids` serves each id in lower case, as the target's own `id` reads, whatever case it was stored in. A value that is not a uuid is served as stored, as before.
  - **The console.** A field column in the content list and its CSV/JSON export, and a reference in a version diff, show the target's title for an id stored in upper case, where they showed "Unavailable" or the raw id. The column's export serves the lower-case id.
  - **Re-fire graph and bylines.** A content reference in `custom_fields` is a re-fire edge to the lower-case id, so a target named in two cases is one edge, and a raw 16-byte id is none. A person named by two byline fields in different cases is listed once.
  - **`ReferenceSnapshots.ids/1`** answers each id once, in lower case, and leaves out a snapshot whose id is no text uuid. `snapshot?/1` still accepts any id `Ecto.UUID.cast/1` takes, on purpose: a snapshot with a raw 16-byte id then stays a snapshot and is masked on delivery, where a narrower test would serve it as a plain map.
  - **Left as is, with the reason.** Media ids (`KilnCMS.Firing.References`' `valid_uuid?/1`, and a media label in a version diff) are no references and are compared only by their `uuid` column, which reads any form `Ecto.UUID.cast/1` takes.
  - No migration, no configuration change. Rolling back is safe.

## Security

<a id="libvips-untrusted-loaders"></a>

- **Image processing blocks libvips' untrusted loaders for the whole VM (#3728).**
  - **What.** libvips marks the loaders it has not fuzzed as untrusted: in the libvips `vix` bundles, SVG, CSV, raw and libvips' own `.v` format; in a libvips built with more, ImageMagick, MATLAB, FITS and others. `KilnCMS.Application` now calls `Vix.Vips.block_untrusted_set(true)` before any child starts, and the Docker image also exports `VIPS_BLOCK_UNTRUSTED=1` so the block is in place from the moment libvips loads.
  - **Why.** libvips picks a loader by sniffing the bytes, not by the file name, so `Image.open/1` handed an upload to whichever loader claimed it before `KilnCMS.ImageProcessor.validate_upload/1` checked the format against JPEG, PNG, WebP and GIF. The `:image` application used to set `VIPS_BLOCK_UNTRUSTED` from Elixir at startup, but libvips reads it only when it initializes, which had already happened; `image` 1.0 stopped setting it and says so. Nothing Kiln accepts needs an untrusted loader: uploads are JPEG, PNG, WebP and GIF (animated included), app icons PNG and JPEG, and every derivative is written, not loaded, as WebP or AVIF.
  - **No opt-out.** There is no setting to unblock them. Kiln has no feature that needs one, and a plugin that wants to read SVG should rasterize it some other way.
  - **Boot check.** On libvips older than 8.13, which cannot block them, the application refuses to boot and says why. `vix`'s precompiled libvips, which the Docker image and a default build use, is 8.18.
  - **Static analysis.** `sobelow` moves from 0.14 to 0.19. Each of the 43 findings its new checks raised was reviewed and is either annotated with the reason it does not apply or, for two `raw/1` calls in templates, moved into a helper so the annotation can name one call. Two files whose skip comments carried trailing prose could not be parsed by sobelow and were silently left out of every scan; the comments are fixed and both files are scanned again. The presentation console's inline rich-text region now renders through `KilnCMS.HTMLSanitizer`, as delivery does.
  - **Upgrade.** Nothing to do. Rolling the pin back is safe.
