# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="custom-domain-lowercase-upgrade"></a>

- **Multi-site installs: run `mix kiln.org_domains` once after upgrading, and `--fix` if it lists any site (#3281).** From this release a site's custom domain is stored in lower case, without a trailing dot, when it is created or changed ([the fix](#custom-domain-lowercase)). A domain saved by an earlier release is left as it was, because changing a live site's host is the operator's call, as with slugs. Kiln warns at boot (`org_domains`) while any is left.
  - **What to do.** Run `mix kiln.org_domains`, or on a release `bin/kiln_cms eval 'KilnCMS.Release.org_domains()'`. It lists each site whose stored domain has capitals or a trailing dot. `--fix` (`KilnCMS.Release.org_domains(fix: true)`) stores those in lower case and logs each one. Such a domain never resolved, so nothing that worked stops working. A site whose domain, in lower case, is already another site's is listed but not changed: decide which site keeps the domain and change the other one's yourself.
  - **Rolling back.** Safe. There is no migration; an older release reads the lower-case value as before.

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

<a id="forms-after-save-reads"></a>

- **After a form entry is stored, a failed or slow read no longer shows the visitor an error page or a timeout (#3550).** An error page or a timeout after the entry is stored tells the visitor to send the form again, which stores a duplicate. Three gaps were left after #2264 and #3549:
  - **Embeds.** The thank-you page's framing policy can need the site's default (`KilnCMS.Forms.EmbedPolicy.org_default/1`), a read that ran after the entry was stored and only handled an `{:error, _}` answer. A raise, an exit (a stopped connection pool) or a throw there was a 500. `FormController` now catches all three after `run/3`, logs the form's ID and the exception's name or the kind, and serves the page with framing closed to other sites (`frame-ancestors 'self'`), the same fail direction an unreadable default already had.
  - **A time limit for the redirect check.** `KilnCMS.Forms.Redirect.after_submission/3` reads the form again, and the site's list for an address that isn't a path on the form's own site. Each read had only the database's own limits, so nothing bounded the two together. The check now runs in a task with one overall limit, 2 seconds (`config :kiln_cms, KilnCMS.Forms.Redirect, check_timeout: ms`); at the limit the task is stopped, the redirect isn't used, and the log names the form and the time it took. Measured on a development machine, the check takes about 1 ms for a path and 2 to 3 ms for a listed site. The repo, the actor and the log metadata of the request are handed to the task, so the check reads and logs as before.
  - **One refusal is logged.** If the `Refresh` header refuses an address that passed the check (`Redirect.refresh_header/2`), the visitor still sees the success message, and the log now says so, with the form's ID and a reason but not the address. Normal checks never reach it.
  - This was a known issue of 1.14 and 1.15.0.

<a id="restore-renamed-field"></a>

- **Restoring a version saved before a custom field was renamed keeps that field's value (#3371).** Versions keep the key each custom field had when they were saved, and they are hash-chained, so a rename never rewrites them. Restoring one from before a rename, by hand or through a release rollback (`prior_version_id`), put the old key back, and the registry pass (`ApplyCustomFields.apply_restored/2`) dropped it as undeclared with a log warning, so the value was lost.
  - `FieldDefinition` gains `former_names`, a rename ledger, most recent first. `Changes.RecordFormerName` writes the old name into it whenever an update renames the field; renaming back to a former name takes it off the list. It keeps at most 50 names and is never accepted from input or exposed in the APIs. The migration adds one column with a default of `{}`, so rolling back is safe.
  - `Changes.RestoreVersion` moves each former key to its field's current name (`KilnCMS.CMS.FormerNames`) before the registry pass, in the restored `custom_fields` and in a published record's held copy (`working_fields`), whose lost-update base moves with it as a rename's own rewrite does. It does the same for group sub-fields and for flexible items' types and sub-fields. A link field's values are not translated.
  - A key moves only when no current field declares it and exactly one field lists it as a former name. A name a new field has taken since means the new field; a name two fields once had is dropped, as before.
  - Renames made before this release are in no ledger, so a version saved before one of those still drops that value.

<a id="custom-domain-lowercase"></a>

- **A site's custom domain saved with capital letters now resolves on that domain (#3281).** Tenant resolution downcases the request host, drops a trailing dot, and then matches `custom_domain` exactly, but the domain was stored as typed. A site saved as `WWW.Acme.com` was therefore never found at the `www.acme.com` a browser sends: its requests fell back to the default site, or were refused under strict host matching, with no error at save. The create and update actions now normalize the domain before storing it (`KilnCMS.Accounts.Changes.NormalizeCustomDomain`), as they already did the slug, so the unique index also refuses a domain that differs from another site's only in case. Rows saved before are reported by `mix kiln.org_domains` ([upgrade note](#custom-domain-lowercase-upgrade)). v1.15.0 shipped this as a known issue.

<a id="html-import-linked-image-text"></a>

- **HTML import keeps the text beside an image inside a link (#3644).** `KilnCMS.Blocks.Html` lifts a paragraph whose only content is one link into an image block when that link holds an image. It did so whenever the link held *any* image, so `<p><a href="…"><img …> Our lake at dawn</a></p>` became an image block and "Our lake at dawn" was dropped with no warning; a link holding two images kept only the first. This affected WordPress (WXR), Ghost, envelope and portability imports. v1.15.0 shipped this as a known issue.
  - Only a link whose content is exactly one image (whitespace aside) is lifted now. Anything else stays a paragraph, where each image is labeled with its alt text inside the link, as #3407 does for an inline image, and the words keep their link.
  - Already-imported content is not changed; re-import the affected posts to get the text back.

<a id="search-floor-nearest-chunk"></a>

- **A judged any-term hit is measured by its nearest section, whichever legs returned it (#3646).** With `:keyword_any` (or `:fuzzy`) in `semantic_floor_legs`, the relevance floor reads a lexical hit's nearest block and chunk distances so a long document whose matching passage sits past the embedding window is not judged by its head alone (#1936). It did that only for a hit no semantic leg returned. A hit the document leg also returned was judged by its head distance plus whatever the block leg kept in its top 50 documents, so a page with a far head and a near late chunk was dropped whenever 50 other documents' sections sat nearer the query.
  - `judged_distances/2` in `KilnCMS.Search` now reads block and chunk distances for every judged lexical hit; the document's own distance is still read only for a hit no semantic leg measured.
  - Cost: one read per grain (blocks, chunks) on the document-id index, filtered to the judged lexical hits, timed in the section's `:fuse`. With the default floor legs every judged hit is semantic-only and nothing extra runs.
  - No migration, config or API change.

<a id="collab-room-trash-restore"></a>

- **A collaborative-editing room closes when its document is trashed, deleted permanently or restored (#3581).** With the collaborative-editing prototype on (`:collab_prototype`, off in production builds), rich text syncs through a shared room (`KilnCMS.Collab.Crdt.DocServer`) that saves to the document on its own when its last editor leaves, and keeps its Yjs state in `collab_doc_states`. #3580 told the editors about a trash and a restore but not the room, so the room kept taking a gone editor's typing. While the document was trashed nothing could be written, but once it was restored, the room wrote that typing into the restored draft when the last editor left, and a room opened later started from the stored state. 1.15.0 shipped this as a known issue.
  - **The room is discarded, not saved.** Each room now listens on the document's `KilnCMS.Collab.topic/2` for the `{:content_lifecycle, …}` message. On a trash, purge or restore it leaves the registry (the next join starts a fresh room), deletes its `collab_doc_states` row, stops checkpointing and writing back, answers further updates with `{:error, :closed}`, and stops once its last editor is gone. Prose typed into the room and not yet saved by an editor's autosave is dropped with it, as a trash already dropped it.
  - **Editors' channels close, and do not rejoin.** The room tells each `KilnCMSWeb.CollabChannel` attached to it, and the channel stops with `{:shutdown, :closed}`, which the browser receives as `phx_close`. phoenix.js does not rejoin a closed channel: a rejoin would push the tab's own copy of the room, typing after the trash included, into the restored document's new room. The socket and the editor's other rooms stay open.
  - **Stored state with no room open.** `KilnCMS.CMS.Changes.BroadcastContentLifecycle` also deletes the document's `collab_doc_states` row after the commit, for a room that is not running on any node. A failed delete is logged and does not fail the action.
  - **After a restore,** **Reload latest** joins a fresh room that seeds from the restored blocks. Clustered nodes hear the message over `Phoenix.PubSub`; a room on a node that misses the trash message is discarded by the restore or purge message instead.
  - **Upgrade.** No migration, environment variable or API change. Rolling the pin back is safe.

<a id="comp-stamps-activated-at"></a>

- **A comp stamps `activated_at` the first time a membership grants access (#3704).** `activated_at` is documented as the first time a membership ever became entitling, but `KilnCMS.Billing.Changes.RecordTransition` stamped it only on the way into `active`. A member who was comped and never paid had `activated_at: null`, in the console and in the `membership.activated` payload sent for the comp, so a receiver reading it as "when access started" got null. This was a known issue in 1.15.0.
  - Every move into an entitling status (`active`, `past_due`, `comped`) now stamps it while it is empty. A comp is an upsert, so on conflict the stamp is an atomic against the stored row: a member who was ever active or comped keeps the first date, and an uncomp followed by a payment keeps the comp's.
  - **Existing rows are not backfilled.** A membership comped before this release keeps `activated_at: null` until it next starts granting access after a cancellation; the first `comped` row in its membership history holds the date. Receivers that fell back to `occurred_at` for comps can keep doing so.
  - No migration; rolling back is safe.

<a id="release-preview-fragment-overlay"></a>

- **The release preview inlines a fragment target as the release leaves it (#3289).** Since #2767 the preview expanded fragment blocks against what is published now, so a page in a release that embeds a fragment whose target the same release changes showed the target's old body, and one the release publishes for the first time showed nothing.
  - `KilnCMS.CMS.Fragments.expand/3` takes an `:overlay` option: a map of `{type, id}` to the record a target will be, or `nil` for one coming down. A target it names resolves to that record instead of its published row; anything else reads as before. The overlay record still has to pass the audience and passphrase rules a live target does, so the preview never inlines what the published page will not show.
  - `KilnCMS.CMS.ReleasePreview.fragment_overlay/1` builds that map from the release's pending items: a `:publish` item maps to the record it ships (its working copy, when one is pending), an `:unpublish` item or a deleted record to `nil`. `KilnCMSWeb.BlockViews.document_view_blocks/3` forwards `:overlay`.
  - Live delivery, firing and every other preview are unchanged: they pass no overlay.

<a id="backup-s3-bucket-in-endpoint-hint"></a>

- **The Edit form of an S3 destination whose endpoint names a bucket says so, and the store table behind that check follows each provider's documentation (#3619).** A destination stored before #3141 with an endpoint like `https://kiln.s3.amazonaws.com` showed only the generic "Where a destination writes can't be changed…" line on **Edit**. It now also reads "This endpoint names a bucket. To move it to the service endpoint, delete this destination, then add it again with the bucket in Bucket.", with a link to [Move a destination off an endpoint that names its bucket](../backups.md#move-a-destination-off-an-endpoint-that-names-its-bucket). The line is worked out from the stored endpoint, never the form's.
  - **The table of stores** (`KilnCMS.Backups.Destination.S3.Endpoint.bucket_in_host/1`) was checked against each provider's docs. Cloudflare R2's `us` jurisdiction (`<account id>.us.r2.cloudflarestorage.com`) is added. In China, AWS documents only the regional and dualstack hosts (`s3[.dualstack].cn-<region>.amazonaws.com.cn`), with no global host, FIPS or Transfer Acceleration there, so the global, legacy `s3-<region>`, FIPS and `s3-accelerate` forms under `amazonaws.com.cn` are no longer read as a bucket's host. Scaleway (`s3.<region>.scw.cloud`), OVHcloud (`s3.<region>.io.cloud.ovh.net`, and the legacy `perf` host) and Transfer Acceleration (`s3-accelerate[.dualstack].amazonaws.com`) are kept as documented. None was run against a live store.
  - **`docs/backups.md`'s "the bucket does not exist" row** now says what such a destination's Test checks: the bucket `<Bucket>.<host bucket>` with **Path style** unticked, and an object named like **Bucket** in the host's bucket with it ticked. A test pins both request URLs.
  - No migration, no API or configuration change. Rolling back is safe.

<a id="animated-upload-keeps-frames"></a>

- **An uploaded animated GIF or WebP keeps its animation (#3729).** `ImageProcessor.strip_metadata/2` opens a multi-page upload with `pages: :all`, which libvips loads as one tall strip of frames, then removed every header field to drop EXIF/GPS (#215). That included `page-height` and `n-pages`, the two fields the GIF and WebP savers use to cut the strip back into frames, so the stored original became a single still `width` × `frames × height`.
  - The original-upload path now keeps `page-height`, `n-pages`, `delay` and `loop` (and libvips' older `gif-delay`/`gif-loop`), and removes everything else as before: EXIF, XMP and IPTC still go. None of the kept fields describe a person or a device.
  - Variants, on-the-fly transforms and editor rotate/flip still strip every field: they open a single page, and a leftover `page-height` that happened to divide a resized height would slice a still into frames.
  - Variants of an animated source (`thumb`, `medium`, `card`) are still stills, as before: `ImageProcessor.process/3` opens the first frame only. Rotating or flipping an animated image in the editor also keeps only the first frame.
  - Originals uploaded before this fix are already flattened. Nothing can restore them; upload the file again.

<a id="block-render-gaps"></a>

- **Block rendering gaps left from #2767 and #2769 (#3744).**
  - **Newsletter emails.** A campaign is its document's fired `:web` HTML, which points at the site with root-relative paths: a video or audio block's `/media/<id>/stream`, its poster and captions track, a file block's `/media/<id>/download`, an internal link in the prose. In an inbox those led nowhere. `KilnCMS.Newsletter.MailWorker` now prefixes every root-relative `src`, `href` and `poster` with the campaign's own site address (`KilnCMS.Newsletter.EmailLinks`, `KilnCMSWeb.Tenant.base_url/1`). Absolute, `//host`, anchor and `mailto:` URLs are left alone. The media routes still authorize each request, so a link to a gated item gives a reader nothing a signed-out visitor would not get. The fired artifact itself is unchanged.
  - **Block titles.** Gallery, accordion, FAQ, how-to and newsletter sign-up blocks titled themselves `<h2>` wherever they sat. They now render one level under the heading before them (a heading block, or a rich-text block's last heading), at most `<h6>`, and `<h2>` with no heading before them, as before. Two titled blocks in a row are siblings; a `columns` block's cells nest under the heading before the grid. One walk, `KilnCMS.Blocks.Outline`, places them for the fired `:web` artifact, the live page and previews, the content editor's preview, time-travel preview and the heading advisory, so the outline an author is warned about is the one that renders. A titled block's `render(block, :web)` is unchanged; the level comes from its new `render_web/2`. Fired artifacts pick the new levels up on their next publish (or `mix kiln.refire_all`).
  - **Empty media blocks.** A video, audio or file block with nothing picked rendered an empty `kiln-video`/`kiln-audio`/`kiln-file` box, inside a `.kiln-block` wrapper on the live page. Its `:web` render is now empty, and the live page draws no wrapper for it, for a plugin block whose render is empty, or for an unexpanded fragment.
  - **A level-1 heading under the page title** is left to the heading advisory, which already warns about it (`heading_level_one`, #3538). Kiln does not rewrite an author's levels.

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

<a id="alias-page-bylines-fallback"></a>

- **A document served at its path alias renders the same as at its slug (#3193).** `ContentController.serve_alias/2` assembled its own payload (`record`, `blocks`, `translations`) instead of the one `payload/5` builds for the slug route, so it never ran `KilnCMS.I18n.FieldFallback.fill/1` and carried no `:bylines`. A page or post at its `path_alias` therefore showed no public byline from its flagged `:reference` fields (#2044), its JSON-LD named no author from them, and a translation's empty `:fallback` fields (#1327), including a record attribute opted in through `:field_localization` such as `seo_description`, rendered blank instead of inheriting along the locale chain. v1.15.0 shipped this as a known issue.
  - Both routes now build the payload through one function, `build_payload/4`. The alias payload is still uncached; its ETag digest is computed at render time, as since #2765, so the added fields move the validator the same way they do on the slug route.
  - No configuration or data change: the next request to an aliased page renders the byline and inherited fields.

<a id="reference-id-any-case-remaining"></a>

- **The places #3631 left reading a stored reference id by its raw case now read it through `ReferenceSnapshots.canonical_id/1` too (#3627).** A save stores a reference's `"id"` in lower case; a seed, raw SQL or a restored backup may have written `ABC…`. v1.15.0 shipped this as a known issue.
  - **Custom filters.** `custom_filter` `eq`, `not_eq` and `in` on a reference field, single or `multiple`, now match a row whose *stored* id is in upper case, for a query id in either case. These filters compare the stored JSON as it is (`custom_fields @> …`) so the GIN index serves them, which rules out `lower(...)`; each id is instead probed in both forms a stored id takes in practice, lower and upper case, as two index probes. A stored id in **mixed** case (`AbC…`, only from a hand-edited value) is still not matched; lowercase it in the stored value. Rewriting every stored value to one case would be a content-row migration this fix does not make.
  - **GraphQL** `ReferenceValue.ids` serves each id in lower case, as the target's own `id` reads, whatever case it was stored in. A value that is not a uuid is served as stored, as before.
  - **The console.** A field column in the content list and its CSV/JSON export, and a reference in a version diff, show the target's title for an id stored in upper case, where they showed "Unavailable" or the raw id. The column's export serves the lower-case id.
  - **Re-fire graph and bylines.** A content reference in `custom_fields` is a re-fire edge to the lower-case id, so a target named in two cases is one edge, and a raw 16-byte id is none. A person named by two byline fields in different cases is listed once.
  - **`ReferenceSnapshots.ids/1`** answers each id once, in lower case, and leaves out a snapshot whose id is no text uuid. `snapshot?/1` still accepts any id `Ecto.UUID.cast/1` takes, on purpose: a snapshot with a raw 16-byte id then stays a snapshot and is masked on delivery, where a narrower test would serve it as a plain map.
  - **Left as is, with the reason.** Media ids (`KilnCMS.Firing.References`' `valid_uuid?/1`, and a media label in a version diff) are no references and are compared only by their `uuid` column, which reads any form `Ecto.UUID.cast/1` takes.
  - No migration, no configuration change. Rolling back is safe.

<a id="firing-cache-fill-guard"></a>

- **A read that refills a compiled artifact while it is re-fired no longer caches the old body (#3433).** `KilnCMS.Firing.Cache` is refilled from the artifact table on a miss (`Firing.Engine.read/4`, `Firing.Delivery`, `Firing.Sync`). A refill that read the table just before a re-fire committed could store what it read after the fire stored, or after the eviction reached its node, so that node served the old body until the 60-minute TTL. 1.15.0 made the evictions reach every node; this closes the rest of #3433.
  - A refill now goes through `KilnCMS.Cache.FillGuard`, as the content cache's fills do (#2972, #3431): it notes the time before it reads, and is not stored when an eviction or a fire of the document ran since. The request is still answered with what it read, once.
  - The fire's own write-through and every eviction (here and on the other nodes) leave a FillGuard mark for each of the document's six artifact keys, kept ten minutes. `kiln_cms.cache.fill_discarded.count` with `cache="kiln_cms_firing_cache"` counts the refills that were dropped.
  - `FillGuard.put_many/5` stores a body and its JSON together or not at all; `FillGuard.put_marked/4` is the writer's put that marks.
  - A fire that runs inside an outer transaction now also evicts its own node after that commit: its write-through ran before the commit, so a read in between could still have cached the old row.
  - **Upgrade.** The firing cache now starts with `transactions: true`. The cluster message is unchanged, so a rolling deploy needs no steps. No migration.

<a id="posture-sign-in-check-off"></a>

- **The Security posture's `sign_in_check` fact is false under the Off policy (#3692).** `core.breached_passwords` computed `facts.sign_in_check` from the deployment switch and the site's **Also check administrators' passwords when they sign in** box alone, so a site on **Off** with the box ticked reported `true`. Under **Off** nothing is looked up at sign-in (`PasswordPolicy.sign_in/1` skips it), so a monitor reading the fact was told sign-in checks run when they don't. 1.15.0 listed this as a known issue.
  - **What the fact means now.** Whether administrators' passwords are checked at sign-in: the box is ticked, `BREACHED_PASSWORD_CHECK` is on, and the policy is **Block** or **Warn**. It already went false while the deployment switch was off; Off now does the same. It is still left out when the site's row can't be read, and still doesn't change the status (**Fix now** under Off). [Security posture](../security-posture.md#breached-passwords).
  - **For API consumers.** Only the value under Off changes, from `true` to `false`; the field, its type and every other case are as before. The summary was already silent about sign-in under Off (#3439).
  - **Upgrade.** No migration, environment variable or API shape change. Rolling the pin back is safe.

<a id="federation-republish-ids"></a>

- **A re-published document federates under new `Create` and `Delete` ids (#3677).** `KilnCMS.Federation.Activity` built both as `<origin>/ap/activity/<verb>/<document id>`, one id per document and verb. Publish, unpublish and publish again sent the first publish's `Create` id a second time, and a second unpublish repeated the first `Delete` id. A receiver that deduplicates on activity id dropped both.
  - Both ids now end with the publish's `published_at` in unix microseconds: `<origin>/ap/activity/create/<document id>/<microseconds>`. An unpublish keeps `published_at`, so each `Delete` carries the suffix of the publish it withdraws. A `Delete` for a record that has since been hard-deleted gets a random suffix.
  - `published_at`, not `updated_at`: the outbox rebuilds each `Create` on every request, and its id has to match the delivered one through later edits. A retried announce repeats its id.
  - The object id (`/ap/object/<document id>`) is unchanged. A changing object id would also orphan every document already federated: its next `Update` would name an object receivers have never seen. So Mastodon, which refuses a `Create` of an object it has tombstoned after a `Delete`, still drops a re-published document. That stays a known issue, tracked in [#3712](https://github.com/The-Verscienta/kiln_cms/issues/3712).
  - Nothing serves `/ap/activity/…` URLs, so no route changes. Activities queued before the upgrade keep their old ids.

<a id="public-form-site-storage-csp"></a>

- **Form answer pages and newsletter pages admit the site's own bucket in their CSP (#3266).** Since #2338 these pages render the site's full public chrome: a form's on-site thank-you, not-found and 422 re-render pages, and the `/newsletter` sign-up and unsubscribe pages. They are served by the `:public_form` pipeline, which set the nonce policy like `:browser` (#2715) but never ran `KilnCMSWeb.Plugs.SiteStorageCsp`. A site that brings its own object storage (#1559) serves its media from that bucket's origin, so on these pages the browser blocked a logo or brand image stored there.
  - `:public_form` now runs `SiteStorageCsp` right after `put_browser_csp`, as `:browser` does. It widens only `img-src` and `media-src`, and only with this site's own bucket origins.
  - A site with no storage profile, nearly all of them, keeps its header byte for byte.
  - An embedded form submission still swaps in the embed CSP, which replaces the widened header; that page draws no site chrome.

## Security

<a id="libvips-untrusted-loaders"></a>

- **Image processing blocks libvips' untrusted loaders for the whole VM (#3728).**
  - **What.** libvips marks the loaders it has not fuzzed as untrusted: in the libvips `vix` bundles, SVG, CSV, raw and libvips' own `.v` format; in a libvips built with more, ImageMagick, MATLAB, FITS and others. `KilnCMS.Application` now calls `Vix.Vips.block_untrusted_set(true)` before any child starts, and the Docker image also exports `VIPS_BLOCK_UNTRUSTED=1` so the block is in place from the moment libvips loads.
  - **Why.** libvips picks a loader by sniffing the bytes, not by the file name, so `Image.open/1` handed an upload to whichever loader claimed it before `KilnCMS.ImageProcessor.validate_upload/1` checked the format against JPEG, PNG, WebP and GIF. The `:image` application used to set `VIPS_BLOCK_UNTRUSTED` from Elixir at startup, but libvips reads it only when it initializes, which had already happened; `image` 1.0 stopped setting it and says so. Nothing Kiln accepts needs an untrusted loader: uploads are JPEG, PNG, WebP and GIF (animated included), app icons PNG and JPEG, and every derivative is written, not loaded, as WebP or AVIF.
  - **No opt-out.** There is no setting to unblock them. Kiln has no feature that needs one, and a plugin that wants to read SVG should rasterize it some other way.
  - **Boot check.** On libvips older than 8.13, which cannot block them, the application refuses to boot and says why. `vix`'s precompiled libvips, which the Docker image and a default build use, is 8.18.
  - **Static analysis.** `sobelow` moves from 0.14 to 0.19. Each of the 43 findings its new checks raised was reviewed and is either annotated with the reason it does not apply or, for two `raw/1` calls in templates, moved into a helper so the annotation can name one call. Two files whose skip comments carried trailing prose could not be parsed by sobelow and were silently left out of every scan; the comments are fixed and both files are scanned again. The presentation console's inline rich-text region now renders through `KilnCMS.HTMLSanitizer`, as delivery does.
  - **Upgrade.** Nothing to do. Rolling the pin back is safe.
