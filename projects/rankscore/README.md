# RankScore import

Imports articles that [RankScore](https://rankscore.co) generates as posts in
Kiln, as drafts or published.

[RankScore's API](https://help.rankscore.co/article/15-rankscore-api) is
read-only and documents no webhooks, so the plugin checks for new articles
every 15 minutes. It covers one RankScore project, one Kiln site, and the Post
type. Like `projects/example`, it does nothing until it is activated.

## Set it up

1. **Activate it.** Without an overlay of your own, copy its activation file
   and its migration into place (the Dockerfile does both with
   `--build-arg PROJECT=rankscore`):

   ```bash
   cp projects/rankscore/project.exs config/project.exs
   cp -R projects/rankscore/priv/. priv/
   ```

   With an overlay of your own, copy `projects/rankscore/` into it, without
   `project.exs`, and merge `projects/rankscore/priv/` into your overlay's
   `priv/`. Then, in your `config/project.exs`, add `Rankscore.Imports` to both
   `ash_domains` and `content_domains`, and `Rankscore.Plugin` to `:plugins`.
   (It adds nothing to the public APIs; the doctor requires both lists.)
   `PROJECT=` activates only one overlay, so don't use it for this one as well.

2. **Migrate** with `mix ash.migrate`, or as your deployment normally does,
   and run `mix kiln.plugins.doctor`.

3. **Create a service account** in Kiln: a normal user used for nothing else,
   with a role on the one site. Posts are created as this user, so it is their
   author. An **editor** is enough for drafts. To publish it must be an
   **admin**, or an editor on a site that lets editors publish.

4. **Create an API key** in RankScore: in the project, **Integrations → API →
   Manage → Generate API key**. It is shown once.

5. **Set the environment variables** on the server and restart:

   | Variable | |
   |---|---|
   | `RANKSCORE_API_KEY` | The API key. Without it the plugin is off. |
   | `RANKSCORE_SITE` | Required. The slug of the Kiln site to import into. |
   | `RANKSCORE_ACTOR_ID` | Required. The service account's user id (a UUID). |
   | `RANKSCORE_PUBLISH` | `true` publishes new articles. Anything else leaves drafts, the default. |
   | `RANKSCORE_IMPORT_EXISTING` | `true` also imports articles that existed before the first sync. Off by default. |
   | `RANKSCORE_POLL_MINUTES` | Minutes between checks: 15 by default, at least 5. |
   | `RANKSCORE_API_BASE` | Only if RankScore gives you another address. Must be `https://`. |

   If a required setting is missing or wrong, the log says
   `RankScore import is off:` and why.

## Before you turn on publishing

RankScore doesn't document every field, and this plugin was built against
stubbed answers, not the live API. Leave `RANKSCORE_PUBLISH` unset, let a new
article come in as a draft, and check:

- the title isn't repeated at the top of the body;
- the hero image isn't also in the body;
- images in the body appear. They keep their original addresses; only the hero
  image is copied into the media library;
- the SEO keywords read properly.

Then set `RANKSCORE_PUBLISH=true` and restart. It applies to articles imported
from then on; drafts already imported stay drafts.

## How it behaves

- **The first sync imports nothing.** It records the articles already there as
  `skipped`, about 30 seconds after the first start. Articles after that are
  imported. `RANKSCORE_IMPORT_EXISTING=true` imports the skipped ones too, 20
  per sync. **With `RANKSCORE_PUBLISH=true` it publishes them.**
- **Each article is imported once.** The plugin never changes a post it has
  finished with, and renaming, trashing or purging the post doesn't bring it
  back. Later edits in RankScore don't reach Kiln.
- **Publishing follows Kiln's rules**, including any compliance, alt text and
  required field checks. If publishing is refused, the post stays a draft and
  the plugin doesn't try again. Hero images have no alt text, because
  RankScore documents none: add it in the media library.
- **A failed import is retried after an hour.** A slug that another post
  already uses is one example: the existing post isn't changed, and the import
  works once the slug is free.
- **A missing hero image doesn't hold an article back**, even from being
  published. It is noted on the record.
- **The rate limit** (60 requests a minute) ends the sync early. The next one
  carries on.
- **RankScore isn't told anything.** Its API can't mark an article as
  published or take its address in Kiln.

**Changing to another RankScore project:** the API doesn't say which project a
key belongs to, so every article in the new project counts as new. Turn off
`RANKSCORE_PUBLISH` first. A new key for the same project is fine.

## See what happened

Admins can read the records in AshAdmin (`/admin`) under `Rankscore.Imports`,
where it is available:

- **Article**: one row per article, with its `status`, its `post_id`, and a
  `note` when something went wrong. The statuses are explained in
  `imports/article.ex`.
- **Feed**: the last sync and its error, if it had one.

Both are also in the log, on lines starting with `RankScore`. The API key is
never logged. A staging scrub empties both tables, so a staging site given a
key starts again from a first sync.

## Upgrading Kiln

Re-sync `ash_domains` with the core's list, as for any overlay. If you copied
the plugin into an overlay of your own, copy its files again, and any new
migration in `projects/rankscore/priv/`: one of them cuts request text, which
could include the API key, out of errors stored by an earlier release.

Three things here aren't covered by the
[overlay contract](../../docs/overlay-contract.md), so check them when you move
the pin: `KilnCMS.Media.Ingest.store_url/2` (hero images), the code interfaces
on `KilnCMS.CMS` and `KilnCMS.Accounts`, and the error texts of
`KilnCMS.FetchError` and `KilnCMS.ErrorSummary`.

## Run the tests

`test/rankscore/` needs no activation and runs with the core's suite. The
tests in `projects/rankscore/test/` need the plugin's tables, so CI runs them
in a job of their own, with the overlay active
([`rankscore-overlay.yml`](../../.github/workflows/rankscore-overlay.yml)). It
runs when the overlay or the core code behind it changes, also checks for
migration drift, and isn't a required check.

To run both sets of tests yourself, use a checkout with no
`config/project.exs` of its own, and a separate build directory and test
database:

```bash
cp projects/rankscore/project.exs config/project.exs
cp -R projects/rankscore/priv/. priv/
MIX_ENV=test MIX_BUILD_ROOT=_build_rankscore MIX_TEST_PARTITION=rankscore \
  mix test projects/rankscore/test test/rankscore
```

The drift check needs a strict build, so it has a build directory of its own:

```bash
MIX_ENV=test KILN_STRICT_TEST=1 MIX_BUILD_ROOT=_build_rankscore_strict \
  MIX_TEST_PARTITION=rankscore mix ash.codegen --check
```

Afterwards, remove `config/project.exs` and the files copied into `priv/`
(`git status` lists them), or the core's own tests will fail.
