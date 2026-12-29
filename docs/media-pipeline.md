# Media pipeline

Uploads are validated from their **bytes** (allowed raster formats only, a
decompression-bomb pixel budget), re-encoded with **all metadata stripped**
(EXIF/GPS/device — privacy #215), and stored in object storage (local dev or
S3/MinIO). A background worker (`Media.VariantWorker`) then derives the
processing outputs; originals of non-raster uploads are simply served as-is.

The library also holds **documents** (PDF, #481) — see below; everything
through "Alt text and usage tracking" describes the image side, which is
unchanged.

libvips' **untrusted loaders** (the ones it has not fuzzed: SVG, CSV, raw,
its own `.v` format, and in fuller builds ImageMagick, MATLAB, FITS and others)
are blocked for the whole VM when the application boots
(`Vix.Vips.block_untrusted_set/1` in `KilnCMS.Application`), and the Docker
image exports `VIPS_BLOCK_UNTRUSTED=1` as well. libvips picks a loader by
sniffing the bytes, so without the block an upload would reach one of them
before the format check rejected it. No accepted format needs one, and there is
no setting to unblock them.

## Derived variants

| label    | kind                    | size            |
|----------|-------------------------|-----------------|
| `thumb`  | downscale (same aspect) | 400w            |
| `medium` | downscale (same aspect) | 1024w           |
| `card`   | **focal-aware crop**    | 800×450 (16:9)  |

Downscales never upscale; the crop is skipped when the source is smaller than
its box. Public delivery builds responsive `srcset`s from the downscales plus
the original — **cropped variants are excluded** (a different aspect ratio in
an `srcset` would let the browser pick the wrong framing); consumers ask for
crops by label from the `variants` map (JSON:API/GraphQL expose it).

