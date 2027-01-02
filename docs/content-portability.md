# Content portability — import and export

Getting content **in** from another system, and **out** of this one (#487).

Four mix tasks:

| Task | Direction |
|---|---|
| `mix kiln.import.wordpress <file.xml>` | WordPress WXR export → Kiln |
| `mix kiln.import.ghost <file.json> --site-url URL` | Ghost JSON export → Kiln |
| `mix kiln.export.content` | Kiln → portable JSON envelope |
| `mix kiln.import.content <file.json>` | portable JSON envelope → Kiln |

All four take `--actor EMAIL` and `--org SLUG`, and every importer takes
`--dry-run`.

### From a release

An OTP release has no Mix, so the three importers also exist as functions on
`KilnCMS.Release`. Run them through `bin/kiln_cms rpc`, against the node that is
serving the site:

```bash
docker cp wordpress.xml <container>:/tmp/wordpress.xml
docker exec -it <container> /app/bin/kiln_cms rpc 'KilnCMS.Release.import_wordpress("/tmp/wordpress.xml", dry_run: true)'
docker exec -it <container> /app/bin/kiln_cms rpc 'KilnCMS.Release.import_ghost("/tmp/ghost.json", site_url: "https://blog.example.com", dry_run: true)'
docker exec -it <container> /app/bin/kiln_cms rpc 'KilnCMS.Release.import_content("/tmp/content.json", dry_run: true)'
```

| Task flag | Release option |
|---|---|
| `--dry-run` | `dry_run: true` |
| `--actor EMAIL` / `--org SLUG` | `actor: "EMAIL"` / `org: "SLUG"` |
| `--limit N` / `--locale L` | `limit: N` / `locale: "L"` |
| `--skip-media` / `--no-redirects` | `skip_media: true` / `redirects: false` |
| `--on-conflict error` | `on_conflict: :error` |
| `--author-map jo=jo@example.com` (repeatable) | `author_map: %{"jo" => "jo@example.com"}` |
| `--drain-media` | `drain_media: true` |
| `--site-url URL` (Ghost) / `--type NAME` (CSV) | `site_url: "URL"` / `type: "NAME"` |

The report is the same one the task prints, and it appears in the `rpc`
terminal. Four differences from the tasks:

- **Use `rpc`, not `eval`.** The import enqueues media jobs, fetches images
  through SafeFetch and clears the content caches, so it needs the running
  application. `bin/kiln_cms eval` starts a separate VM with none of that, and
  the functions refuse there rather than fail halfway through.
- **The path is read inside the container**, so copy the export in first
  (`docker cp`, as above). On Coolify, run `docker cp` on the host over SSH, then
  run the `rpc` command from the host or from the application's terminal in
  the Coolify dashboard.
- **An unknown option is refused.** A keyword list has no option parser, so
  without this check a misspelt `dry_run:` would run a real import.
- **A failed import still exits 0.** `bin/kiln_cms rpc` reports whether the
  expression ran, not what it returned, so `{:error, message}` prints the
  message and exits 0. A mix task exits 1. In a script, match on the result:

  ```bash
  docker exec <container> /app/bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.import_wordpress("/tmp/wordpress.xml")'
  ```

  The message still prints first. The failed match then makes `rpc` exit 1,
  and the serving node keeps running.

Each call returns `{:ok, report}` or `{:error, message}`. If the connection drops
during a long import, run the same command again: what already landed is
skipped. `KilnCMS.Portability.Commands` holds the code that both the tasks and
the release run.

## Always dry-run first

```bash
mix kiln.import.wordpress export.xml --dry-run
```

A dry run performs every read — resolving slugs, matching taxonomy, deciding
what each record becomes — and no writes, then prints the same report a real
run prints. It shares the collision check with the real run, so the two cannot
disagree about what already exists.

It is a plan, **not a validation**. No changeset is built, so a record the
create action would ultimately reject is still counted as importable — a dry
run can over-report. Media is the reverse: it fetches nothing, so it reports
what it `would_import` rather than what is reachable.

### "Imported, but not as the source had it"

A record can land and still not match its source: the actor was not allowed to
publish it (an editor importing live content into a site where editors cannot
publish), a state could not be restored, a source date or byline would not
apply. The record counts as created — it exists — and the report lists it
under this heading with the reason, so the difference is something you read
rather than something you find later in the editor. These were previously only
written to the server log.

## Migrating from WordPress

A step-by-step walkthrough is in
[Migrating from WordPress](compare/migrating-from-wordpress.md); this section
is the reference.

```bash
# 1. In WordPress: Tools → Export → All content. You get a .xml (WXR) file.
# 2. Look before you leap.
mix kiln.import.wordpress wordpress.xml --dry-run

# 3. Try a slice of it for real.
mix kiln.import.wordpress wordpress.xml --limit 20

# 4. The rest. Re-running is safe: what already exists is skipped.
mix kiln.import.wordpress wordpress.xml
```

### What maps to what

| WordPress | Kiln |
|---|---|
| `post` | Post |
| `page` | Page |
| `content:encoded` | typed blocks (`rich_text`, `image`, `embed`) |
| `<category domain="category">` | Category (one per record — the first) |
| `<category domain="post_tag">` | Tags |
| `attachment` referenced by a body image or `_thumbnail_id` | Media library item |
| `_thumbnail_id` | `featured_image_id` |
| `<link>` (the old permalink) | a Redirect at that path |
| `wp:status` `publish` | published, through the state machine |
| `wp:status` anything else | draft |
| `wp:post_date_gmt` | `published_at`, restored after the publish transition |

### Deliberate decisions worth knowing

**A `future` (scheduled) post lands as a draft**, with its date intact.
Importing it as published would put it live before the author intended, and
this importer has no scheduling story — the one case where guessing costs more
than asking.

**Only referenced attachments are imported.** A WordPress media library is
usually far larger than the content that survives a migration; pulling all of
it turns a ten-minute import into an hours-long one for assets nobody asked
for. Body images and featured images are fetched; orphans are not.

**An image inside a sentence stays a link to the old site.** Only an image
that stands alone in its paragraph becomes an image block, and only image
blocks are fetched into the media library. An image that shares its paragraph
with text or another image, or sits in a list, quote, table or heading, is
kept where it was as a link to the picture, labeled with its alt text (or its
URL when it has none). Inside a link it is the link's text only. Such an image
is not fetched, so it stops working when the old site goes away: search the
imported posts for links to the old host and replace them before you switch
off the old site. (Before 1.15.0 these images were dropped without a word;
content imported earlier is not repaired, so import it again to get them
back.) The Ghost importer reads its HTML the same way.

**An unreachable image does not cost you the post.** The block keeps the
source URL (so it renders, hotlinked) and the failure is listed in the report,
by URL, for you to re-upload. A slow image is skipped after 60 seconds, and the
images around it are still stored and linked; see
[Images that could not be fetched](#images-that-could-not-be-fetched).

**Multiple categories collapse to one.** WordPress allows many, Kiln has one.
The first is kept.

**Redirects are built from the permalink's path**, not the whole URL — the old
host is by definition not this one. An old home page (`/`) is skipped: pointing
the new site's root at one imported post would break it. So is a permalink that
is already the imported record's new address (a page that was `/about/` and is
`/about` here): a redirect there would point at itself.

**Publication dates are restored.** `published_at` is not an authored field —
the `:publish` transition stamps `utc_now` — so the importer puts the source
date back afterwards. Without that, a decade of archives all land in one
arbitrary-ordered second and feeds and sitemaps inherit it. The restore mints
one extra version per record, which is an honest record that the import set it.

**Media variants are generated asynchronously, by a running app node.** The
importer enqueues `VariantWorker` jobs; it does not wait for them. If you run
the import in a one-off container with nothing else consuming the `media`
queue, the jobs sit `available` and imported images render full-size until a
node picks them up. Run the import where the app is running, or drain the queue
afterwards.

### What is not imported

Comments, users, widgets, menus, theme settings, plugin data and post
revisions. WXR carries some of them; none map onto anything here without an
editorial decision a mix task should not be making silently. The imported
record is the current version, and its history starts at the import.

### Authors

Every author in the file is listed in the report — login, display name and
email — with a marker showing whether it resolved to a Kiln user:

```
Authors (1 mapped, 1 unmapped):
  -> jo "Jo Example" <jo@old.example.com>
   ~ sam "Sam" <sam@old.example.com>
```

Resolution order:

1. `--author-map login=kiln@email` (repeatable, and it also accepts the source
   *email* on the left)
2. otherwise the source author's own email, matched against a Kiln user — right
   far more often than not when both systems served the same people

An author that resolves to nobody is **not** an error: the record is attributed
to `--actor`, exactly as before. It is reported so you can decide whether that
matters before the content is live.

The create always runs under `--actor`, so an import can never mint content a
mapped author was not allowed to create; only the attribution moves afterwards,
through a narrow action that fires no webhooks.

## Migrating from Ghost

```bash
mix kiln.import.ghost ghost-export.json --site-url https://blog.example.com --dry-run
```

`KilnCMS.Portability.Ghost` reads Ghost's JSON export (Settings → Advanced →
Import/Export) into the same source-neutral shape the WordPress parser
produces, so everything above applies: the dry run, the re-run rules, media
sideloading, redirects, author mapping and the report. The Ghost-specific
decisions:

- **`--site-url` is required** when the export contains `__GHOST_URL__`, the
  placeholder Ghost 4+ writes in place of its own address, or root-relative
  `/content/images/…` paths (older Ghost). Without it every image
  would be unfetchable, so the task refuses to start rather than import broken
  images.
- **The rendered `html` column is the body**, not Ghost's `lexical` or
  `mobiledoc` editor source. A very old post stored with no rendered HTML is
  listed as unreadable, not imported empty.
- **Members-only, paid and tier-restricted posts stay gated.** Members-only
  posts import into the `member` audience (or the first gated audience
  configured); paid and tier posts into `:paid` when configured, otherwise the
  same audience with a printed note. With no gated audience they import as
  drafts. Dropping visibility would publish them to the open web.
- **`scheduled` and email-only posts import as drafts.** The task prints each
  one, because the report cannot show a decision the parser made.
- **Internal `#tags` are skipped.** Public tags become tags; no category is set.
- **Redirects come from `/{slug}/`**, Ghost's default permalink. A custom
  `routes.yaml` structure needs its redirects added by hand, on the
  **Redirects** page (one by one, or
  [from a CSV file](seo.md#export-and-import-redirects-as-csv)) or
  [over the API](json-api.md#managing-redirects).
- **The file is read whole,** and files over 128 MB are refused up front.

Members, comments, tiers, offers and code injection are not imported; see
[Migrating from Ghost](compare/migrating-from-ghost.md) for what to do about
each.

## The portable JSON envelope

```bash
mix kiln.export.content --out content.json
mix kiln.export.content --type post --state published --out published-posts.json
```

With no `--state`, the export holds every draft, in-review, published and
archived record. A record in a state this release of Kiln doesn't know is left
out. That happens only after Kiln was rolled back from a newer release that added
the state. The task then prints a warning on stderr with the count per type, and
the JSON header carries the same counts:

```json
"kiln_export": { "version": 1, "left_out_unknown_state": { "page": 2 } }
```

```console
Warning: left out 2 record(s) in a state this release of Kiln does not know (page: 2). A newer release wrote them; export them with that release.
```

The key is there only when something was left out, and the importer ignores it. A
CSV has no header, so for CSV the warning is the only notice. To export those
records, run the export on the newer release.

Name one or more `--state`s to narrow it; an unknown
`--state` is refused rather than exporting nothing.

**Each record imports in the state it was exported in.** Published records go
through the ordinary publish transition, so they version, fire and enter
delivery like any publish. Records in review or archived are put back into that
state quietly, by an import-only action. A restore is not new editorial
activity, so it sends no review emails and no webhooks. A state the importer
does not recognise (an older or hand-written envelope) imports as a draft.

```json
{
  "kiln_export": { "version": 1, "exported_at": "...", "types": ["post", "page"] },
  "records": [
    {
      "type": "post", "title": "...", "slug": "...", "locale": "en",
      "state": "published", "blocks": [ ... ], "category": "news",
      "tags": ["guides"], "seo_title": "..."
    }
  ],
  "media": [ { "id": "...", "url": "...", "filename": "...", "alt": "..." } ]
}
```

**References travel by slug, not by uuid.** A uuid is meaningless in the target
database, so an envelope full of them would import as content with every
relationship dropped. Media is the exception — it travels by manifest entry,
which the importer resolves to a URL and sideloads.

`blocks` is the typed-block tree in its storage shape, which is what a create
action accepts on the way back in. An export the importer cannot load is a
report, not a backup.

### What an envelope does not carry

Workflow history, versions, anchors, view counters, comments and form
submissions. Those describe what happened to the content *on this site*; they
are not the content, and replaying an anchor into another system as though it
had happened there would be actively wrong. See `mix kiln.audit.checkpoint` and
the governance exports for that ground.

Media **bytes** are not embedded either. An envelope with base64 images is
unusable at any real site's scale, and the importer sideloads from the
manifest — which does mean **the source must still be reachable** when you
import, or `--skip-media` will keep the blocks pointing at it.

### Scale

The WXR parser reads the whole file into memory and hands it to `xmerl`, which
expands it to a charlist first — roughly **16 bytes per source byte** before the
document tree is built on top. Files past **64 MB are refused up front**, with
the size and the remedy, rather than OOM-killing the VM with no error and no
partial progress:

```
export.xml is 210 MB; the parser's ceiling is 64 MB.
Use WordPress's own split export ... and run this task once per file —
re-running is safe, because what already landed is skipped.
```

Media sideloading runs concurrently, grouped so **no single host sees more than
one in-flight request**. A WordPress export points overwhelmingly at one origin,
so a flat concurrency pool would just be eight parallel requests at the site
you are migrating away from. It also means one origin's images are fetched one
after another, so the media phase of a large single-site export takes as long
as that origin needs: 500 images at a second each is over eight minutes.

**Each image has its own deadline: 60 seconds**, wall clock, for the whole
download (DNS, connect, waiting for a fetch slot, and the body).
The 5-second connect timeout and the 30-second limit on a connection that goes
silent still apply inside it, so a host that is down usually fails an image in
seconds; the 60 seconds catches a server that keeps trickling bytes. An image past the deadline is skipped: its block keeps the
source URL and the report lists it. Every image that did arrive is stored and
linked as usual. The deadline is per image and not per host because a host's
images run in sequence: a shared deadline grows too short as the export grows.
The phase as a whole has no time limit; the progress lines below show it
moving.

The 60 seconds is a trade. An import downloads at most 25 MB per file, and a
file that size arrives inside 60 seconds only at about 420 KB/s sustained (a
10 MB image, the image cap, needs about 170 KB/s). A large file on a slower
origin is skipped, and you upload it by hand (see below).

**A host that stops answering is cut off after three timeouts in a row.** Its
remaining images are reported `:host_unresponsive` without being requested, so
a dead origin costs three timeouts rather than one for every image it holds.
A timeout here is the 60-second deadline or a connect or receive timeout; a
refused connection answers at once and does not count. Any answer
that is not a timeout, a `404` included, resets the count. The log gets one
warning naming the host.

Both phases print progress every 25 items and at the end, for WordPress, Ghost
and envelope imports alike:

```
media: 150/512
records: 400/4000
```

Without that, the entire multi-hour body of a run is silent and there is no way
to tell "working" from "hung on a stalled fetch".

`--drain-media` runs the queued variant jobs before the task exits. Use it when
importing in a one-off container where nothing else consumes the `media`
queue — otherwise the jobs sit `available` and imported images render full size
until a node picks them up.

`--limit` is still the way to try a slice first.

### Images that could not be fetched

The report ends with a list headed `Media that could not be fetched`: one line
per image, its URL and the reason. A failed image never fails its post; the
block keeps the source URL, so the page renders with the image hotlinked from
the old site until you replace it. The reasons you are most likely to see:

| Reason | What happened |
|---|---|
| `{:fetch_timeout, 60000}` | The download was still running at the 60-second deadline. |
| `:host_unresponsive` | Not requested: the host had already timed out three times in a row. |
| `{:http_status, 404}` (or another status) | The origin answered, but not with the file. |
| `:too_large` | Over the 25 MB download cap, or over the cap for its kind once stored (10 MB for an image). |
| `{:fetch_crashed, kind}`, `{:exception, kind}` or `{:exit, kind}` | The fetch or the store raised or exited. `kind` names what it raised, not its message, which can quote the image's URL. That image is skipped; the run carries on. |
| `:too_many_outbound_requests` | The node had too many background tasks running to start the fetch. |

**Re-running does not retry them.** A re-run skips every post that already
exists, and it only fetches images for the posts it is about to create. Upload
each listed image to the media library yourself, then replace the image in the
posts that use it (or set it as the featured image).

### Uses

- Moving a site between Kiln instances
- Seeding a staging environment from production content
- A portable copy that does not depend on this database
- Org-level content portability for the managed offering (#334)

## CSV, for flat types

The JSON envelope is lossless and unreadable; CSV is readable and lossy. It is
the format an editor can actually round-trip through a spreadsheet, and it is
deliberately narrow so the lossiness is never silent.

```bash
mix kiln.export.content --format csv --type listing --out listings.csv
# edit in a spreadsheet
mix kiln.import.content listings.csv --type listing --dry-run
```

```
title,slug,locale,state,city,seats
Leeds site,leeds,en,published,Leeds,40
```

`title`, `slug`, `locale`, `state`, then one column per field in its declared
order.

**One type per file.** A CSV has one header row, so `--type` is required in both
directions.

**Prose is refused, not flattened.** A type whose records carry blocks errors
out and names the offending slugs. Rendering a rich-text body to a cell loses
its structure, and the editor who then re-imports that file has silently deleted
their own formatting — `--format json` is the answer for those types.

**An unknown column is an error.** A header typo (`Seats`, or `city ` with a
trailing space) would otherwise import every row with that field silently empty,
which is the likeliest spreadsheet mistake and the hardest to spot afterwards.

**Spreadsheet-safe both ways.** Values are RFC 4180 quoted, and a cell starting
`=`, `+`, `-`, `@` is prefixed with `'` so no spreadsheet executes it as a
formula. The reader undoes exactly that, so `=SUM(A1:A9)` survives a round trip
unchanged while a genuine `'tis` keeps its apostrophe. A UTF-8 BOM — which both
Excel and Google Sheets write — is stripped, and a quoted field that never
closes (a truncated download) is refused rather than half-imported.

Import goes through the same write path, conflict policy, dry run and report as
every other import — so re-importing an unchanged file skips every row.

## Re-running, and what happens on a collision

Matching is by `(slug, locale)` — the identity the database enforces.

| Situation | `--on-conflict skip` (default) | `--on-conflict error` |
|---|---|---|
| A live record has the slug | skipped | reported as failed |
| A **trashed** record has the slug | reported as failed | reported as failed |
| Nothing has the slug | created | created |

The trashed case is called out because `destroy` is a soft delete: the row and
its unique index survive while the ordinary read hides it. Without the check
the importer would plan a create and the database would refuse it with a bare
`slug: has already been taken`, which points at nothing. Restore the record or
purge it, then re-run.

**There is no overwrite mode.** A second import silently replacing edits an
author made after the first one is not recoverable through any UI. Content sync
is a different problem from content migration, and conflating them is how
people lose work.

## Authorization

Every read and write runs under `--actor`'s own policies. An export contains
exactly what that user could have read through the UI, and an import can only
create what they could have created by hand. Neither is a way around
authorization — an export endpoint that bypassed policy would be the most
efficient exfiltration primitive in the system.

Media sideloading fetches URLs that came from a file someone uploaded, so it
goes through `KilnCMS.SafeFetch` — the same path as oEmbed resolution. That
resolves the host once, checks the answer, and connects to that *literal
address* with SNI pointed back at the real name, which is what stops a name
being re-resolved to `169.254.169.254` between the check and the connection.
Redirects are refused rather than followed (a followed redirect is a fresh
resolution the pin never sees), and the body is capped. Each fetch also runs
under the importer's 60-second deadline, which covers DNS, the connect, waiting
for a SafeFetch pool slot and the body, but not storing the file or
creating its media item: a fetch cut off at the deadline has written nothing.

## Extending to another source

`KilnCMS.Portability.Import` takes a source-neutral shape.
`KilnCMS.Portability.WXR` produces it from WordPress and
`KilnCMS.Portability.Ghost` from Ghost; a Drupal importer only has to produce
the same shape to get the dry run, the conflict
policy, the media sideloading, the redirects and the report for free.

`KilnCMS.Blocks.Html` is the shared HTML → blocks adapter, and is deliberately
the only place HTML is read back into structure.

## Related

- [media-pipeline.md](media-pipeline.md) — what happens to a sideloaded asset
- [redirects](../lib/kiln_cms/cms/redirects.ex) — how an imported permalink resolves
- #472 — 404 capture, the other half of the migration story
