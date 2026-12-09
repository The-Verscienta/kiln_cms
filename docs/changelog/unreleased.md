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

<a id="collab-room-trash-restore"></a>

- **A collaborative-editing room closes when its document is trashed, deleted permanently or restored (#3581).** With the collaborative-editing prototype on (`:collab_prototype`, off in production builds), rich text syncs through a shared room (`KilnCMS.Collab.Crdt.DocServer`) that saves to the document on its own when its last editor leaves, and keeps its Yjs state in `collab_doc_states`. #3580 told the editors about a trash and a restore but not the room, so the room kept taking a gone editor's typing. While the document was trashed nothing could be written, but once it was restored, the room wrote that typing into the restored draft when the last editor left, and a room opened later started from the stored state. 1.15.0 shipped this as a known issue.
  - **The room is discarded, not saved.** Each room now listens on the document's `KilnCMS.Collab.topic/2` for the `{:content_lifecycle, …}` message. On a trash, purge or restore it leaves the registry (the next join starts a fresh room), deletes its `collab_doc_states` row, stops checkpointing and writing back, answers further updates with `{:error, :closed}`, and stops once its last editor is gone. Prose typed into the room and not yet saved by an editor's autosave is dropped with it, as a trash already dropped it.
  - **Editors' channels close, and do not rejoin.** The room tells each `KilnCMSWeb.CollabChannel` attached to it, and the channel stops with `{:shutdown, :closed}`, which the browser receives as `phx_close`. phoenix.js does not rejoin a closed channel: a rejoin would push the tab's own copy of the room, typing after the trash included, into the restored document's new room. The socket and the editor's other rooms stay open.
  - **Stored state with no room open.** `KilnCMS.CMS.Changes.BroadcastContentLifecycle` also deletes the document's `collab_doc_states` row after the commit, for a room that is not running on any node. A failed delete is logged and does not fail the action.
  - **After a restore,** **Reload latest** joins a fresh room that seeds from the restored blocks. Clustered nodes hear the message over `Phoenix.PubSub`; a room on a node that misses the trash message is discarded by the restore or purge message instead.
  - **Upgrade.** No migration, environment variable or API change. Rolling the pin back is safe.

## Security

<a id="libvips-untrusted-loaders"></a>

- **Image processing blocks libvips' untrusted loaders for the whole VM (#3728).**
  - **What.** libvips marks the loaders it has not fuzzed as untrusted: in the libvips `vix` bundles, SVG, CSV, raw and libvips' own `.v` format; in a libvips built with more, ImageMagick, MATLAB, FITS and others. `KilnCMS.Application` now calls `Vix.Vips.block_untrusted_set(true)` before any child starts, and the Docker image also exports `VIPS_BLOCK_UNTRUSTED=1` so the block is in place from the moment libvips loads.
  - **Why.** libvips picks a loader by sniffing the bytes, not by the file name, so `Image.open/1` handed an upload to whichever loader claimed it before `KilnCMS.ImageProcessor.validate_upload/1` checked the format against JPEG, PNG, WebP and GIF. The `:image` application used to set `VIPS_BLOCK_UNTRUSTED` from Elixir at startup, but libvips reads it only when it initializes, which had already happened; `image` 1.0 stopped setting it and says so. Nothing Kiln accepts needs an untrusted loader: uploads are JPEG, PNG, WebP and GIF (animated included), app icons PNG and JPEG, and every derivative is written, not loaded, as WebP or AVIF.
  - **No opt-out.** There is no setting to unblock them. Kiln has no feature that needs one, and a plugin that wants to read SVG should rasterize it some other way.
  - **Boot check.** On libvips older than 8.13, which cannot block them, the application refuses to boot and says why. `vix`'s precompiled libvips, which the Docker image and a default build use, is 8.18.
  - **Static analysis.** `sobelow` moves from 0.14 to 0.19. Each of the 43 findings its new checks raised was reviewed and is either annotated with the reason it does not apply or, for two `raw/1` calls in templates, moved into a helper so the annotation can name one call. Two files whose skip comments carried trailing prose could not be parsed by sobelow and were silently left out of every scan; the comments are fixed and both files are scanned again. The presentation console's inline rich-text region now renders through `KilnCMS.HTMLSanitizer`, as delivery does.
  - **Upgrade.** Nothing to do. Rolling the pin back is safe.