The `thumb` variant is also the preview in the editor: the media library's
grid, and the reference picker's rows, which show each record's featured
image (#3223). The grid falls back to the original when an image has no
`thumb`; the picker does so only for an image no wider than 400 px (which
never gets a `thumb`, since variants never upscale) and otherwise shows
nothing. `KilnCMSWeb.MediaComponents.thumb_src/2` holds the
rule for both.

### When a media job cannot read the original

Variants are made by `KilnCMS.Media.VariantWorker`, and a video's or audio
file's duration and poster by `KilnCMS.Media.AVWorker` (see "Duration and
poster frames" under [Video and audio](#video-and-audio-494)). Both run on
the `:media` Oban queue after upload and read the original back from
storage. What they do when that read fails depends on why (#3066, #3295):

- **The file is gone, and the store is there.** There is nothing to derive
  from, so the job completes and logs a warning: "Variant processing for media
  (id): original unreadable (…); nothing to derive." or "A/V processing for
  media (id): original unreadable (…); nothing to probe." A store says so with
  an S3 `404` whose code is `NoSuchKey`, a `:not_found` from an image backend
  or a storage adapter of your own, or, on the Local adapter, a missing file
  in a directory that holds other files.
- **Anything else.** An object-store timeout or `5xx`, an S3 `403`, a full
  temp disk, a bucket that doesn't exist, a `404` that doesn't say what is
  missing, or a Local media directory whose volume isn't mounted
  ([Volume markers](#volume-markers)). The job logs "… could not read its
  original (…); will retry." and fails, so Oban retries it.

A result that can't be stored, a full disk while encoding and an ffmpeg run
that hits its time limit are retried the same way. Each logs its own warning
that ends in "will retry." An image the encoder refuses, or a file ffprobe
can't read, is finished: trying again would give the same answer.

Both workers allow 3 attempts, spread over about a minute by Oban's default
backoff. After the third, Oban discards the job, and the
[sweep](#after-a-storage-outage) takes over. Each failed attempt is an Oban
job error, so error tracking (Sentry, when configured) records it.

Until a Local volume has [its marker](#volume-markers), Kiln can't recognize one
case: a mount point that was written to while its volume was away. The directory
then holds files, so an original that is only on the missing volume reads as
gone, and the item is finished without its poster or variants. Mount the volume,
then [ask again by hand](#process-media-again-by-hand).

`VariantWorker` reads nothing for an item whose audience is not `:public`: its
original is in private storage, so there is nothing at its public key, and a
public variant would publish what the gate withholds. The job completes.

### After a storage outage

Kiln records on the item itself that it still needs its poster, duration or
variants: at upload, after a rotate, a flip or a moved focal point, when a
video is made public again, and for a bulk run. The record is cleared only
when a job finishes, so an outage that outlasts the job's attempts doesn't
lose the work (#3295). Nobody has to do anything once storage is back.

`KilnCMS.Media.DeriveSweepWorker` runs at 35 minutes past each hour
([`KILN_MEDIA_DERIVE_SWEEP_CRON`](environment-variables.md)) on the
`media_maintenance` queue. Each run:

1. **Checks each store that has items waiting**, with a one-byte read and 10
   seconds to answer. The items of a store that doesn't answer wait for the
   next run, and no attempt is counted. An image backend is not checked; its
   items go straight to step 2.
2. **Queues up to 50 items per site** on the `:media` queue, at the lowest
   priority, those waiting longest since their last attempt first. An item is
   left to its own job for the first hour, and skipped while a job for it is
   waiting or running.

An item that keeps failing is tried again after 1 hour, then 2, 4, 8, 16 and
from then on every 24. A trashed item is not tried until it is restored, and a
[quarantined upload](#the-deferred-strip-behind-a-quarantine-1122) not until
its metadata strip releases it. The same run also asks for that strip again when
it is overdue ([A held upload whose strip ran out of
attempts](#a-held-upload-whose-strip-ran-out-of-attempts)).

**When it gives up.** An item is given up on once an attempt made 32 days or
more after it was asked for has also failed. One error in the log then names the
item, and Kiln stops asking until something asks again. An item whose store
doesn't answer can't be attempted, so it is never given up on: it waits for as
long as the store is away, and the sweep's warning repeats on every run.

Each run also gives a Local media volume [its marker](#volume-markers) if it has
none, and logs an error while a marked one is away.

Each run also deletes what a killed job left in the temp directory of the node
it runs on: `kiln-av-<uuid>`, `kiln-avstrip-<uuid>`, `kiln-variant-<uuid>`, `kiln-encode-<uuid>` and
`kiln-poster-<uuid>` files that nothing has written to for a day.

What the log lines mean, and what to do:

| Log line | What to do |
| --- | --- |
| "Media derive sweep: (store) did not answer (…); its items wait for the next run." (warning) | Bring the store back. The brackets hold the reason: `timeout`, `HTTP 503`, or "no such bucket, or an empty directory", which means a volume that isn't mounted or a wrong bucket name. The line repeats every run until the store answers. |
| "Media (id) ((filename)) of site (id) has been waiting for its poster, duration or variants since (time) and is given up on after (n) more attempt(s). …" (error) | Fix the store the line names, then [ask again by hand](#process-media-again-by-hand). |
| "Media (id): the file (key) in (store) is no longer used but could not be deleted (…). It stays there until it is deleted by hand." (warning) | Delete that key from that store. No item uses the file and nothing deletes it later. |
| "Media (id) was restricted to an audience, but the file (key) it used before in (store) could not be deleted (…), so it can still be fetched at its old address." (warning), sometimes followed by "A queued job tries again." | Nothing yet: a job deletes it again later. See "The public copy of a restricted item" under [Gated documents](#gated-documents). |
| "Media (id) was restricted to an audience, but (n) of the public files it used before could not be deleted after every attempt, and can still be fetched by anyone who has their old addresses. …" (error) | Fix the store, then use **Try again** on the item in the media library, or delete the keys the line lists from the store it names. |
| "Media (id) was restricted to an audience, and after every attempt it is not known whether the public files it used before are deleted: the last attempt did not finish. …" (error) | The last attempt could not read the item or stopped part-way, usually because the database was away. Look for the keys the line lists in the store it names and delete any that are there, or use **Try again** on the item. |
| "Media (id): the public files it used before it was restricted are deleted (…), but that could not be recorded on the item (…). …" (error) | The files are gone. If the item still says "Still public", use **Try again** to clear it. |
| "PublicCopyRemoval refused a job whose arguments do not match media (id): …" (error) | The job named another site or storage profile than the item has, and deleted nothing. If the item says "Still public" in the media library, use **Try again** there. |
| "Media (id): recording its derived files failed, and whether its row lists them could not be checked (…). …", or "changing its audience failed, and whether its row names the copy (key) in (store) could not be checked (…). …" (warning) | The database went away during the write. Once it is back, check whether the item still uses each key the line names, and delete the ones it doesn't from that store. |
| "Media (id): could not record that it needs deriving (…). Its job is still queued, but nothing asks again if that job fails." (warning) | Nothing, unless the item ends up without its poster, duration or variants. Then ask again by hand. |
| "media derive sweep failed for site (id): …" (error) | The other sites were still swept. The job fails too, naming the sites, and the next run tries again. If it repeats, the message says what is wrong. |

The store is named as "the operator's store", "the site's own store (storage
profile (id), site (id))" or "the image backend (name)", followed by "public
copy" or "private copy". On the operator's S3 storage those are `S3_BUCKET`
and `S3_PRIVATE_BUCKET`; on the Local adapter, the public and private
directories.

The recovered poster and duration show in the media library. A video or audio
block takes the duration when the item is chosen, so a block placed before the
recovery has none until the item is chosen again.

### Trashed before it was processed

A job that finds its item in the trash ends without doing anything, and a
restore queues no new one. The item still says what it needs, so the
[sweep](#after-a-storage-outage) does the work after the restore (#3901):

- **An image, audio or video file** gets its variants, duration or poster on
  the first run after the restore, so usually within the hour. The original is
  served meanwhile.
- **A held audio or video upload** gets its metadata strip on the same run and
  stays held until then. If the sweep had already asked for that strip before
  the item was trashed, the wait since that attempt still applies: half as long
  as the upload had been held by then, up to 7 days.

The wait is longer if the file was uploaded less than an hour ago (the sweep
leaves it alone for that hour), its store doesn't answer, more than 50 items of
the site are waiting, or the item had already failed (the sweep's backoff). With
`KILN_MEDIA_DERIVE_SWEEP_CRON=false` nothing picks these up: run
`mix kiln.media.regenerate_variants` for images and `mix kiln.media.reprocess_av`
for audio and video. Neither strips a held upload, so delete that one and upload
the file again.

### Process media again by hand

The sweep knows only the items that asked since the upgrade that added it
(#3295). Ask by hand for the rest: items uploaded before that upgrade, items
the sweep gave up on, and audio and video processed while ffmpeg wasn't
installed (a run without ffmpeg counts as finished).

**Audio and video.**

1. Check that storage answers and that the nodes that run the `:media` queue
   have ffmpeg.
2. Run the command for the default site:

   ```bash
   mix kiln.media.reprocess_av
   ```

   On a release, which has no `mix`:

   ```bash
   bin/kiln_cms rpc 'KilnCMS.Release.reprocess_av()'
   ```

   It prints what it did:

   ```
   Enqueued 3 of 3 audio/video item(s) missing a duration or a poster (41 scanned) in org 00000000-0000-0000-0000-000000000001. Watch the :media queue.
   ```

3. With several sites, run it for each one, with `--org <uuid>`, or on a
   release for all of them at once:

   ```bash
   bin/kiln_cms rpc 'Enum.each(KilnCMS.Accounts.list_org_ids(), &KilnCMS.Release.reprocess_av(org: &1))'
   ```

It picks every audio or video item with no duration, and every public video
with no poster. An item that has both is left alone, and a poster an item
already has is never replaced. The second number in the report can be higher
than the first: an item with a job already waiting is not queued twice.

- "ffprobe or ffmpeg is not installed on this node. …" is a warning. The jobs
  are queued anyway, and add nothing unless the node that runs them has both.
- "This needs the running application …": you used `eval`. Use `rpc`.
- A file that never yields a duration or a poster is queued again on every
  run, so don't put the command on a schedule.

**Images.** Run `mix kiln.media.regenerate_variants`
([Bulk regeneration](#bulk-regeneration)), which picks up an image that never
got its variants. Two kinds need `--all`: a GIF, and an image that was rotated,
flipped or given a new focal point, because it still has its earlier variants
and so counts as done. **Regenerate variants** on `/media` always does all of
the site's images, and is the way to do it on a release.

## Modern formats (#473)

Every variant is written **once per output format**: the source's own format,
plus each configured alternate. WebP is on by default; AVIF is opt-in because
encoding it costs roughly an order of magnitude more CPU per image, which is a
real bill on a bulk regeneration.

```elixir
config :kiln_cms, :image_variants,
  formats: [:webp],     # add :avif to opt in
  webp_quality: 82,
  avif_quality: 50,     # AVIF's scale isn't JPEG's — 50 ≈ WebP 80
  jpg_quality: 82
```

Quality applies to the **lossy** formats only. There is no `png_quality`:
libvips has no quality knob for PNG (it has `compression`) and `Image.write`
discards `:quality` for it outright, so offering the setting would mean a
config value that silently does nothing. A quality outside `1..100`, or a
non-integer (`System.get_env/1` returns strings), falls back to the default
rather than being passed through — a rejected write produces *no* variant, so
the alternative to clamping is a config typo emptying the library.

Keys in the `variants` map name exactly one file. The **bare label** is the
source format — that is the `<img src>` fallback, and it is how every map
written before #473 is keyed — and alternates take a `<label>.<format>` suffix:

```
thumb        image/jpeg   /uploads/…-thumb.jpg
thumb.webp   image/webp   /uploads/…-thumb.webp
card         image/jpeg   /uploads/…-card.jpg
card.webp    image/webp   /uploads/…-card.webp
full.webp    image/webp   /uploads/…-full.webp
```

`full` is a full-size re-encode written in the **alternate formats only** — the
source-format equivalent is the original itself. It exists because a matching
`<source>` *replaces* the `<img>`'s srcset rather than adding to it: without a
candidate at the original's width, a WebP-capable browser could never reach
anything wider than the largest downscale, and every content image would
quietly render smaller than it did before.

Each entry carries its own `content_type`, which is what a `<picture>`
`<source type=…>` needs. A source format that is *also* a configured alternate
(a WebP upload with WebP variants) is written **once**, under the bare label —
two identical files under two keys would double storage and put the same bytes
in a `<picture>` twice. Animated sources (GIF) get no alternates: variants are
already flattened stills, so transcoding would spend encoder time producing a
second still of an image whose animation is the point.

An unknown format name in config is dropped rather than raising — a typo should
cost the site its WebP variants, not its uploads. A format whose encoder is
missing from the libvips build fails that one write and leaves the rest,
including the source-format fallback.

A failed **full-size** write is additionally *recorded*, on the item's
`variant_failures` map (#1000) — full-size only, for now: a failed
`thumb.avif` is still logged and nothing more, so an item can still be
re-enqueued on every run when a responsive label's encoder is missing (#1036). Without that record, "no `full.webp`" is
ambiguous: it means either "the write has not happened yet" — which a
regeneration should repair — or "this source can never be encoded to WebP",
which it should leave alone. A 17000px panorama is past libvips' 16383px WebP
ceiling and will never gain one, and re-decoding it on every run is the standing
tax `Regeneration` exists to avoid. The map is rewritten on every run rather
than merged, so a libvips upgrade that gains an encoder, or a re-crop that
brings the source under the ceiling, clears it. It is not part of the headless
surface.

### Delivery renders `<picture>`

`KilnCMS.Media.Presentation` exposes the two halves separately, and the split is
the point:

* `srcset/1` — the **source-format** downscales plus the original. A browser
  picks from a `srcset` on width alone, so mixing encodings there would hand a
  WebP-less client a WebP, and offer two entries at the same width to choose
  between arbitrarily.
* `sources/1` — one `srcset` per **alternate** encoding (a key with a format
  suffix), each tagged with its `type`, **most efficient first** (AVIF, then
  WebP). That ordering is the whole contract of `<picture>`: the browser takes
  the first `type` it supports and stops looking. A WebP *upload* therefore gets
  no `<source>` at all — its variants are already the `<img>` fallback, and
  offering them again would only drop the original from consideration.

A format is offered **only when its ladder reaches the item's own width**
(#919). The replacement semantics above cut both ways: a `<source>` whose
alternates stop short of the original does not merely miss the top rung, it
takes the original out of consideration for every browser supporting that
format. `full.<format>` normally carries that rung, and a write that fails is
dropped with only a log line — so a 17000×2000 panorama whose `full.webp`
exceeds libvips' WebP dimension limit would otherwise keep emitting
`<source type="image/webp" srcset="…thumb 400w, …medium 1024w">`, and every
WebP-capable browser would upscale a 1024px render of it.

Suppression is not free, and costs more than the codec: blocks render
`sizes="(max-width: 768px) 100vw, 768px"`, so a 2x display wants ~1536px and
picks the **original** off the `<img>` ladder — a full-resolution download where
the buggy `<source>` served a 1024px WebP. It is still the right trade (it is
what every WebP-less browser already gets, and the alternative is a visibly
upscaled image), but the real remedy is making sure `full.<format>` exists.
The check is per format, so losing WebP's top rung does not cost AVIF its
`<source>`.

Image and gallery blocks render a `<picture>` wrapping the existing `<img>`. An
item with no alternates produces no `<source>` elements, so the markup degrades
to exactly the `<img>` that was there before.

### Bulk regeneration

A configuration change only ever reaches images uploaded after it. To roll it
out over the existing library:

```bash
mix kiln.media.regenerate_variants          # only what's missing (a format rollout)
mix kiln.media.regenerate_variants --all    # everything (a quality/width change)
```

Admins can do the same from **`/media` → Regenerate variants**.

An image whose recorded size is over the pixel cap (`max_pixels`, 50 MP) is
skipped and counted, not enqueued: its job would read the original only to
refuse it, and for an image backend's item that read is an API download,
repeated on every run.

Both enqueue `KilnCMS.Media.VariantWorker` on the throttled `:media` Oban queue
rather than processing inline, and at the **lowest Oban priority** — `:media`
is a concurrency-3 queue shared with upload processing and video probes, and
jobs are otherwise fetched in id order, so an un-deprioritised bulk run would
sit ahead of every subsequent upload for hours. The admin button runs the scan
itself in a supervised task, because Oban's unique inserts are one transaction
per row and a large library would otherwise block the LiveView past its
heartbeat.

Jobs are unique per item for an hour, keyed with a `"source" => "regenerate"`
marker so they dedupe against *other regeneration runs* only: Oban's default
unique states include `:completed`, so without it every image uploaded in the
previous hour would collide with its own upload job and be silently skipped.

Each run replaces the variant map wholesale and then **deletes the blobs the old
map named** — every other deletion path in Kiln reads the *current* map, so
without that a single run over a large library would orphan tens of thousands
of files nothing could ever find again. **Originals are never rewritten** —
published snapshots and fired artifacts point at them by key.

"Missing only" means *nothing a run would add*, not *has every format*: an
animated GIF (which gets no alternates by design) and an image narrower than
every responsive target (which produces no variants at all) both count as
current, or the rollout mode would re-decode them on every run for ever.

## Focal point

Every image carries a focal point (`focal_x`/`focal_y`, fractions of the
dimensions, default center). Editors set it by **clicking the preview** in the
media library (`/media`); changing it regenerates the focal-aware crops, and
public delivery emits `object-position` on image blocks so any theme cropping
via `object-fit` keeps the subject in frame. Both fields ride the public media
APIs for headless consumers.

## In-admin editing

The media detail panel offers **rotate left/right** and **flip
horizontal/vertical** (`Media.Transform`). Edits write the result under a
**new storage key** and repoint the item — the previous file is deliberately
kept, because published content embeds media snapshots captured at write time
and fired artifacts keep serving the old URL until re-publish. The focal point
is carried through the geometry (rotating the image rotates the point), and
variants regenerate from the edited original.

## Upload an image from the image picker

You can add a new photo to a page without leaving the editor: the image
picker has its own upload area. You need to be an editor or admin who may
edit the document; nobody else sees the upload area.

1. Open the document in the editor and open the image picker for what you
   want to fill:
   - **Featured image** or **Social image** in the **Settings** tab: choose
     **Choose from library**.
   - An image block: **Choose from library**.
   - A media field: **Choose from library**, or **Replace** once it has an
     image.
   - A gallery block or gallery field: **Add images**.
   - A new image block at the end of the page: **Media library** in the
     editor's top bar.

   The picker opens as a drawer on the right, titled for what it fills
   (*Featured image*, *Choose a social image*, *Choose an image*, *Add
   images to the gallery* or *Insert an image*). If Unsplash is turned on,
   the drawer has **Library** and **Unsplash** tabs; the upload area is on
   **Library**.
2. At the top of the library, click **Upload an image** (**Upload images** in
   a gallery) and choose a file, or drop one on it. The hint under it lists
   what it takes: *JPG, PNG, WebP or GIF up to 10 MB*.
3. While it uploads, a row reads *Uploading hero.png… 40%* with a progress
   bar and a **Cancel** button.
4. When it finishes, the image is used straight away:
   - for a featured image, a social image, an image block or a media field,
     it is set and the drawer closes (from **Media library**, it becomes a
     new image block). The **Featured image** field shows the
     thumbnail, the file name and **Remove**.
   - for a gallery, it joins the selection (*2 images selected*) and the
     drawer stays open. Upload or pick more, then choose **Add to gallery**.
5. Save as usual. A draft autosaves; on a published page, a **Settings**
   change such as the featured image waits for **Save**.

Every upload is also added to the media library, through the same pipeline as
an upload at **Media** (`KilnCMS.Media.Ingest`): the size cap, the metadata
strip and the derived variants. It arrives without alt text. For an image
block, write the description in the block's **Alt text** field; a site that
requires alt text refuses to publish without it
([Alt text is enforced at publish](#alt-text-is-enforced-at-publish-not-at-upload)).

A few things to know:

- **Closing the drawer cancels** an upload that hasn't finished. In a
  single-image picker the first file to finish is the one used: the drawer
  closes and any other file still uploading is canceled.
- **The library lists the 500 most recent images**; search reaches the rest.
  The **Featured image** field shows its image, with **Remove**, however old
  it is.
- **The file is checked on the server** before anything is stored, so a PDF
  renamed `.png` is refused rather than becoming a featured image.
- **The Branding page's library drawer** has no upload area. Use the
  **Upload** button beside **Choose from library** there instead.
- **Pasting or dropping an image into a text block** is a different path: it
  adds a new image block after that block
  ([Pictures](editor-shortcuts.md#pictures)).

### What can go wrong

A file the browser refuses stays in the list as *hero.png couldn't be
uploaded:* and a reason, with **Dismiss**:

| Reason | Meaning |
|---|---|
| *too large (max 10 MB)* | The file is over the image size cap. |
| *not an image type this editor accepts* | Not a `.jpg`, `.jpeg`, `.png`, `.webp` or `.gif` file. |
| *too many files at once (max 8)* | More than eight files in one go. |

A file the server refuses shows a flash, *Couldn't upload hero.png:* and a
reason, stores nothing, and leaves the drawer open:

| Reason | Meaning |
|---|---|
| *unsupported file format* | The bytes are not an image Kiln accepts, whatever the file name says. |
| *image dimensions are too large* | Over the decompression-bomb pixel budget. Resize it and try again. |
| *couldn't be stored* or *couldn't be saved* | Storage or the database failed. Try again; if it persists, an operator should check storage. |
| *wasn't stored — this site's own object storage can't be used right now…* | The site's own bucket is unreachable. An admin can check it under **Integrations → Object storage** ([Per-site buckets](#per-site-buckets-1559)). |

*You don't have permission to add images here.* means you may no longer edit
the document, usually because your role changed after the editor opened.

## On-the-fly transforms

The fixed variants above cover Kiln's own templates. Anything else — a 16:9
card at 1080px, a square avatar, an AVIF for a browser that takes one — is a
**transform URL**, rendered on first request and cached:

```
GET /media/<id>/t/w_1080,ar_16:9,fm_auto,v_3f2a9c01
```

The `<ops>` segment is `key_value` pairs joined by commas:

| Key | Values | Meaning |
|---|---|---|
| `w`, `h` | 1–4000 | Width, height in CSS px. |
| `ar` | `a:b`, each 1–99 | Aspect ratio (width:height), instead of `h`. |
| `dpr` | `1`, `2`, `3` | Device-pixel ratio; multiplies `w`/`h`. |
| `fit` | `cover` (default), `contain` | Fill the box and crop, or fit inside it uncropped. |
| `crop` | `focal` (default), `center`, `top`, `bottom`, `left`, `right` | Where a `cover` crop is anchored — by default on the [focal point](#focal-point). |
| `fm` | `auto`, `jpg`, `png`, `webp`, `avif` | Output format; default is the source's (a GIF's is PNG). `auto` picks from `Accept` and adds `Vary: Accept`. |
| `q` | 1–100 | Quality, lossy formats only; defaults to the variant qualities above. |
| `v` | 8 hex digits | Version pin — see *Caching*. |
| `s` | 22 characters | Signature — see *Bounds*. |

Output is **never upscaled**: a box larger than the source (or than the
largest crop window of the requested ratio) comes back at the largest size
the source can supply, in the requested shape. Animated GIFs become a still of
their first frame. Only JPEG, PNG, WebP and GIF originals transform; anything
else is a 422.

**Don't hand-build these URLs.** The builders do the snapping, versioning and
signing: `KilnCMS.Media.ImageTransform.url/2` / `srcset/3` and the
`<KilnCMSWeb.MediaComponents.transform_img>` component inside Kiln,
`transformPath` / `client.imageUrl` in the JS SDK and `KilnClient.image_url/2`
in the Elixir client. All three are held to the same checked-in test vectors
(`clients/js/test/fixtures/image_transform_vectors.json`).

### Bounds

Every distinct parameter set is a decode, a resize and an encode, so an open
transform endpoint is a CPU and storage amplifier. It is bounded at every
layer:

- **Unsigned URLs are held to an allowlist.** `w`/`h` must come from the size
  ladder (`16 32 48 64 96 128 256 384 640 750 828 1080 1200 1920 2048 3840`),
  `ar` from `1:1 4:3 3:4 3:2 2:3 4:5 5:4 16:9 9:16 21:9`, `q` from `50 75 90`.
  Anything else is a 400 that names the allowed values. The SDK builders snap
  up to the ladder, so a browser-side caller never meets it.
- **Signed URLs may use any value within the hard limits.** `s` is
  HMAC-SHA256 over `"<id>/<canonical ops>"`, truncated to 16 bytes and
  base64url-encoded. The key is `KILN_IMAGE_TRANSFORM_KEY` when set (share it
  with a *server-side* frontend so it can sign), else derived from
  `SECRET_KEY_BASE`, which only code running inside Kiln can compute: a theme
  or overlay rendering `<KilnCMSWeb.MediaComponents.transform_img>` (or
  calling `ImageTransform.url/2`). Kiln's stock templates sign nothing; they
  serve the stored variants.
  A bad signature is a 403. A derived key changes with `SECRET_KEY_BASE`, so
  rotating that secret turns every signed URL already rendered into a 403;
  set `KILN_IMAGE_TRANSFORM_KEY` to keep the two apart
  ([Signed image URLs](secrets-rotation.md#signed-image-urls)). `KILN_IMAGE_TRANSFORM_UNSIGNED=false` turns the
  allowlist path off, so only signed URLs serve.
- **Hard limits apply to both.** No output side over 4000px after `dpr` (a box
  is shrunk as a whole, keeping its ratio), and no source over the upload pixel
  cap (`config :kiln_cms, :media, max_pixels:`, 50 MP) — refused from the
  recorded dimensions before anything is decoded, and re-checked on the
  decoded header.
- **Refusals are cheap.** Parameters and signature are checked before the item
  is read at all, so a malformed or unauthorized request costs no database or
  storage work.
- **Renders are metered.** Every request spends the per-IP `:media_transform`
  bucket (1,200/min); a cache *miss* also spends `:media_render` (120/min) —
  the actual cost bound — and waits for a slot in `KilnCMS.Media.TransformGate`,
  which caps concurrent renders per node (half the schedulers, at least 2). A
  request that can't get a slot within 10 s is a 503 with `Retry-After`.
- **Storage is budgeted per item.** An item keeps at most 200 derivatives;
  past that a transform is still rendered and served but not kept.

All of it is tunable:

```elixir
config :kiln_cms, :image_transforms,
  allow_unsigned: true,                 # KILN_IMAGE_TRANSFORM_UNSIGNED
  signing_key: nil,                     # KILN_IMAGE_TRANSFORM_KEY
  auto_avif: false,                     # KILN_IMAGE_TRANSFORM_AUTO_AVIF
  sizes: [16, 32, 48, 64, 96, 128, 256, 384, 640, 750, 828, 1080, 1200, 1920, 2048, 3840],
  aspect_ratios: ~w(1:1 4:3 3:4 3:2 2:3 4:5 5:4 16:9 9:16 21:9),
  unsigned_qualities: [50, 75, 90],
  max_dimension: 4000,
  max_source_pixels: 50_000_000,        # default: the upload cap
  max_derivatives_per_item: 200,
  max_concurrency: 4,                   # default: half the schedulers, min 2
  queue_timeout: 10_000,
  max_queue: 64
```

Change `sizes` and the SDKs need the same ladder (`sizes:` option on each
builder), or their snapped URLs will 400.

### Caching

A transform is cached twice, once per layer:

- **Derivatives**, in blob storage next to the originals (`t-<digest>.<ext>`,
  private storage for an item outside the `:public` audience). The key is a
  digest of *what is rendered* — the original's storage key, the crop window,
  the output size, format and quality — so `w_800,dpr_2` and `w_1600` share one
  file, as does every width past the source's own. A rotate or replace (new
  storage key) or a focal move (new crop window) simply misses, so a
  derivative is never stale. `KilnCMS.CMS.MediaDerivative` rows record each
  one, so the budget can be counted, derivatives the item can no longer
  produce are deleted before they count against it, and a permanent delete
  from the media library removes them with the original.
- **HTTP.** The response carries a strong `ETag` (the digest; `If-None-Match`
  is answered from the plan alone, without touching storage). `v` is a hash of
  the item's `url` and focal point — the two things that change a transform's
  pixels for a given URL — computed by every builder from fields the public
  APIs already return. A URL whose `v` matches is served
  `public, max-age=31536000, immutable`; one with no `v` or a stale one gets
  the current image with `public, max-age=300`. An item outside the `:public`
  audience is `private, no-store`, like its download.

Put a CDN in front as for originals (below). `fm_auto` responses vary on
`Accept`; a CDN that ignores `Vary` should be given explicit `fm_webp`/`fm_jpg`
URLs instead.

### Visibility

`/media/:id/t/…` reads the item through the same policy-checked read as
`/media/:id/download` (`MediaDownloadController.readable_item/2`), under the
session's actor: a gated item is a 404 to anyone without its audience, and a
quarantined upload is a 404 to everyone, editors included.

## Alt text and usage tracking

`MediaItem.alt` has always existed and has always been optional, which means it
is missing on exactly the images nobody thought about. Two things address that
(#403).

### Alt text is enforced at publish, not at upload

Off by default:

```elixir
config :kiln_cms, :media, require_alt_text: true
```

With it on, `:publish` and `:publish_scheduled` are refused when the document
contains an image block whose `alt` is blank, and the error names every
offending image at once so an editor can fix them in one pass.

**It checks the alt that actually renders** — the *block's* `alt` field. That is
what the image block's renderer and `KilnCMSWeb.BlockComponents` emit; the
library item's `MediaItem.alt` is the editor's default when inserting an image,
not what ships. Checking the library row instead would get it wrong in both
directions: refusing a page whose block carries a perfectly good description
because the library row is blank, and publishing a page that renders `alt=""`
because some library row happens to be filled in. An image pasted in by URL,
with no library item at all, is checked the same way.

Publish rather than upload, deliberately: what matters is whether the
*published page* is readable. A required field on upload blocks a bulk import,
has nothing sensible to say about decorative images, and makes every item
already in the library retroactively invalid.

**`decorative` is an answer, not an omission.** A divider, a texture, an image
that only repeats the sentence beside it — those correctly have *no* alt text,
which HTML spells `alt=""`. The flag on the media item records that as a
decision, so a blank block alt is accepted when the block points at an item
marked decorative. Without somewhere to say it, "deliberately silent" is
indistinguishable from "nobody got round to it".

Editing an *already published* document does not re-run this check — the gate is
on the publish actions. Tightening that is tracked separately.

### "Used by"

The media detail drawer lists the documents that reference an item, and the
delete confirmation says how many there are, so an editor can see what a delete
or a replace affects before doing it.

This reads the same `Firing.ReferenceEdge` graph the re-fire wave already
maintains, extended to record `content -> media` edges — an exact answer from one
indexed lookup rather than a scan of every document's block tree. Media is a
reference *target* only: a media item is not a document, has no artifacts and
never fires, so it is never a `from_type`.

Three reference sites are tracked: image-shaped block fields (any field named
`…media_id` or `…image_id`), a document's `featured_image_id`, and `:media`
custom fields (every image of a gallery field). Edges are rebuilt from scratch on every fire, so removing a
reference removes the usage.

> **Published references only.** Edges are written when a document **fires**,
> which happens on publish — so an image used only by never-published drafts
> reports as unused. Deletes are soft (AshArchival), so a restore covers the
> mistake either way.

The drawer lists at most 25 referrers plus a total, because a site logo can be
referenced by every document on the site and each one costs its own fetch.

## Documents (#481, #808)

The media library also accepts **documents** — PDF in v1, joined by office
formats and zip archives in #808 — uploaded through the same `/media` picker
(`.pdf`/`.docx`/`.xlsx`/`.pptx`/`.doc`/`.xls`/`.ppt`/`.zip` alongside the
image extensions), byte-validated by `KilnCMS.DocumentProcessor` the same way
images are by `ImageProcessor` (a magic-byte check, never the client's
claimed filename/MIME — deny-by-default). A document has no `width`/`height`
(that's the library's own image/document discriminator: `content_type
LIKE 'image/%'`, with a `NULL` content_type defaulting to "image" for
backward compatibility with rows written before #481) and no responsive
variants.

### Office documents and zip archives (#808)

`.docx`/`.xlsx`/`.pptx` are recognized as OOXML: a zip signature (`PK\x03\x04`)
plus an internal `[Content_Types].xml` entry and a format-specific main part
(`word/document.xml`, `xl/workbook.xml`, `ppt/presentation.xml`) — that
combination is what distinguishes an Office document from an arbitrary zip,
which is accepted too (as plain `.zip`) when the zip signature matches but
`[Content_Types].xml` doesn't. Legacy `.doc`/`.xls`/`.ppt` are recognized by
the OLE2 compound-file signature plus the application's own root stream name
(`WordDocument`, `Workbook`, `PowerPoint Document`).

Because a zip's own central directory can *declare* whatever
compressed/uncompressed sizes it likes, `DocumentProcessor` reads that
declared metadata via `:zip.list_dir/1` — which touches only the central
directory, never any entry's compressed data — and refuses the upload as a
decompression bomb before anything is stored: over 500 MB of declared
uncompressed content, a declared compression ratio past 100:1, or more than
10,000 entries. Nothing in the validation path ever inflates archive
content.

**Office/zip uploads are not metadata-stripped.** #807's qpdf-based strip
only understands PDF; it cannot open a zip or an OLE2 file at all, so
`KilnCMS.Media.Ingest` stores these formats as uploaded, the same posture A/V
had before #820. A `.docx` still carries its author/revision history and a
legacy `.doc`/`.xls`/`.ppt` still carries the authoring machine's path — a
real gap, tracked separately rather than assumed away.

### PDF metadata stripping (#807)

An uploaded PDF is rewritten without its **`/Info` dictionary** (title, author,
creator, producer), its **XMP metadata stream**, and every **per-object
`/Metadata` packet and `/PieceInfo` dictionary** before the blob is stored —
the document-library counterpart to the EXIF stripping images get. Outlines,
form fields, attachments and page content are untouched.

The per-object half needs saying, because it is the half that is easy to miss
(#918). `--remove-info --remove-metadata` clears the two *document-level*
fields and nothing else — a page-level XMP packet and a `/PieceInfo` private
blob both survive them, and `/PieceInfo` is where Illustrator, InDesign and
Acrobat park the author name and the authoring machine's filesystem path
(`C:\Users\jane\...`). qpdf has no flag for it, so the strip runs in two
passes: dump the object dictionaries with `--json-output`, prune those keys,
and apply the result with `--update-from-json`.

**qpdf is required, and a PDF that cannot be stripped is refused.** This is a
deliberate departure from how ffmpeg is treated (see below): a missing ffmpeg
costs you *enrichment* — no duration, no poster — while a missing stripper
costs you a *privacy guarantee*, and a control that silently does not apply is
worse than no control, because the operator believes it did. The editor sees
"PDF metadata stripping isn't available on this server" rather than a
misleading "unsupported format".

### A/V metadata stripping (#820)

An MP4 or M4A is remuxed through `ffmpeg -map_metadata -1 -map_chapters -1 -c
copy` before it is stored: a **stream copy**, so the bitstreams pass through
untouched and only the container's metadata atoms are dropped. Cheap enough to
run on every upload.

What that removes, on the file type where the recording is most likely to be
personal:

- `©xyz` GPS coordinates, which iOS writes on every phone recording
- `com.apple.quicktime.model` / `.software` — device and OS version
- creation-date atoms, often in local wall-clock
- the original filename, in some encoders' `©nam`
- editing-application metadata from the export

**Unlike the PDF strip above, this is best-effort by default, and that is a
weaker guarantee.** The argument in the previous section — that a control which
silently does not apply is worse than no control — applies here too, and the
only reason the default differs is that ffmpeg is optional today: requiring it
would stop A/V upload working on every deployment that does not have it, on
upgrade, with no warning. That is a migration, not a default.

So the behavior is stated exactly rather than implied:

| ffmpeg | `REQUIRE_AV_METADATA_STRIP` | Result |
|---|---|---|
| present, remux succeeds | either | stripped |
| present, remux fails | `false` (default) | stored as it arrived, logged at `:warning` |
| present, remux fails | `true` | upload refused |
| present, **no temp space** | either | **upload refused** |
| absent | `false` (default) | stored as it arrived, logged at `:warning` |
| absent | `true` | upload refused |

Note the middle rows: having ffmpeg is not the same as the strip succeeding.
A container ffmpeg cannot remux under `-c copy` (pcm_s16le audio in MP4, from
some screen recorders) fails the same way a missing binary does, and the
default stores it. The log line names which of the two happened, because
telling an operator to install ffmpeg on a host that already has it sends
them after the one thing that is not broken.

And note the row that ignores the setting entirely (#1100). The strip writes a
second full copy of the upload to the temp filesystem while the original is
still there, so peak usage is roughly **twice the file** — a gigabyte for one
500 MB video, three gigabytes for three of them at once. When that runs out,
ffmpeg fails with `No space left on device`, and under the default every row
above would have stored the file **unstripped**: the privacy guarantee lapsing
precisely under disk pressure, which is when nobody is looking at it.

So a full temp disk is refused whatever the setting says. Every other failure
in the table is a standing property of the host or the file — ffmpeg is absent,
or this container will never remux — where storing the upload is the better of
two bad answers, because the alternative is that it can never be uploaded at
all. A full disk is neither: it is transient, retrying works, and the editor is
told exactly that. Free space up, or point `TMPDIR` at a larger filesystem.

The check runs *before* ffmpeg starts, but it cannot be the whole answer —
concurrent uploads can each see enough room and then exhaust the disk together
— so an ENOSPC that happens anyway is recognized in ffmpeg's output and
refused identically. If free space cannot be measured at all (no `df`, or
output we cannot parse), the strip proceeds rather than refusing: refusing on
an unknown would be an outage in exchange for a guess, and the ENOSPC path
still catches the real thing one step later.

**If you rely on the privacy guarantee, set `REQUIRE_AV_METADATA_STRIP=true`
and install ffmpeg.** That gets you the same contract PDFs already have. The
`:warning` exists so the gap is visible in logs rather than assumed away — but a
log line is not a control, and nobody should treat the default as one.

### The deferred strip, behind a quarantine (#1122)

The table above is the **synchronous** path: the remux runs on the upload
request, inside `consume_uploaded_entries`, so a 500 MB video holds the
editor's media page for a full read+write (bounded at two minutes, #1112) and
peaks at ~2× the file on `TMPDIR`. Set `KILN_AV_STRIP_MODE=deferred` and none
of that happens on the request:

1. `Ingest` stores the upload **as it arrived, in private storage** under its
   final key, and creates the `MediaItem` with `quarantined: true`.
2. While quarantined, the row is unreachable from every non-editor read
   surface — that is written into the read policy (`SiteEmbed`-style: a second
   condition next to `audience == :public`, and inside `Checks.MediaInAudience`
   for gated audiences), not a UI filter, so JSON:API and GraphQL reads are
   covered too; `/media/:id/download` and `/stream` answer 404 to everyone,
   editors included, since both routes read private storage for a gated item;
   and the row's `url` points at a public key that has nothing behind it.
   Editors see the item in the library so they know it exists.
3. `KilnCMS.Media.AVStripWorker` (queue `:media`) copies the private blob to
   a temp file, runs the same `strip_metadata/2`, re-checks the size cap,
   **stores the stripped copy at the public key, releases the quarantine
   (a system-only action), deletes the private blob, and only then enqueues
   derivation** (`AVWorker` — probe, poster), which fetches from public storage
   and must not run before promotion. The public copy is read back, and its size
   checked, before the release, so the credentials must be able to read the
   public store as well as write to it.
4. Failure outcomes are the table's, one step later:
   - **The private blob can't be read.** If the store is there and says it
     doesn't have the file (S3's `NoSuchKey`, `:not_found`, or a missing file
     in a Local directory that holds others), there is nothing to strip: the
     job completes, logs "private blob unreadable", and leaves the row to the
     reaper. Anything else (an object-store timeout or `5xx`, an S3 `403`, a
     missing bucket, a volume that isn't mounted, a `404` that doesn't say what
     is missing, a full temp disk) fails the job with the warning "Deferred
     metadata strip for media (id): could not read its private blob (…); will
     retry.", and Oban retries it up to 5 attempts with backoff (#2723). If
     every attempt fails, the upload stays held and the
     [sweep asks again](#a-held-upload-whose-strip-ran-out-of-attempts). The
     derivation job the release enqueues reads by the same rule
     ([When a media job cannot read the original](#when-a-media-job-cannot-read-the-original)).
   - **The public copy can't be stored or read back**, or the public
     directory's volume isn't mounted: retried the same way. The upload stays
     held and its private blob is kept
     ([An empty public directory](#an-empty-public-directory)).
   - **The strip fails for a passing reason** (`insufficient_space`,
     `timeout`): retried the same way.
   - **The strip fails for a standing reason** (no ffmpeg, a container that
     can't be remuxed): under `REQUIRE_AV_METADATA_STRIP=true` the upload is
     **refused**: an error naming the item is logged, the row is purged, and
     only then are its files deleted: the private blob, and any copy an
     earlier attempt stored at the public key. If the purge fails, the files
     are kept with their row and the job fails, so Oban redoes the refusal.
     Without `REQUIRE_AV_METADATA_STRIP` the upload is promoted as it
     arrived, with the same `:warning`.
5. `KilnCMS.Media.QuarantineReaper` (hourly, `KILN_MEDIA_QUARANTINE_REAPER_CRON`)
   removes a held upload that can't be stripped, once it is older than
   `KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS` (24). Age alone removes nothing: its
   file must be gone, or its strip must have failed 5 times while storage was
   answering ([below](#a-held-upload-whose-strip-ran-out-of-attempts)). It
   purges the row first, and deletes the private blob and any copy at the
   public key only when the purge succeeds (#2835). A purge that fails or is
   refused (the strip released the item after the reaper listed it) leaves
   the files alone, and the item is not counted as reaped.

   The reaper also leaves alone an item whose strip job is **executing right
   now and started within the last 2 hours 15 minutes** (#3068): the strip's
   longest time limit (2 hours, for the largest uploads, see
   [Large objects](#large-objects)) plus a 15-minute margin. It logs "Not
   reaping quarantined media (id): its metadata strip is running now." A
   later run looks at it again if it is still quarantined then. A strip that
   is queued, scheduled or waiting for a retry holds the reaper off too, unless
   the file is gone. A strip still marked `executing` after that window was
   killed or orphaned and no longer counts as running. The window always ends before Oban Lifeline's
   rescue (`KILN_OBAN_RESCUE_AFTER_MINUTES`, 3 hours by default).

   If the row is purged anyway while the strip runs (by a sweep that checked
   just before the strip started, or from the media trash), the strip has
   already stored its copy at the public key, and its release comes back
   stale. It then checks whether the item's row, trashed included, still
   names that key. If it does, both files stay. If it doesn't, because the
   row is gone or because the item was released and then moved to another key
   (gating it does that), the strip deletes the public copy and the private
   upload, and logs "Media (id) was purged while its strip ran; withdrew the
   copy at its public key (key)." Nothing retries a withdraw, so a failure is
   logged with the key for you to act on:
   - "Media (id) was purged while its strip ran, and the copy at its public
     key (key) could not be deleted (…). It stays public until it is deleted
     by hand from (store)." Delete that key from the **public** store it names.
   - "Media (id)'s release was stale, and whether its row still exists could
     not be checked (…). Its public copy (key) will not be cleaned up
     automatically; …" Check whether the item is still in the media library
     or its trash under that key; if it isn't, delete the key from its public
     store.
   - "Purged media (id) left its private blob (key) behind in (store): …" See
     below.

If a private blob delete fails *after* a successful purge, the blob has no
row and nothing deletes it later: see
[Orphaned private blobs: no sweep, by design](#orphaned-private-blobs-no-sweep-by-design)
for why, and for how to find and remove one.

Both purges, the worker's refusal in step 4 and the reaper's, go through
`CMS.purge_quarantined_media_item` (`:purge_quarantined`), not the trash's
`purge_media_item` (#2610). It deletes only a row that is still quarantined,
and only `KilnCMS.Media.system/0` may run it: a person, admins included, is
refused, and so is the system actor once the quarantine has been released.
An upload the pipeline is still holding is therefore never hard-deleted from
the media trash by mistake, and the media trash cannot delete a file someone
restored. Overlay code that purged a quarantined upload as `Media.system()`
through `purge_media_item` must switch
([Trash and restore](trash.md#for-developers)).

| `KILN_AV_STRIP_MODE` | private storage | Result |
| --- | --- | --- |
| `sync` (default) | either | the table above, on the upload request |
| `deferred` | available (Local always; S3 with a private bucket) | quarantined on upload; stripped, promoted and released by the worker |
| `deferred` | **not** available | falls back to `sync`, with a one-time `:warning` naming the fix |

The fallback is deliberate for the reason the PDF strip refuses rather than
degrades: a control that silently does not apply is worse than no control, and
"stored public and unstripped for a while" would be exactly that. Deferred
needs somewhere to hold the unstripped original that no delivery route serves
from, and that is what private storage *is* — a private blob has no `url/1` at
all. Not viable, and recorded so it is not re-proposed: streaming the strip
(ffmpeg on stdin, output to the adapter) — `-movflags +faststart` requires a
seekable output, and `-i pipe:0` cannot read a non-faststart MP4 whose `moov`
is at the tail, which is what a phone export often is.

**A password-protected PDF is refused**, with `is password-protected, so its
metadata can't be removed — upload an unlocked copy`. qpdf cannot open a
user-password-encrypted file, so it cannot strip one, and storing it unstripped
would defeat the guarantee above. This is a real narrowing: such a file was
storable before #807 and opens fine in every reader, so a signed contract or a
bank statement has to be unlocked before it can be added to the library. It is
the one refusal here the uploader can act on, which is why it gets its own
message rather than the generic "couldn't have its metadata removed".

**Owner-password-only PDFs are not affected** — the "restrict printing/editing"
export that opens with no password anywhere. Encryption is classified from the
strip *failure*, not probed up front, because `qpdf --is-encrypted` exits 0 for
those too: probing would have refused a large class of ordinary documents and
told the uploader to remove a password that does not exist.

Three operational notes:

- **qpdf ≥ 11.10** is required — `--remove-info`/`--remove-metadata` arrived in
  that release. `KilnCMS.DocumentProcessor.available?/0` checks the
  *capability*, not just that a `qpdf` binary exists, because Debian bookworm's
  11.3.0 would pass the latter and fail every strip. The release image runs
  **Debian trixie** (qpdf 12.2.0) for exactly this reason.
- **The prune covers stream objects and nested dictionaries**, not just page
  dictionaries. qpdf's JSON gives a stream object a different shape from a
  plain one, and image and Form XObjects *are* streams — which is where a
  placed asset's original XMP (photographer, GPS) and Photoshop's `/PieceInfo`
  live. `/Metadata` and `/PieceInfo` are also legal at any depth, so the prune
  recurses. The object dump is written to a file rather than read from stdout:
  qpdf merges stderr into stdout, and any file whose xref it reconstructs
  prints `WARNING:` lines first, which would otherwise break the JSON parse on
  exactly the files most likely to need the prune.
- **Streams are copied, not decoded** (`--decode-level=none`). A ≤25 MB PDF can
  hold a FlateDecode stream that inflates to tens of gigabytes, and qpdf's
  default `generalized` decode level would expand it — a decompression bomb by
  another name, and the reason the 30-second cap used to be reachable at all.
  Nothing in the strip inspects stream contents, so decoding them was only ever
  cost. If the cap *is* hit, the qpdf process is killed by pid: closing an
  Erlang port shuts the pipes without signalling the child, which used to leave
  an orphan burning CPU and then writing an unreferenced file into the temp dir
  minutes after the upload had already been refused.
- **Not exiftool.** `exiftool -all=` on a PDF writes an incremental update that
  marks the metadata deleted while leaving the original bytes in the file,
  recoverable by anything that reads it with a parser rather than a viewer. It
  looks like it worked. qpdf rewrites the document.

Existing PDFs uploaded before this are **not** retroactively stripped; re-upload
one to strip it.

A document is placed on content with the **`file` block** (title,
description, and a download link) — separate from the `image` block, which
never renders a document.

### A held upload whose strip ran out of attempts

The upload's own strip job is over within minutes, so a storage outage can
outlast it. The upload then stays held, and the hourly
[sweep](#after-a-storage-outage) (`KILN_MEDIA_DERIVE_SWEEP_CRON`) asks for the
strip again (#3990), from an hour after the upload. It asks only while the
upload's private store answers and, on the Local adapter, while the public
volume is mounted; at most 50 per site and run. Each wait is half as long as the
upload had been held at the last attempt, up to 7 days (#4021). Nobody has to do
anything once storage is back. After an outage of a public S3 bucket, an upload
held for weeks can wait up to 7 more days for its turn.

The reaper deletes an upload only when it is older than
`KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS` and one of these is true (a strip that
**refuses** an upload still deletes it at once):

- **Its file is gone.** The store is there and says it doesn't have it, and Kiln
  knows it for the store it put the file in: the store has the marker Kiln left
  in it, from before the upload
  ([Volume markers](#volume-markers), [Bucket markers](#bucket-markers)).
- **Its strip failed 5 times while storage was answering.** Only a strip the
  sweep asked for counts, and only if it had read the whole file and then
  ffmpeg hit its time limit or the job was killed while it ran. A download or an
  upload of the stripped copy that fails, hangs or is cut off by a restart is not
  counted, and neither is a strip that found no room on the temp disk.

So an upload never goes because its store was away or the temp disk was full,
however long. While it
waits, the reaper logs one warning per store and reason on every run:
"Keeping (n) quarantined upload(s) in (store) past (hours)h (media (id) and
others): (reason)."

| Reason in the line | What to do |
| --- | --- |
| "it did not answer (…); their metadata strip is tried again once it does" | Bring the store back. "no such bucket, or an empty directory" means a volume that isn't mounted or a wrong bucket name. |
| "the store would not say whether their files are there (…)" | An `HTTP 403` means the credentials are wrong, or lack `s3:ListBucket` and the file is missing. A `404` that doesn't say what is missing can come from a proxy whose store is down. Fix that first. |
| "their files are not there, and neither is the marker Kiln left in the store it put them in, …" | The private bucket setting names another bucket, or the marker object was deleted. Set the right bucket: nothing is lost, and the strips go on. If you moved to this bucket on purpose, see [Bucket markers](#bucket-markers). |
| "their files are not there, and Kiln has not confirmed yet that this is the store it put them in. …" | No marker yet. Check that the volume is mounted or the bucket is the right one. If the files are gone for good, delete the items by hand. |
| "their files are not there, and Kiln can't tell whether they ever were, because the private media directory is not on a mounted volume. …" | A directory that isn't on a volume of its own never gets a marker. If a volume belongs there, mount it. If the files are gone for good, delete the items by hand. |
| "their files are not there, and the store would not say whether it is the one Kiln knows" | The marker could not be read. Look for the reasons in the rows above. |
| "their files are not there, but they were uploaded before Kiln marked this store, …" | The files may be in the bucket or directory that was set before. Look there. If they are gone for good, delete the items by hand. |
| "the private directory doesn't hold their files, nor any older one, as when its volume isn't mounted" | Only for the release's own `priv/private_uploads`, with `KILN_MEDIA_ROOT` unset. An upgrade replaced it, or the files were deleted. Set `KILN_MEDIA_ROOT`, and delete the items by hand. |
| "their metadata strip is queued or running" | Nothing, unless it repeats for hours: then check that the `media` queue isn't paused and a node polls it. |
| "their metadata strip was cut off, and its job is still marked running" | The node running it died, and nothing is tried again while the job looks alive. Oban's rescue ends it after `KILN_OBAN_RESCUE_AFTER_MINUTES`. If you turned that off, cancel the job by hand. |
| "their metadata strip has not failed 5 times yet" | Nothing after an outage: the sweep tries again. If it repeats for days, look for "Deferred metadata strip for media (id)" lines. They name the cause, such as a public store that refuses the copy or can't be read, [a public volume that isn't mounted](#an-empty-public-directory), or `:insufficient_space` for a full temp disk. |

If a file is really gone and Kiln can't be sure of it, delete the item in the
media library and then from its trash. S3 credentials without `s3:ListBucket`,
or a store whose `404` has no body, always need that.

An upload too large for the 2-hour limit on a slow uplink
([Large objects](#large-objects)) is cut off in a transfer every time. Kiln never
deletes it for that: it is kept and tried again, after a few weeks about once a
week. Give the server a faster link to the store, or delete the item and upload a
smaller file.

With the sweep turned off, no strip is tried again and none is counted, so the
reaper removes only uploads whose file is gone.

**Rolling back.** A release before this one deletes every held upload older than
`KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS`, whether or not its store was away. Set
`KILN_MEDIA_QUARANTINE_REAPER_CRON=false` before you roll back while uploads are
waiting.

### Volume markers

On the Local adapter, a volume that isn't mounted leaves its empty mount point
behind. A file stored there disappears once the volume is mounted over it. So
Kiln gives each media directory on a mounted volume a marker, a small
`.kiln-volume` file with a random id, and records the id in the database (#4024).

There is nothing to set. The hourly sweep marks the volumes of an existing
installation, once more than half of the newest and of the oldest files the media
library expects are in the directory. The public and the private directory have a
marker each.

**While a marked volume is away:**

- Uploads are refused: the person uploading sees "couldn't be stored". The log
  says "Refused to store a file: the public media directory is not the volume Kiln
  stored its files in …".
- A held upload stays held, and its strip isn't tried until the volume is back.
- An item can't be restricted to an audience, or made public again. The editor
  sees "couldn't relocate storage: …", and the file stays where it is.
- No upload is deleted from the media library.

Mount the volume. Everything goes on by itself.

**If the files are gone for good** (the volume was lost, or the database was
restored without its media), tell Kiln to use the directory as it is now, on the
running node:

```bash
bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:public)'
```

```bash
bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:private)'
```

Only do that when there is nothing left to mount. It moves and deletes nothing.

**Moving a volume.** `cp -a`, `rsync -a` and Kiln's own backups copy the marker.
`cp *` leaves it behind. That is fine: Kiln marks the new volume when at least
half of the newest five files are there. A directory where no file is expected is
marked again with the other one, if both are on the same volume; if they aren't,
run the command above for it. Stop Kiln while you copy, or set
`KILN_MEDIA_QUARANTINE_REAPER_CRON=false`: the marker may arrive before the files
do, and the reaper would take a held upload for gone.

**A volume that is emptied by a redeploy**, such as a Kubernetes `emptyDir`, a
tmpfs or an anonymous Docker volume, is marked like any other. After the redeploy
its files are gone, and uploads are refused until you run the command above. Use a
volume that lasts.

**What never gets a marker**: the release's own `priv/uploads` (`KILN_MEDIA_ROOT`
unset), and a directory on the same file system as the release or as `/`, which
can't be unmounted. A container directory with no volume attached is one of these.
Neither refuses an upload, with one exception: if a volume was marked for that
media directory before, a plain directory in its place refuses uploads until it
holds at least half of the newest five files. If you replaced the volume on
purpose, run `KilnCMS.Release.trust_media_storage(:public)` and the same with
`:private` (above).

The public marker can be fetched at `/uploads/.kiln-volume`. The id means nothing
anywhere else.

**Not covered:**

- **A volume that isn't marked yet.** Until the first hourly run after an
  upgrade, a mount point that was written to looks like the volume. Upgrade with
  the volumes mounted.
- **A mount point that holds copies of the newest files too.** Keep the bare
  mount points empty: with the volumes unmounted, nothing should be in them.
- **An item deleted for good while its volume is away.** Its file is still on the
  volume, and is there again, a public one at its old address, once it is mounted.

### Bucket markers

A private bucket setting that names the wrong bucket, if that bucket exists,
answers "no such file" for every held upload. So Kiln leaves a small object,
`kiln-store-marker`, in the private bucket after it has read a held upload from
it, or stored a [file sent with a form](forms.md#take-a-file-on-a-form) in it,
and records its id and the time (#4021). It is written once. The reaper deletes an upload
as gone only when the marker is there, and was recorded before the upload.
Otherwise it keeps the upload and logs why.

- Don't let a lifecycle rule expire `kiln-store-marker`. Without it nothing is
  lost, but uploads whose file is gone are no longer cleaned up.
- **Moving to another bucket with its files:** copy the marker too. A sync of the
  whole bucket does. Turn the reaper off for the whole move, or an upload that
  the first sync missed is deleted as gone:
  1. Set `KILN_MEDIA_QUARANTINE_REAPER_CRON=false` and restart (or stop uploads).
  2. Sync the bucket.
  3. Switch the setting to the new bucket and restart.
  4. Sync again, for what was uploaded in between.
  5. Remove `KILN_MEDIA_QUARANTINE_REAPER_CRON` and restart.
- **Moving without them:** held uploads from before the move are kept until you
  delete them by hand. Run `KilnCMS.Release.trust_media_storage(:private)`
  (above), and the next held upload or form file marks the new bucket. This is for the
  operator's bucket: a site's own can't be changed in place.
- Uploads aren't refused because of a bucket's marker. One made while the wrong
  bucket was set has its file there. Copy such files over before you change the
  setting back. The reaper keeps a held one if Kiln had read any held upload from
  the wrong bucket after it was made; otherwise it takes it for gone.
- When Kiln reads a held upload but the store doesn't show the marker (it has
  none, or refuses the read), the recorded time moves to now. That can also happen
  in the right bucket, after a passing error. Uploads from before then whose file
  is gone are kept until you delete them by hand.

### An empty public directory

Before a public volume has its marker, an empty public directory is either a new
installation's or the mount point of a volume that isn't mounted. Kiln tells them
apart by the media library: if another item, on any site and in the trash or not,
should have its file there, the volume is taken to be away (#4020). Files whose
name starts with a dot, and `lost+found`, don't count as files. While it looks
away, held uploads aren't released and an item can't be made public again, as
[above](#volume-markers). Ordinary uploads are accepted.

Mount the volume, and the next attempt goes through. If it is mounted and the
directory is empty all the same, the library's files are missing: the database
was restored or copied without its media, the site moved from S3 to local
storage without its files, or `KILN_MEDIA_ROOT` isn't set and an upgrade
replaced the release directory that held them. Put the files back. If they are
gone for good, run `KilnCMS.Release.trust_media_storage(:public)` on a volume; in
any other directory, put a file whose name doesn't start with a dot.

### Bounding ffmpeg

Four limits, covering different failure modes:

| Limit | Bounds |
|---|---|
| `-probesize` / `-analyzeduration` | how far ffmpeg may scan before deciding what a file is |
| `-nostdin` | blocking forever on input that will never arrive |
| `-timelimit` | **CPU** seconds, via `setrlimit` |
| wall-clock deadline | elapsed time, by killing the OS process |

The last one is not redundant with `-timelimit` (#1100). A `-c copy` remux is
I/O-bound: it burns almost no CPU, so the rlimit essentially never fires while
a stalled disk can hold the process for hours. And nothing outside ffmpeg could
stop it either — neither `System.cmd/3` nor the enclosing Oban job timeout,
because closing an Erlang port shuts the pipes but sends the child no signal.
`KilnCMS.ExternalCommand` exists for that: it runs the program under a small
`/bin/sh` wrapper that, when the port closes, SIGKILLs its own process group,
so the program and anything it started stop with it (#2624). It is shared with
the qpdf path, which needed the same thing first (#918).

Two minutes, and that number is doing two jobs: a 500 MB stream copy finishes
inside 100 seconds even at 10 MB/s, so anything past it is stuck rather than
slow — and because the strip runs inline on the LiveView handling the upload,
it is also the longest an editor's media page can be blocked.

**ffmpeg's temp files are removed whatever happens.** A strip writes its
copy to `kiln-avstrip-<uuid>` and a poster frame to `kiln-poster-<uuid>.jpg`,
both in the temp directory. Each is removed on every outcome except a
stripped copy or a poster, which the pipeline stores and then removes itself:
an ffmpeg error, an empty output, a raise and the deadline all clean up
(#3319, #3661). The deadline kill lands a moment after the timeout is
reported, so after a timeout the removal waits 250 ms, past ffmpeg's last
write. Before 1.15 a failed poster always left its file behind, and a strip
that raised or timed out could, so a `TMPDIR` that filled up over time on
an older release may hold such files. A stripped copy can still be in use
while a deferred strip stores it, for up to that job's 2-hour limit, so
delete only `kiln-poster-*` and `kiln-avstrip-*` files more than three hours
old. The hourly [sweep](#after-a-storage-outage) deletes `kiln-poster-*` files
after a day by itself, on the node it runs on, and `kiln-avstrip-*` files too since 1.19.

### Gated documents

A document (not an image — v1 scopes the gate to the document library the
issue asked for) can be restricted to a consumer-facing `audience`, the same
tier published content already uses (`KilnCMS.CMS.Audiences`). The console
shows a file's audience but has no field for it: your project's own code sets
it, with `KilnCMS.CMS.update_media_item/3`. Setting a non-`:public` audience
**relocates the underlying blob to private storage**:

* **Local adapter**: a second directory (`priv/private_uploads` by default)
  that `KilnCMSWeb.Endpoint` has no `Plug.Static` mount for — nothing serves
  it over HTTP at all. Always available, no configuration needed.
* **S3 adapter**: a **separate bucket** (`S3_PRIVATE_BUCKET`) this app's own
  AWS credentials read directly — it needs no public-read config, no CDN, and
  no `S3_PUBLIC_BASE_URL` equivalent. **Not configuring it refuses gating
  outright** rather than silently leaving the blob in the public bucket: the
  public bucket is public at the *bucket* level (see "Production storage and
  CDN" below), so an object sitting there is reachable at its plain URL
  regardless of what the app ever links to — gating can't be faked on top of
  that.

Every download — gated or not — goes through
[`KilnCMSWeb.MediaDownloadController`](../lib/kiln_cms_web/controllers/media_download_controller.ex)
(`GET /media/:id/download`), never a direct storage URL: it's the one place
that checks the reader's audience (`CMS.get_media_item/2`'s ordinary
policy-checked read — a gated document simply isn't in an unauthorized
reader's result set, so a denied/missing item both 404, never 403, and a
gated document's existence isn't confirmed to a reader without its
audience), serves the **original filename** rather than the UUID storage
key, and bumps the aggregate, privacy-first `download_count` (no per-viewer
identity — consistent with every other counter in this codebase).

#### The public copy of a restricted item

Restricting an item that is already uploaded copies its original to private
storage and then deletes the public original, and a video's public poster
with it. Until those are gone, anyone who kept the old address can still
fetch them, so the delete does not depend on the request that restricted the
item:

1. The write that restricts the item queues a `KilnCMS.Media.PublicCopyRemoval`
   job (queue `media`) in its own transaction. Either both are saved or
   neither is.
2. The files are deleted once straight after the write. If that works, the
   job finds nothing left to do.
3. If the store refuses, or takes longer than 15 seconds over one file, the
   job fails and runs again with Oban's usual backoff: 10 attempts over
   about four and a half hours. A file that is already gone counts as
   deleted. With the Local adapter, nothing is deleted while the public
   directory's volume isn't mounted, and the job waits for it.
4. A job only deletes keys the item no longer uses. It reads the item first,
   and stops without deleting anything if the item belongs to another site or
   storage profile than the job says.

One job per item and set of files waits at a time.

From the first failed attempt the item's row lists the keys that are left
(`media_items.leftover_public_keys`, not exposed over the APIs), and the
media library shows it:

* a **Still public** badge on the item in the library and in the trash;
* in the item's detail panel, a notice with each old address and a **Try
  again** button. In the trash the button is on the item's row.

A later attempt that deletes the files clears both.

When the last attempt fails, an error is logged and the site's admins get a
bell notice, "A file's earlier public copy could not be deleted", that links
to the item (to the trash, if that is where the item is). Nothing runs again
by itself after that. Fix the store and use **Try again**, or delete the
listed keys from the public store by hand. If the last attempt could not read
the item at all, the notice says that Kiln could not confirm the copy is
deleted.

**Try again** can be used at any time, not only after the last attempt. It
runs the item's waiting job now, where it would otherwise wait out its
backoff, and queues a new job when none is waiting.

**Delete permanently** on an item that still has such files queues their
delete with the purge, whoever purges it. If that job also runs out of
attempts the admins get the same notice, which then says the item is gone
and that the server log names the files.

One limit: a job that Oban stops at its time limit, or whose node stops
mid-run, ends without logging or notifying on that attempt. The keys are
still on the item from the attempts before it.

An **image** can never be gated (its responsive-variant pipeline —
`Media.VariantWorker` — assumes public storage throughout). Documents and
A/V both can; gating an existing item requires private storage to be
configured first, same as a fresh upload.

A file whose audience was since taken out of `config :kiln_cms, :audiences`
stays in private storage and only staff can open it
([Remove an audience](memberships.md#remove-an-audience)).

**Delete permanently** in the media trash (admins only) removes a gated
item's private original along with its row (#3067), and likewise the private
upload of a quarantined item someone moved to the trash. Before 1.12.1
it deleted only the public key, where a gated item has nothing, and left the
original in private storage with no row pointing at it. A public item's
purge makes no private-storage call. If the private delete fails after the
row is gone, the item is still reported as deleted, and the error log names
the key: see
[Orphaned private blobs: no sweep, by design](#orphaned-private-blobs-no-sweep-by-design).

### Orphaned private blobs: no sweep, by design

A private blob whose row is gone is an orphan: it is never served (private
storage has no URL), but it takes space and holds a file someone deleted.
Kiln deletes a private blob when the row that recorded it goes, on three
paths, and each logs the key and the store when that delete fails:

| Log line (`:error`) | Written by |
| --- | --- |
| "Reaped media (id) left its private blob (key) behind in (store): …" | the quarantine reaper (step 5 of the deferred strip) |
| "Purged media (id) left its private blob (key) behind in (store): …" | the strip's refusal (step 4), **Delete permanently** in the media trash, and a strip that withdrew its copy (step 5) |

A quarantined item that is moved to the trash is hidden from both the strip
job and the reaper, which read only rows outside the trash. **Delete
permanently** is then the only thing that removes its private upload, so
empty the media trash of such items rather than leaving them there.

Nothing goes back later for an orphan that slipped through. That is a
decision, not a missing feature; a periodic sweep that lists the private
bucket and deletes every key no row names was considered and refused:

- **Kiln deletes only keys it recorded, and never lists storage.** That is
  what makes a bucket safe to share: the demo reset follows the same rule,
  and the direct-upload cleanup refuses any key outside its staging prefix
  for the same reason. Storage keys are bare `UUID.ext` names at the root
  of the bucket, with no Kiln or tenant prefix, so a listing can't tell
  Kiln's objects, or one site's, from anyone else's.
- **A shared bucket turns a sweep into data loss.** A staging clone started
  with production's `S3_*` (which the staging docs forbid, but which the
  scrub does not prevent: it removes only each site's own credentials) would
  compare the clone's database with production's bucket and delete every
  gated document uploaded to production after the clone was taken. Private
  buckets are usually unversioned, so that cannot be undone.
- **The set of keys that are in use is wide and keeps growing.** A sweep
  would have to know every one, across every site and including trashed
  rows: each item's `storage_key`, private transform derivatives, the
  `direct-uploads/` prefix, and uploads written before their row exists (a
  quarantined upload, a gating copy) behind an age grace. Every future
  private writer would have to join that list or have its files deleted.
- **Site buckets belong to site admins** ([Per-site buckets](#per-site-buckets-1559)),
  under their own credentials, including old buckets still holding older
  items. Listing and deleting there is outside what Kiln is trusted to do.
- **A sweep is only as right as the database it reads.** Run against a
  lagging replica, or after a point-in-time restore, it would delete blobs
  that rows about to reappear still need.

The leak this accepts is small and is not an exposure: the remaining causes
are a delete that fails right after a purge (logged, as above), blobs left by
releases before these paths deleted them, and the copy a gating change
leaves when its transaction rolls back. Nothing logs the last two.

**To remove an orphan**, search the error log for the two lines above, take
the key, and delete it from the store the line names. "The operator's store,
private copy" is the private directory on the Local adapter
(`priv/private_uploads`, or `private` under `KILN_MEDIA_ROOT`), or the
`S3_PRIVATE_BUCKET` bucket. "The site's own store (storage profile (id), site
(id)), private copy" is the private bucket of that storage profile. The key is
a fresh UUID and its row is gone, so nothing else uses it. Lines logged before
the store was named (#3295) give only the key: with per-site buckets, check
each in turn.

If a need is ever measured, the safer design is record-based: when a delete
fails, record the key in a table, and let a job retry it after checking that
no row in any site names the key. It deletes only what Kiln wrote down, but
it needs a migration and a new cross-site read, which this leak does not
justify today.

### Public media URLs are capability URLs

> **Warning — anyone holding a public media URL can fetch the file.** Keep
> sensitive files out of public storage.

A media item with the `:public` audience (every image, and every document or
A/V file nobody has gated) lives in **public storage**, and its bytes answer at
a plain URL with **no authentication, no audience check, no tenant check and
no rate limit**:

* **Local adapter** — `/uploads/<key>`, served by `Plug.Static` straight from
  `priv/uploads`, on any host the app answers.
* **S3 adapter** — `S3_PUBLIC_BASE_URL` + `<key>`, served by the bucket or the
  CDN in front of it; the request never reaches Kiln.

The same holds for every derived variant and poster frame. What the app does
or does not link to changes nothing: an item attached to an unpublished draft,
or to no content at all, is as reachable as one on the home page.

What stands between such a file and the world is the **key**: a random UUID
(`Storage.generate_key/1`), which cannot be guessed or enumerated, so the URL
works as a capability — whoever has it can read the file, and nobody else can
find it. That also means the URL is the secret. It escapes wherever a URL
does: a shared link, a forwarded email, a page's HTML once the item is used
on published content, browser history, proxy or CDN logs. It cannot be
revoked short of deleting the item, and the `immutable` cache headers above
let a CDN and browsers keep serving it for up to a year after that.

For anything that must not be public:

* **Gate it.** Give the document or A/V item a non-`:public` audience (see
  [Gated documents](#gated-documents)). That moves the blob to **private
  storage** — `priv/private_uploads`, which has no static mount, or the
  `S3_PRIVATE_BUCKET` bucket, which needs no public read — and from then on
  it is reachable only through `GET /media/:id/download` and the A/V stream
  route, both of which run the ordinary policy-checked read on every request.
  On S3, configure `S3_PRIVATE_BUCKET` first; without it gating is refused.
  Gate **before** the URL is shared: gating moves the bytes, but it cannot
  recall a copy someone already downloaded or a CDN already cached.
* **Don't upload sensitive images.** Images can't be gated (their variant
  pipeline assumes public storage), so an image is public for as long as it
  exists.
* **Don't let the public bucket be listed.** On S3 the bucket's public
  policy should grant anonymous `GetObject` only, never `ListBucket` — a
  listable bucket hands out every key, and with them every capability.
  `Plug.Static` never lists a directory.

This is an accepted residual, not a gap waiting for a fix: public media is
meant to be served by a CDN without a round trip through the app. See the
*Media (`/uploads/*`)* entry under *Per-surface risks & mitigations* in
[threat-model.md](threat-model.md) (security audit 2026-09-27, finding 15,
#1666).

## Video and audio (#494)

The library accepts self-hosted **video, audio and WebVTT caption tracks**,
uploaded through the same `/media` picker and byte-validated by
[`KilnCMS.AVProcessor`](../lib/kiln_cms/av_processor.ex) on the same
deny-by-default, magic-bytes-only terms as images and PDFs.

| Kind | Accepted | Stored `content_type` | Size cap |
|------|----------|----------------------|----------|
| Video | MP4 (ISO-BMFF, web brands only), WebM | `video/mp4`, `video/webm` | 500 MB |
| Audio | MP3, M4A/M4B | `audio/mpeg`, `audio/mp4` | 100 MB |
| Captions | WebVTT | `text/vtt` | 2 MB |

### Upload web-ready files — there is no transcoding

Kiln stores exactly what you give it. A QuickTime `.mov`, a Matroska `.mkv`
and an HEIF-branded MP4 are all **rejected at upload**, even renamed to
`.mp4`, because the browser could not play them and nothing here will convert
them. Export H.264/AAC in an MP4 (or VP9/Opus in a WebM) first. Adaptive
streaming (HLS/DASH), in-app transcoding and DRM are deliberately out of
scope — that is a video platform, not a CMS; the `Kiln.Plugin` seam is where
an external transcoder (Mux-style) would attach.

### Duration and poster frames need ffmpeg — and work without it

[`KilnCMS.Media.AVWorker`](../lib/kiln_cms/media/av_worker.ex) runs after
upload (off the request, like `VariantWorker`), re-fetches the original from
storage, and shells out to `ffprobe`/`ffmpeg` for the playback duration, the
video's intrinsic dimensions, and a poster frame taken one second in.

**ffmpeg is an optional system dependency, not a Mix dep.** Install it in
your image (`apk add ffmpeg` / `apt-get install -y ffmpeg`) to get those
three things. Without it every step no-ops: the upload still stores and still
plays, it simply has no duration and no generated poster, and an editor picks
a poster image by hand — which the `video` block supports either way. After
installing ffmpeg, run `mix kiln.media.reprocess_av` for the items uploaded
without it ([Process media again by hand](#process-media-again-by-hand)).

Note that ffprobe writes `width`/`height` for a video exactly as libvips does
for an image, so **`width` alone does not mean "this is an image"** anywhere
in this codebase. `KilnCMS.MediaKind.of/1` is the one place that decides an
item's kind, from its `content_type`.

### Blocks

A/V is placed on content with the **`video`** and **`audio`** blocks —
distinct from `embed`, which points at YouTube/Vimeo. The video block carries
a poster image reference, a WebVTT caption track reference, and `autoplay` /
`loop` flags (autoplay always renders muted, since no browser will autoplay
sound).

Neither block ever stores a storage URL. Their `src` is always
`/media/<media_id>/stream`, for the same reason the `file` block's href is
always `/media/<id>/download`: a gated item has no public URL to store, and a
public one can be gated later, which would leave a baked URL pointing at a
blob that has since moved. A pasted `url` field remains for media hosted
somewhere else entirely, and is used only when no library item is set.

The live page and every preview render these blocks, and the `file` block,
with the block's own `:web` HTML: the same markup the fired artifact carries,
so the player's poster, caption track, muted autoplay and loop, and the
download's size badge, cannot differ between the two (#2767). Delivery never
looks the media item up or swaps in a storage or CDN URL: the `src` and `href`
are always the routes above, which `MediaDownloadController` authorizes on
every request. A page embedding a members-only video therefore stays
shared-cacheable, its HTML names no private URL, and a reader without the
audience gets a 404 from the route, not the bytes.

### Streaming and `Range`

`GET /media/:id/stream`
([`MediaDownloadController.stream/2`](../lib/kiln_cms_web/controllers/media_download_controller.ex))
serves playback bytes under the same authorization as the download route, and
differs from it on three points:

* **Inline, not `attachment`** — a `<video>` cannot play a response the
  browser is told to save. Only content types on
  `KilnCMS.MediaKind.inline_streamable?/1`'s exact allowlist are served that
  way; anything else falls back to the attachment path, so an
  editor-supplied `content_type` (it *is* writable through the API) can never
  make this route an inline host for arbitrary content on the app's origin.
* **`Range` requests** — seeking is a `Range:` request, and a player shows no
  scrub bar without `Accept-Ranges`. Answered by `Storage.fetch_range/3`,
  which reads only the requested slice (`:file.pread` locally, a ranged
  `GET` on S3). Every response is capped at 8 MB, so a seek never pulls a
  whole film into memory — and the cap holds on the *un-ranged* path too,
  which streams the body in 8 MB chunks rather than buffering it. That
  matters because omitting `Range` (or sending an unparseable one) would
  otherwise be a one-header way to ask for a 500 MB allocation.
* **No download counter** — one scrub is dozens of ranged requests;
  `download_count` stays a download-only measure.

**An empty file** has no satisfiable range: a ranged request answers `416`
with `Content-Range: bytes */0`, and an unranged one `200` with an empty
body. On S3 a range starting at 0 is refused only for an empty object, but
Kiln does not take the refusal on trust: it asks for the object's size with
one `HEAD`, and only a size of 0 counts as empty (#3069). Any other answer
stays an error, because an empty copy of a file that has bytes would be
stored over the original by the A/V strip. A provider that ignores `Range`
and answers `200` with an empty body is read as empty too. Before this, an
empty S3 object answered a ranged request at 0 with a `416` that had no
`Content-Range`, and `Storage.copy_to_file/3` failed on it.

A storage adapter of your own answers `fetch_range/3` for an empty blob with
`{:error, {:range_not_satisfiable, 0}}`, and only once it knows the blob is
empty (see `c:KilnCMS.Storage.fetch_range/3`). A bare
`{:error, :range_not_satisfiable}` is an error at every offset: the copy
fails rather than produce an empty file.

### Gating A/V

A video or audio item gates exactly like a document. One extra step applies:
**gating discards the generated poster frame**, row and blob. A poster is
written to *public* storage (it renders as a plain `<img>`), and a still from
a members-only video should not stay world-readable once the video isn't.
Un-gating re-derives it (#821), so a re-published video does not open on a
black frame. A poster picked by hand on the block still wins — it is a
different field, and `Blocks.Video.poster_src/1` prefers it.

If you serve media from a CDN on another hostname, note that `CSP_IMG_SRC`
widens the browser CSP's `media-src` as well as its `img-src`; without it,
`default-src 'self'` blocks a cross-host `<video>`.

### Large objects

Nothing in the pipeline holds a whole video in memory. Uploads above 16 MB go
to S3 as a streamed multipart upload (smaller ones keep the single `PUT`, so a
4 KB thumbnail doesn't pay for three round trips); `Storage.copy_to_file/3`
streams a blob to a temp file for `Media.AVWorker` and for the gating
relocation; and the stream route chunks its responses as described above. The
one deliberate exception is `GET /media/:id/download`, which is a whole-file
response by definition — keep the document caps in mind if you raise them.

A multipart upload sends 5 MB parts, four at a time. Each attempt at a part has
as long as its size takes at `S3_UPLOAD_MIN_BYTES_PER_SECOND` (32768 by
default, about 1 Mbit/s of uplink shared by the four), and never less than 30
seconds. A part that runs out of time or meets a server error is sent again, up
to three attempts in all, before the upload is aborted (#2725). On a slower
uplink, lower that variable
([environment-variables.md](environment-variables.md#object-storage-s3-compatible)).

That variable also sets how long a [deferred strip](#the-deferred-strip-behind-a-quarantine-1122)
may run (#3337). `Media.AVStripWorker` downloads the upload, strips it and
stores the stripped copy in one job. Its time limit is two copies of the file
at `S3_UPLOAD_MIN_BYTES_PER_SECOND`, plus ffmpeg's two-minute deadline, plus
five minutes, and never less than 10 minutes or more than 2 hours, on
local-disk storage too. The 2-hour cap keeps the job inside Oban's rescue
window (`KILN_OBAN_RESCUE_AFTER_MINUTES`, 3 hours by default), so a long
strip is never taken for an orphan and started a second time. At the cap, a
500 MB video needs an uplink of about 1.1 Mbit/s; on a slower one the largest
uploads time out on every attempt, and stay held while the sweep tries them
again. Lowering the variable
lengthens the limit, up to the cap. Before 1.15 every strip had a flat 10
minutes, so a large video on a slow uplink was never promoted. A strip job
queued before the upgrade sizes itself from the item's size cap, or keeps 10
minutes.

## Uploading over the API

`POST /api/media`, `POST /api/media/import-url` and the direct-upload pair
(documented in [api.md → Uploading media](api.md#uploading-media)) are the same
pipeline as the library's upload form — `KilnCMS.Media.Ingest`, via
`KilnCMS.Media.Upload` — so everything on this page applies to a file that
arrives that way: the byte sniff, the per-kind caps, every metadata strip and
its refusals, the #1122 quarantine and the derivation jobs. The API adds only
what a remote caller needs: authorization *before* a large body is read, the
editor-settable metadata (alt, caption, decorative, focal point, tags) in the
same request, and a `media_upload` rate-limit bucket.

**Importing from a URL is bounded in time (#3327).** `POST
/api/media/import-url` downloads through `KilnCMS.SafeFetch`, whose own
timeout is the gap between chunks. The whole download now has 60 seconds
too, so a server that sends a byte every few seconds can't hold the request
open until the 25 MB cap. A download that runs past it answers `422
fetch_failed`, "The URL didn't finish downloading within 60 seconds."; one
that crashes answers `422 fetch_failed`, "The URL couldn't be fetched.",
without the crash text, which can name resolved addresses. When the node has
no room for another outbound download, the answer is `503
temporarily_unavailable` with `retry-after: 5`: nothing is wrong with the
URL, so retry it. The limit is application config, in milliseconds:

```elixir
config :kiln_cms, KilnCMS.Media.Upload, fetch_timeout: 60_000
```

Every error code these routes answer, with its status, is in
[api.md → Uploading media](api.md#uploading-media).

### Direct uploads

The presigned flow (`KilnCMS.Media.DirectUpload`) lets a client `PUT` a large
file straight to the bucket instead of through the app. It needs the S3
adapter **and** `S3_PRIVATE_BUCKET`: the client's bytes land in the private
bucket under `direct-uploads/<uuid>` — never the public one, because nothing
has sniffed or stripped them yet — and completion copies them down (8 MB at a
time), ingests them like any upload, and deletes the staged object. The
declared size is signed into the URL as `content-length`, so the store itself
refuses a different body.

Two pieces of bucket configuration, on the **private** bucket:

* **CORS**, if browsers upload directly — allow `PUT` from your front end's
  origin with the `content-length` header. Server-side clients need none.

  ```json
  [{ "AllowedOrigins": ["https://app.example.com"], "AllowedMethods": ["PUT"],
     "AllowedHeaders": ["content-length", "content-type"], "MaxAgeSeconds": 3000 }]
  ```

* **A lifecycle rule** expiring `direct-uploads/` objects after a day, as a
  backstop. Kiln already queues a delete for every issued upload once its
  token expires (`KilnCMS.Media.StagedUploadCleanup`); the rule covers a job
  lost with its node.

The cleanup job is queued when the upload is issued, an hour plus a minute
ahead. If it can't be queued, `POST /api/media/uploads` answers
`502 storage_failed` and issues nothing: a token without that job could be
neither completed nor cleaned up.

A completion never races that job (#2724). It first **claims** the job
(`KilnCMS.Media.StagedUploadClaim`): one compare-and-set `UPDATE` of the job's
`oban_jobs` row that records a claim id in `meta` and pushes `scheduled_at`
out by a 300-second lease. A heartbeat renews the lease every 60 seconds
until the completion has finished copying, stripping and storing, so the job
is never due while the object is being read, however long that takes. Only
one completion can claim a job, so a second, concurrent completion of the
same token is refused with `422 not_uploaded`. When the completion ends:

* **It read the staged object**, or found one of the wrong size. It deletes the object and makes the job due
  at once, keeping the claim, so the token stays spent. The job then deletes
  again: a no-op, or the retry of a delete that failed.
* **It found nothing** (the client completed before its `PUT` landed, or the
  staged object or the site's store couldn't be read). The client gets an
  error, and the completion gives the claim back and restores the job's
  original schedule, so the same token can be completed again. Which error
  depends on why (#3334): the store said the object isn't there (a `404`)
  answers `422 not_uploaded`, so finish the `PUT` first; any other failure to
  ask (a `5xx`, throttling, a timeout, a bucket that doesn't exist) answers `503 storage_unavailable` with
  `retry-after: 5`, so retry the same completion. Before 1.15 every failure
  read as `not_uploaded`. On a private bucket whose key lacks
  `s3:ListBucket`, S3 answers `403` for an object never uploaded, which reads
  as `storage_unavailable` too; those retries end when the token expires and
  its cleanup runs. An empty staged object answers `422 size_mismatch`.
* **The store failed during the copy** (#4019): a `5xx`, a timeout, throttling,
  a missing bucket, or a `404` that doesn't say what is missing, after the object
  was found. The object stays, the claim is
  given back as above, and the client gets `503 storage_unavailable`, so
  the same completion can be retried without uploading again. An object that is
  gone by then answers `422 not_uploaded`, and a full temp disk on the server
  `502 storage_failed`; both spend the token.
* **It died** (the node went down mid-copy). The heartbeat dies with it, the
  lease lapses, and the job deletes the object.
* **It lost the claim anyway** (the heartbeat stalled past the lease and the
  job ran). The completion is abandoned rather than storing a copy the job may
  have cut short, and the client gets `502 storage_failed` asking it to start
  again from `POST /api/media/uploads`; the token is spent.

Every time involved is the database's clock, so node clock skew doesn't
decide who holds the lease; Oban's stager compares `scheduled_at` with its
own node's clock, and the four minutes between a renewal and the lease's end
absorb that. The lease and the heartbeat interval are application config,
for tests rather than production:

```elixir
config :kiln_cms, KilnCMS.Media.StagedUploadClaim,
  lease_ms: 300_000,
  heartbeat_ms: 60_000
```

Keep `heartbeat_ms` well under `lease_ms`: a renewal that fails (the database
briefly unreachable) is only a missed beat, and the lease has to outlast
several.

The claim arrived in 1.13. During a rolling upgrade from an earlier release, a
completion handled by an older node doesn't claim, so it can still lose its
staged object to a cleanup that comes due mid-copy; the client sees
`415 unsupported_media_type` and starts again. A token an older release issued
without queuing its cleanup job (it logged `staging cleanup was not queued`)
can't be completed on 1.13 and answers `422 not_uploaded`: start that upload
again. Rolling back is safe: an older release ignores the claim, and a job a
completion was holding runs when its lease ends.

Presigned `PUT` rather than a presigned `POST` form, so the flow works on R2
and B2, which do not implement S3's POST Object.

## Production storage and CDN

Development uses the Local adapter (`priv/uploads`, served by the app's own
`Plug.Static` mount). Production should serve media from object storage with a
CDN in front, so image bytes never touch the app.

Switch adapters by setting `S3_BUCKET`; `S3_PUBLIC_BASE_URL` then becomes
required (the app refuses to boot without it) and is the **CDN hostname** —
every media URL the CMS emits, original and variant alike, is that base plus
the storage key. Non-AWS stores also need `S3_ENDPOINT_HOST`. Full table:
[`environment-variables.md`](environment-variables.md#object-storage-s3-compatible).

### Caching contract

Uploads carry `Cache-Control: public, max-age=31536000, immutable`, written as
object metadata at `PUT` time by [`KilnCMS.Storage.S3`](../lib/kiln_cms/storage/s3.ex),
so the CDN and the browser both see it on every GET.

Caching that hard is safe because **storage keys are write-once UUIDs**. A blob
is never overwritten in place: an in-admin edit writes a new key and repoints
the item (above), and regenerated variants get fresh keys too. A URL therefore
always denotes the same bytes — there is no invalidation step to run after an
edit, and no CDN purge to wire up.

Kiln's own published-content cache is a different matter: it holds pages
with their media already resolved (alt text, dimensions, `srcset`). A media
write that changes how a page renders (an upload, a delete, an alt-text,
focal-point, audience or variant change) clears that cache once the write
has committed (`KilnCMS.CMS.Changes.BustMediaCache`, #3432); a write that
fails or rolls back clears nothing. Before 1.15 the clear ran inside the
write's transaction, so a page read between the clear and the commit could
be cached with the old media for the cache's 60 minutes.

### Putting a CDN in front

The pattern is the same everywhere: make the bucket readable, attach a CDN to
it on a hostname you control, and set that hostname as `S3_PUBLIC_BASE_URL`
(including the bucket path, if the provider's URLs carry one).

| Store | CDN | `S3_PUBLIC_BASE_URL` |
|---|---|---|
| Cloudflare R2 | R2 custom domain (Cloudflare CDN is automatic) | `https://media.example.com` |
| AWS S3 | CloudFront distribution with the bucket as origin | the distribution domain, or your CNAME |
| Backblaze B2 / Wasabi | Cloudflare, Bunny, or Fastly in front of the bucket endpoint | your CDN hostname |
| MinIO (self-hosted) | your existing reverse proxy / CDN in front of MinIO | `https://media.example.com/<bucket>` |

Public read is configured at the **bucket** level, not per object — that is
what R2, B2, Wasabi and modern AWS all expect. Only set `S3_ACL=public_read`
for a bucket that still relies on per-object canned ACLs.

Leave the CDN's own cache TTL on "respect origin headers"; the `max-age` above
is already the intended lifetime. If you also enable the CDN's image resizing,
note that Kiln has already derived the variants listed at the top — the two
will duplicate work.

Finally: if the CDN hostname differs from the site's own origin, add it to
`CSP_IMG_SRC` (space-separated, read in `config/runtime.exs`) or the browser's
`img-src` policy will block every image.

### Security headers

Local-adapter responses carry two defense-in-depth headers, set by
`secure_upload_headers/2` in `KilnCMSWeb.Endpoint` on every `/uploads/*`
request. S3-served media bypasses Phoenix entirely, so it has to get them
elsewhere — and only one of the two can ride along on the object:

| Header | Local | S3 | Where it comes from |
|---|---|---|---|
| `Content-Disposition: attachment` | ✅ | ✅ | object metadata at `PUT` ([`Storage.S3`](../lib/kiln_cms/storage/s3.ex)) |
| `X-Content-Type-Options: nosniff` | ✅ | ⚠️ **you configure this** | CDN or bucket response headers |

Neither header affects rendering: disposition is ignored for `<img>` and other
subresource loads, and every media URL Kiln emits is a subresource. They matter
only when someone navigates directly at a media URL, where together they stop a
stored file from being interpreted as active content rather than served as a
download.

**`nosniff` is not settable as S3 object metadata.** S3 persists a fixed set of
system headers (`Content-Type`, `Content-Disposition`, `Cache-Control`,
`Content-Encoding`, `Content-Language`, `Expires`); anything else you attach is
returned prefixed as `x-amz-meta-*`, which no browser acts on. Add it at the
edge instead:

| CDN | Where |
|---|---|
| CloudFront | Response headers policy → *Security headers* → `X-Content-Type-Options` (the managed `SecurityHeadersPolicy` includes it) |
| Cloudflare / R2 | Rules → Transform Rules → *Modify Response Header* → set `X-Content-Type-Options: nosniff` |
| Bunny | Edge rules → *Set Response Header* |
| nginx in front of MinIO | `add_header X-Content-Type-Options nosniff always;` |

Two S3-specific caveats on the disposition header, both absent on the Local
adapter, where it is a per-request plug:

* It is written **once, at upload time**. Changing it later does not follow
  from a deploy — you have to rewrite the existing objects
  (`aws s3 cp s3://bucket s3://bucket --recursive --metadata-directive REPLACE`).
* `url/1` emits a plain public URL, not a presigned one, so there is no
  per-request `response-content-disposition` override to reach for.

The practical consequence: pasting a media URL straight into the address bar
downloads the file instead of displaying it — on both adapters. That is the
intended behavior, not a misconfiguration. To eyeball a stored image, view it
in the media library at `/media`, which renders it as an `<img>`.

### Per-site buckets (#1559)

Everything above is the operator's storage, set once for the deployment. A
site admin can instead keep their site's files in their own S3-compatible
bucket, at **Configure → Integrations → Object storage**
(`/editor/site-storage`): an endpoint (blank for AWS), region, bucket, an
optional private bucket for gated documents and direct uploads, the public URL
the bucket is served from, and a key pair. The secret is stored encrypted and
never shown again. **Test the saved bucket** writes, reads back and deletes a
small file, so a wrong bucket name or a read-only key shows up before the first
upload does.

The region is the provider's own, whatever its shape: Backblaze B2's
`us-west-004`, Wasabi's `us-central-1` or Cloudflare R2's `auto`, with the
provider's endpoint. A blank endpoint means AWS, so it needs a region AWS
has; any other region with a blank endpoint is refused with "is required for
region …". Before 1.15 a B2 or Wasabi region that looked like an AWS one but
wasn't could never be used: every upload was refused because "its storage
settings could not be read" (#3085). Such a profile works after the upgrade, with
nothing to change.

**Only new uploads move.** Each media item records the store its file went to
(`storage_profile_id`; empty means the operator's storage, which is every item
uploaded before the site had its own). Everything that happens to an item
later — its variants, poster frame, on-the-fly transforms, gating and
un-gating, downloads, streaming, deletion — goes to that store, whatever the
site has set since. So switching the setting off, or moving to another bucket,
strands nothing, and needs no migration. It also moves nothing: files stay
where they were stored. Keep an old bucket and its key working until you have
copied its files yourself; there is no background copy job yet.

**An unusable bucket refuses uploads.** If the site's settings can't be read,
its secret can't be decrypted (`SECRET_KEY_BASE` was rotated — see
[secrets-rotation.md](secrets-rotation.md)) or its endpoint now resolves to a
private address, the upload fails with a message saying so. It is never
written to the operator's bucket instead.

**The site's bucket is set up like the operator's** — public read at the
bucket level, a CDN if you want one (see [Putting a CDN in
front](#putting-a-cdn-in-front)), a lifecycle rule on the private bucket's
`direct-uploads/` prefix. The site's public URL origin is added to that site's
`img-src` and `media-src` automatically, so it needs no `CSP_IMG_SRC` entry.

What a site admin cannot do: point the endpoint at a private, loopback,
link-local or metadata address (checked at save and on every connection, and
the connection goes to the address that was checked), use plain `http://`, or
have the operator's credentials used for their bucket — a request to a site's
bucket is built from the site's settings alone.

## Image backends (#1955)

An image can live in an external image service — Cloudflare Images, imgix,
Bunny Optimizer — instead of in the bucket above. The service comes from a
plugin, which contributes a `Kiln.ImageBackend` from its `image_backends/0`;
the operator picks it in `config/runtime.exs`:

```elixir
config :kiln_cms, :image_backend, MyPlugin.ImageBackend
```

Installing the plugin changes nothing until then, and a selected backend that
is missing its own settings (`configured?/0` false) is never offered an
upload. `mix kiln.plugins.doctor` fails on a selected backend no installed
plugin declares.

**System → Image backend** (`/editor/system/image-backend`, platform admins;
linked from System → Plugins) shows the state in one place: which backend is
selected and whether it is receiving uploads, whether its service answers,
and how much of the current site's library it holds. The connection check is
the backend's optional `check/0`, run when the page opens and on **Check
again**. A backend without one says it can't check. A revoked token shows up
here rather than as an editor's failed upload.

**What goes to it.** A new image upload bound for the operator's store, after
its metadata is stripped, when the backend `accepts?/1` it. Not documents,
video or audio; not an upload to a site's own bucket (above) — the backend is
the operator's choice, the bucket is the site's; and not an image whose
metadata strip failed. That one is kept in the operator's store, as every
image upload already is, rather than handed to a third party unstripped.
Images can never be gated, so a backend needs no private storage.

**Every later operation follows the row.** The item records the backend's
name (`image_backend`), and everything that happens to it — downloads,
rotation, variants, transforms, deletion — goes to that backend, whichever is
selected later. An item whose backend has been uninstalled fails those
operations rather than reaching for the operator's store, which doesn't have
the file; reinstall the plugin to reach it again.

**Variants and transforms come from the backend.** The variant worker records
the backend's URL for each variant the encoder would have written — the same
labels, sizes and content types — so the `variants` map and every `srcset`
built from it read as they always have. `/media/:id/t/<ops>` checks the
signature, the allowlist, the read policy and the pixel cap as usual, then
redirects (`302`) to the backend's rendering with the same `Cache-Control` and
`ETag` the image would have carried. A backend that can't render a given
output answers `:unsupported`, and Kiln encodes it as before, storing the
result in the backend.

**CSP.** The selected backend's delivery origin is added to `img-src`
automatically. If you move to another backend while the old one still holds
images, keep the old origin in `CSP_IMG_SRC`, or its images render blank.

**Adopting images a backend already holds.** A library imported from another
CMS can arrive as rows carrying only a URL into the backend — no file in Kiln,
so no variants, rotation or transforms, and deleting the row leaves the image
behind. Once the backend is selected and configured,

```bash
mix kiln.media.adopt_image_backend --dry-run   # count, write nothing
mix kiln.media.adopt_image_backend             # --org <uuid> for another site
```

hands it every row with no stored file whose URL it recognizes as its own
(`key_for_url/1`), and enqueues each one's variants, which read its
dimensions back from the backend. A row Kiln holds a file for is never
touched. Content already published keeps the URL its snapshot recorded, which
the backend still serves.

System → Image backend counts the same rows before you run it: those the
backend holds, the imported links it recognizes but doesn't hold yet (what
the task would adopt), and the imported links it doesn't recognize. When
there is something to adopt it prints the command with the site's `--org`
filled in, and the `bin/kiln_cms rpc` form for a release, which has no
`mix`.
