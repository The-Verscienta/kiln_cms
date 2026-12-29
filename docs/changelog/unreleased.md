# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="form-mail-link-upgrade"></a>

- **With `KILN_CRYPTO_PROFILE=pq_required`, form notification mail stops holding the submitted answers after this upgrade (#3826).** Each form now has a setting for what its notification contains. Every existing form starts on "This installation's default", and under `pq_required` that is only a link to the form's entries. Under `pq_preferred`, the default profile, nothing changes: forms go on mailing the answers.
  - **Before you upgrade, check who receives each form's mail.** Only an administrator of the site can open the entries. Someone who isn't one, such as whoever reads a shared front-desk inbox, gets a link they can't open. Change **Notify email** to an administrator's address, or decide who will check the **Entries** tab. To list the forms on every site: `SELECT o.slug, f.name, f.notify_email FROM forms f JOIN organizations o ON o.id = f.org_id WHERE f.notify_email <> '';`
  - **To go on mailing the answers of one form,** open it after the upgrade, go to **Notifications**, set **What the email contains** to **The submitted answers**, and click **Save**.
  - **Rolling deploy.** A node on the previous release ignores the setting and mails the answers. Don't rely on the link until every node runs this release.
  - **Rolling back.** The previous release mails the answers for every form with a **Notify email**, queued and retrying mail included. First clear that address on the forms whose answers must not be mailed. Letting the `mail` queue drain covers only the mail already waiting. See [Rolling back past form mail without the answers](../releasing.md#rolling-back-past-form-mail-without-the-answers).
  - One expand-only migration, `add_form_notify_contents`, adds a column with a default. No new environment variable.

<a id="minimal-push-payloads-upgrade"></a>

- **With `KILN_CRYPTO_PROFILE=pq_required`, push notifications stop saying what happened after this upgrade (#3825).** Each one reads "New notification", in the installation's default language and with Kiln's icon instead of the site's, and opens the inbox. Under `pq_preferred`, the default profile, nothing changes.
  - **To keep today's text,** set `KILN_PUSH_PAYLOAD=full` before you upgrade.
  - **Open Kiln once on each device that gets notifications.** That installs the new service worker. Until then, a second notification can replace an undismissed one without a sound.
  - **Rolling deploy and rollback.** A node on the previous release ignores the setting and names the event and the content type, in pushes already queued too. No push has ever held a title.
  - No migration.

<a id="minimal-workflow-mail-upgrade"></a>

- **With `KILN_CRYPTO_PROFILE=pq_required`, workflow and task mail stops saying what it is about after this upgrade.** Review requests, published and changes-requested notices, comments, mentions and task assignments all read "New notification in Kiln" and link to the inbox. The daily task digest reads "You have open tasks in Kiln" and links to the task list. Under `pq_preferred`, the default profile, nothing changes.
  - **To keep today's mail,** set `KILN_WORKFLOW_MAIL_CONTENTS=full` before you upgrade.
  - **Tell your team.** Mail filters that match "Review requested" or a title stop matching.
  - **Check your automation rules.** Their email isn't covered and can still hold a title. [Running Kiln for health data](../post-quantum.md#running-kiln-for-health-data), step 6, says how to keep it out.
  - **Rolling deploy and rollback.** A node on the previous release ignores the setting and sends the full mail, queued and retrying mail included. Don't rely on the setting until every node runs this release. Before a rollback, let the `mail` queue drain; mail queued after it holds the title again.
  - No migration.

<a id="site-own-human-verification-keys-upgrade"></a>

- **Decide whether site admins may add a human-verification provider to their forms (#2505).** After the upgrade a site admin can add a provider's script (Cloudflare's or Google's) to their own public pages, even where you configured no provider, unless you set `CHALLENGE_FORMS=false`. It also makes your servers call that provider. `CHALLENGE_FORMS=false` also stops every form that asks for a check today. Otherwise allow outbound HTTPS to `challenges.cloudflare.com` and `www.recaptcha.net`. The migration only adds a table, `site_challenge_settings`. Ask site admins to save keys only once every node runs the new release. Rolling back is safe: the older release ignores the table, and every site's forms use your provider again, or ask for nothing if you have none.

<a id="erasure-backfill-paid-memberships"></a>

- **Check the log for paid memberships that erased accounts still held (#3991).** Ten minutes after the first boot, a background job cancels them in Kiln and removes the payment provider's identifiers and the operator's note. Nothing is canceled at the provider, so a subscription may still be billed. For each membership that wasn't canceled and had a subscription, the log says `erasure backfill canceled paid membership` with the membership's id and site. Find the subscription in the provider's dashboard by the `membership_id` in its metadata, and cancel it there.

<a id="legacy-notification-mail-args-removed-upgrade"></a>

- **Upgrading from 1.10 or earlier: step through a release from 1.12.0 to 1.15.1 first, and let the `mail` and `default` queues drain there (#3888).** This release cancels workflow and task mail jobs queued by a release before 1.11 instead of sending them. Any release from 1.11.0 to 1.18.1 still sends them, but 1.16.0 and later already cancel old form mail and automation jobs (#3445), so 1.12.0 to 1.15.1 is the range that is safe for all of them. Upgrading from 1.11 or later needs no action for this change.
  - **From before 1.10.0**, also drain the `mail` queue before the step: 1.11.0 to 1.18.1 skip old jobs that were queued before 1.10.0's migration ran.
  - **Stop-the-world deploys.** You can instead stop all traffic, leave an old node running until the `mail` queue is drained, stop it, and start this release. Draining while old nodes still serve does not help, because they keep queuing the old shape.
  - **What was not sent.** The canceled jobs are listed on `/editor/mail` and the site's `/editor/site-mail`. The in-app notifications were written when the events happened, and tasks are on `/editor/tasks`.
  - **Rolling back** cannot resend them, because the address and text are dropped. [Rolling back past workflow and task mail jobs that carry ids](../releasing.md#rolling-back-past-workflow-and-task-mail-jobs-that-carry-ids) has the SQL for the drain check and for finding what was not sent.

<a id="unmounted-public-volume-upgrade"></a>

- **Check that held uploads can still be published (#4020).** Before the private copy of an audio or video upload, or of an item made public again, is deleted, its public copy is now read back.
  - **S3:** the credentials must be able to read the public bucket, not only write to it. If they can't, held uploads stay held and making a restricted item public is refused.
  - **Local storage:** a public media directory that is empty although the library has items holds new audio and video uploads. That happens with a database restored without its media, a move from S3 without its files, or `KILN_MEDIA_ROOT` left unset across an upgrade. Put the files back. If they are gone for good, run `bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:public)'` for a directory on a volume ([Volume markers](../media-pipeline.md#volume-markers)); in a directory that isn't on one, put any file whose name doesn't start with a dot.

<a id="media-storage-markers-upgrade"></a>

- **Upgrade with your media volumes mounted (#4024).** Within an hour Kiln marks them, and from then on refuses uploads while one is away. If a deploy empties your media volume each time (a Kubernetes `emptyDir`, a tmpfs, an anonymous Docker volume), move media to a volume that lasts, or uploads fail after each deploy. On S3, keep lifecycle rules from expiring `kiln-store-marker` in the private bucket. When you move to another bucket, turn the held-upload reaper off from before the first sync until after the last one ([Bucket markers](../media-pipeline.md#bucket-markers)). A deployment with its own `queues:` list needs `media_maintenance`, which now also runs the held-upload reaper.

<a id="api-write-conflict-upgrade"></a>

- **Check API clients that treat not-found on a write as "gone" (#4030).** If a client deletes its copy, or creates the record again, when an update answers `404` / `not_found`, a lost race no longer lands there. Handle `409` / `conflict` as "read the record again and retry". With `Idempotency-Key`, JSON:API runs the same key again, because a 409 is not stored. GraphQL needs a new key, because its conflict is an HTTP 200, which is stored and replayed.

<a id="project-lock-check-upgrade"></a>

- **An overlay with its own dependencies needs an up-to-date `config/project.lock` to build its image (#3910).** The image build now runs `mix deps.get --check-locked`, so it fails with "Your mix.lock is out of date" instead of choosing versions during the build. If you ship `config/project_deps.exs`, run `mix deps.get` in the core checkout and commit `config/project.lock` in your overlay before you rebuild. A build with a `project_deps.exs` and no `project.lock` still resolves versions as before. Without a `project_deps.exs` there is nothing to do, unless you changed the core's `mix.exs` without its lock.

<a id="site-registration-closed-upgrade"></a>

- **Run `mix ash.migrate` (`site_registration.registration_closed`, `NOT NULL DEFAULT false`), and have site admins close registration only once every node runs this release.** The migration only adds the column, and nothing changes for any site until an admin ticks **Close registration on this site** on **Registrations**. An older node does not read the column, so during a rolling deploy it still takes sign-ups on a closed site, still gives first memberships through the site's own single sign-on, and still confirms accounts that signed up earlier. Rolling back is safe for the data: the older release ignores the column. It also reopens every site that was closed, for as long as it runs. A site that must stay closed across a rollback needs the deployment-wide switch (`config :kiln_cms, :registration_enabled, false`, a rebuild) until you upgrade again.

<a id="plugin-callbacks-deadline-upgrade"></a>

- **Check your backup destination plugins answer at once (#4043).** An adapter whose `kind/0` or `fields/0` takes more than a second can't have destinations added or their settings changed, and one whose `kind/0` or plugin list does isn't sent to either. An adapter whose `supports/0` is late, raises or answers something other than a list is still sent to, but isn't pruned, and now shows a retention notice where it used to be treated as unable to prune. A plugin whose list or `kind/0` is missing also stops pruning on the destinations of plugins registered after it. Run `mix kiln.plugins.doctor` before you deploy. No migration and no environment variable.

<a id="toolchain-otp-29-2-upgrade"></a>

- **Building Kiln yourself now needs Elixir 1.20.5 on OTP 29.2.1**, up from
  1.20.4 on 29.1.1. `.tool-versions` has the exact pair. If you run the release
  image, or build it from the Dockerfile, there is nothing to install. An
  overlay that builds Kiln from source should move its own `.tool-versions` to
  match. There is no migration, and rolling back needs no extra step.

  An SFTP backup destination may notice one thing: OTP's SSH client now decodes
  host keys and signatures more strictly, as OpenSSH does. A server that sends a
  malformed one is refused.

<a id="generated-graphql-fields-upgrade"></a>

- **The generated `<Type>CustomFields` types have a property per field (#3346).** This affects the `typescript-graphql`, `swift-graphql` and `kotlin-graphql` formats, when you next regenerate. A list, group, reference, image, geolocation, JSON or flexible field used to arrive in one `fields` array; now `synonyms` is `post.synonyms`, a list of one value or an empty one. It is optional in Swift (`post.synonyms?.first`). In TypeScript, a flexible item's `settings` and `fields` are optional too.
  - **Who is affected.** The old fragment was over the complexity limit for any type with such a field, so only a client that trimmed the query by hand can have used the type. Update both together: in Kotlin, a trimmed query that still asks for `fields` can leave the new properties empty without an error.
  - Regenerating is not needed for this upgrade. No server field changed.

<a id="federation-delivery-prune-upgrade"></a>

- **The first night after the upgrade starts deleting old fediverse delivery log rows (#4057).** The 30-day limit was documented, but the job never deleted anything, so a site that federates still has every row since it was switched on. Only sites that use federation are affected.
  - **To keep the old rows,** export `federation_deliveries` before you upgrade. To see how many will go: `SELECT count(*) FROM federation_deliveries WHERE inserted_at < now() - interval '30 days';`
  - **What to expect.** The job starts at 03:40 UTC and queues one background job per row on the `default` queue, behind everything else there. On a development machine, queueing 100,000 rows took about 5 minutes' worth of work. A very large backlog can take more than one night. The finished jobs stay in `oban_jobs` for 7 days.
  - **Disk space.** Postgres reuses the freed space but doesn't return it to the system by itself.
  - No migration.

<a id="ml-dsa-signing-key-upgrade"></a>

- **Kiln generates an ML-DSA-65 signing key and stores it in your database, also where you mounted your RSA key (#3829).** About ten minutes after the first boot, an install with provenance on and an RSA key gets a second key, for the new second signature on published content. It is stored encrypted under `SECRET_KEY_BASE`. If you mount your RSA key to keep signing keys out of the database, this is a change for you.
  - **What the new key can do.** It can't vouch for content by itself: a manifest also needs a valid signature by your RSA key. The exception is an RSA key you revoke, after which the manifests it signed rest on the ML-DSA-65 signature alone.
  - **If you mount your RSA key, `SECRET_KEY_BASE` now matters to your manifests.** Lose it, or change it without `mix kiln.vault.reencrypt`, and the generated key no longer opens. Content signed with both then reads `unverifiable`, although its RSA signature is valid, until you set the old secret again and re-encrypt, or [rotate the key](../provenance.md#rotate-the-generated-ml-dsa-65-key) and fire the content again. Before, that couldn't happen with a mounted RSA key.
  - **To use a key of your own instead,** set `KILN_PROVENANCE_ML_DSA_KEY_FILE` in the same deploy as the upgrade. Make the file with `openssl genpkey -algorithm ML-DSA-65 -out kiln-provenance-ml-dsa.pem` (OpenSSL 3.5 or later) and put it on every node. Nothing is generated while it is set ([steps](../provenance.md#mount-an-ml-dsa-65-key-of-your-own)). If you mount it later, the generated key stays in the database as retired. Revoke it if you don't want it trusted, and re-fire your content.
  - **To have no second signature,** set `config :kiln_cms, :ml_dsa_key_generation_on_boot, false` in source, before you upgrade. There is no environment variable for it.
  - **Nothing else to do.** Existing content keeps its RSA signature and stays `verified`. It gets the second one when it is next fired, or with `mix kiln.refire_all`. Leave `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES` off until that is done.
  - **Rolling back is safe.** The older release checks the RSA signature of the new manifests and ignores the rest. It fires with RSA alone, so after you upgrade again, re-fire your content before you require both signatures.
  - No migration beyond [the one that adds the table](#ml-dsa-content-signing-keys).

<a id="app-icon-recheck-upgrade"></a>

- **Check each site's app icon (#4058).** The nightly re-check now works. If an icon can't be fetched, is no longer a square PNG or JPEG of at least 512×512, or its host has left `CSP_IMG_SRC`, the site goes back to the stock icon after two failed nights in a row. Nobody is notified. The URL is kept, and the icon returns the next night it can be measured, or when someone saves `/editor/branding`. Your servers need outbound HTTPS to the hosts that serve these icons.

<a id="form-file-field-upgrade"></a>

- **Set up a scanner, qpdf, private storage and human verification before anyone adds a File upload field, and add one only once every node runs this release (#2263).** Forms without a file field work and render as before.
  - **What the site needs.** `CLAMAV_HOST` or `CLAMAV_SOCKET` set, qpdf 11.10 or newer on the server (the official image has it), and private storage (`S3_PRIVATE_BUCKET` on S3; local storage has it). Without all three, an optional file field is not shown and a form with a required one is closed. **Security posture** then shows **Malware scanner** as **Review**.
  - **What the form needs.** A human check that is enforced and usable: turned on for the form, and working on the site. Otherwise uploads are off for that form. See [Human verification](../human-verification.md).
  - **Rolling deploy.** No migration: `file` is a new value in `form_fields.field_type`. An older node skips a field of a type it doesn't know, so it draws the form without the file input and stores no file, even for a required field.
  - **Rolling back.** Switch off the forms that need a file first. The older release takes their entries without the file. Files already stored stay in private storage; after you upgrade again the links return, and the hourly sweep deletes the files of entries deleted meanwhile.
  - No new environment variable. See [Before you upgrade or roll back file fields](../forms.md#before-you-upgrade-or-roll-back-file-fields).

<a id="smtp-tls-override-upgrade"></a>

- **Remove a TLS 1.2 override on the mailer before you upgrade (#4053).** Some deployments worked around relays that failed during STARTTLS by setting `config :kiln_cms, KilnCMS.Mailer, tls_options: [...]` in `config/project.exs`.
  - **If you forced TLS 1.2 there** (`tls_options: [versions: [:"tlsv1.2"]]`), remove it. Kiln now sets `middlebox_comp_mode: false` on the operator's relay, and Erlang refuses that option when TLS 1.3 is not among the versions, so every send would fail with `tls_failed`. Removing the override also brings back the post-quantum key exchange.
  - **If you set `tls_options: [middlebox_comp_mode: false]` there,** you may remove it. Leaving it is harmless.
  - A site's own relay is not affected by either override. No new environment variable and no migration.

<a id="s3-retention-versions-upgrade"></a>

- **Check your S3 backup key: a key that may not delete no longer produces a retention failure notice (#3918).**
  - **What changed.** A key without `s3:DeleteObject` used to stop the retention pass at the first refusal, with a failure notice. The pass now goes on and ends "ok". The run's log has a warning that names the backups the store kept and why, and `kiln_cms_backups_retention_store_kept_count` counts them. If you relied on that notice to learn that your key can't delete, watch the metric or the run's log instead.
  - **Two optional permissions.** In a bucket that keeps versions, retention removes the versions of what it prunes when the key has `s3:ListBucketVersions` on the bucket and `s3:DeleteObjectVersion` on the objects. Grant both or neither. With neither, Kiln deletes as before; add a lifecycle rule for noncurrent versions. With only the first, Kiln keeps every backup and the log says so. On a bucket without versions nothing changes.
  - No migration and no new environment variable. See [Let Kiln remove old versions](../backups.md#let-kiln-remove-old-versions).

<a id="roles-audiences-and-states-upgrade"></a>

- **What to check after a rollback to this release, and in strict API clients (#3508).** Nothing to do when you upgrade. This matters when you later roll back to this release from one that added a role, an audience, a membership status or a content state.
  - **Strict OpenAPI clients.** `state` and `audience` then answer the stored text, which is outside the documented list. A client that rejects unknown enum values needs to let them through.
  - **Look for accounts with no access and records staff can't edit.** Both show the stored text. A platform admin chooses a role under **Accounts** or **Team**; a record in an unknown state waits for the roll forward.
  - **Not put back by rolling forward.** A role chosen here replaces the stored one. An unknown audience on a person is dropped the next time their audiences are changed or their paid membership starts or ends; the security log names what was dropped.
  - **Refused until someone acts.** Duplicating, translating, importing or restoring a version of a record with an unknown audience is refused until a known audience is chosen. An account created before 1.0 with an unknown role can't take an invitation to another site, a paid membership or a site's single sign-on until a role is chosen.
  - **Content exports** leave out records in an unknown state.
  - No migration. See *A column that grants access* under [New values in an atom column](../releasing.md#new-values-in-an-atom-column).

<a id="admin-allowlist-confirmation-upgrade"></a>

- **If a script confirms an admin allowlist, pass `socket_ip` as well as `client_ip` (#3941).** `CMS.confirm_site_admin_allowlist/3` is refused without it. Both go in the call's `context`. Give the address of an admin's live connection: the same as `client_ip`, unless your admins have both IPv4 and IPv6. The [admin allowlist guide](../admin-allowlist.md) has a complete script.
  - **A list waiting for confirmation during the upgrade can't be confirmed afterwards.** Save it again. The current list keeps applying until then.
  - **Lists that lapsed under an earlier release** are recorded as lapsed at the first run of the new job, with that run's date.
  - **Rolling deploy.** A node on the previous release still confirms without the new checks and records no lapse.
  - New variable `KILN_ADMIN_ALLOWLIST_LAPSE_CRON` (default `*/5 * * * *`; `false` turns the job off). One expand-only migration, `admin_allowlist_pending_active_hash`, adds a nullable column.

<a id="row-editor-inputs-upgrade"></a>

- **A field sync file that uses the new sub-field and link-field inputs needs this release (#3944).** Nothing to do when you upgrade. This matters when you sync fields to a site on an older release, or roll back.
  - **Field sync.** 1.18.x and older refuse a file with a slider or number input on a sub-field, a search or dropdown input on an item's relationship, or any input on a link field. The message is "this field has no choice of editor input". Choose the default card on those fields before you export for such a release.
  - **Rolling back.** The older release draws the default input, and clears the choice the next time the field is saved. The content itself is not touched.
  - **What looks different.** A link field's plain text that holds a line break now opens in a several-lines box. Before, the one-line box dropped the break on save.
  - No migration and no new environment variable. See [More editor inputs inside rows, items and connections](#row-editor-inputs).

<a id="backup-rescan-rollback"></a>

- **After a rescan has added a backup from a destination, don't roll back past v1.14.0 (#3838).** Nothing to do when you upgrade. The entry has the origin `found`, which releases before v1.14.0 can't read. v1.14.0 to v1.18.1 keep the entry and show its origin as `found`. See [Rescan finds backups on your destinations](#backup-rescan-destinations).

<a id="form-check-unusable-alert-upgrade"></a>

- **New security alert kind `form_check_unusable`, on by default (#4017).** No migration, no setting.
  - **Webhooks.** Existing endpoints, Slack ones included, don't receive `security.form_check_unusable` until an admin ticks it. On a site whose alerts go only by webhook, **Security alerts reach someone** on the security posture page reads **Review** until an endpoint ticks it or **Human verification can't be used** is turned off under **Security alerts**.
  - **Rolling deploy.** A node on the previous release that picks up this alert logs "names an unknown kind; not sent." and marks it handled, so it is lost. The event still counts, so the site isn't alerted again until its settings are saved with a change or retention deletes the event. After the deploy, look in each site's security log for **Human-verification settings can't be used**.
  - **Rolling back.** Those events read "Unrecognized event (form_check_unusable)" on the previous release.

<a id="old-retraction-notices-upgrade"></a>

- **Upgrading from a release before v1.10.0: stop the old nodes before starting the new ones (#2795).** The migration `20261227093012_mask_retraction_lost_excerpts` masks the webhook URL in old "Retraction not delivered" notices, and it runs once. An old node still running after it can store another notice with the full URL. From v1.10.0 on, a rolling upgrade is fine.
  - **It can't be undone.** Rolling back does not bring the URLs back. The endpoints and the delivery log are not changed, so deliveries go on as before.
  - **Backups.** A database backup taken before the upgrade still holds the old notices. Restoring one and starting this release masks them again.

## Added

<a id="editor-changes-list"></a>

- **The content editor's History panel has a Changes list.** Under the version history, **Changes** lists the document's most recent saves that changed its blocks, newest first, up to 30: when, who saved (or "System or API" for a save no user made), and what the save did ("2 blocks edited · 1 block added", "Blocks reordered", or "Content saved" for a save recorded as a whole copy). **View** opens the blocks as that save left them, rendered as the Preview tab renders them. It is read-only: nothing is restored from here, and restoring still goes through the version history above it.
  - **Where it comes from.** The block event log ([below](#block-events-recorded-on-save)), so the list starts at the first save made on this release, and reaches back as far as the log is kept (90 days behind a document's newest old snapshot by default). The panel says when older saves are not listed or no longer kept. The working copy of a published document appears when it is published.
  - **Who sees it.** Whoever reads the document's version history: the site's admins, and editors whose editorial read scope covers the document's type. An editor scoped away from a type who opens one of its published documents sees no list. The event log itself stays closed to editors; the editor page reads it for the one document it has open.
  - **What a preview leaves out.** A fragment block renders nothing in a past state, since what it would inline is the fragment's content now. Fields outside the blocks (title, SEO, custom fields) are not part of it; compare versions for those.
  - The list is read when the History tab is opened and after each save while it is open, not when the editor loads. No migration, no new setting.

<a id="release-image-provenance"></a>

- **The release image carries a signed statement of where it was built (#3909).** The Hex and npm packages have had one since they were first published; the container image, which is what most sites run, had none. From the next release, `release.yml` signs a build-provenance statement for the digest it pushed, with Sigstore and no long-lived key, and stores it in the repository's attestation store and beside the image in the registry.
  - **Check an image** with `gh attestation verify`, naming the repository, the release workflow and the version's tag ([Verifying the published image](../deploy.md#verifying-the-published-image)). A registry tag moved to another image fails the check. Images up to 1.18.1 have no statement.
  - **Publishing waits for an approval.** The job runs in a `release` environment with a required reviewer, and the signing certificate records the environment's name. A maintainer approves each release and release candidate on the run's page ([Cutting a release](../releasing.md#cutting-a-release), step 6).
  - **Not in this change:** a signed list of the image's packages, a vulnerability scan, and base images pinned by digest. They are the rest of #3909.
  - This is the first step of one-button upgrades ([ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)): an updater can only refuse an image nobody signed once images are signed.

<a id="release-manifest"></a>

- **Each release image carries a signed release manifest, a release can be withdrawn with a signed statement, and the System page marks a newer release that is a security fix.** The rest of stage 1 of one-button upgrades ([ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). No updater exists yet, so nothing acts on any of this; it ships first so that every release an updater meets later already has it.
  - **The manifest** says whether the release is a security fix and which advisories it closes, what an operator must do beyond swapping the image, which versions it can be rolled back to, and whether it may be applied unattended. `mix kiln.release.manifest` builds it from the release's `CHANGELOG.md` section and the declarations in `rel/release_manifest.exs`; `release.yml` signs it for the image's digest. Read one with `gh attestation verify … --predicate-type https://kilncms.dev/attestations/release-manifest/v1` ([The release manifest](../releasing.md#the-release-manifest)). Releases up to 1.18.1 have none.
  - **A patch release carries no contract-phase migration**, marked `kiln:contract-ok` or not. `mix kiln.migrations.check --patch-release` checks it against the previous patch's tag, and the release workflow runs it before anything is published ([Patch releases and backports](../releasing.md#patch-releases-and-backports)).
  - **Withdrawing a release** is a workflow run from the release's tag, behind the same approval as publishing. It tells an updater not to apply the release unattended and changes nothing else ([Withdrawing a release](../releasing.md#withdrawing-a-release)).
  - **On the System page** (`/editor/system`, platform admins), "Update available" has a red **Security fix** badge when the release list on kilncms.dev marks the newer release as one, and **Includes security fixes** when an earlier release you have not taken was. It is a label: it repeats the release list, which is not signed, and does not say this installation is affected. The **Security notices** line still answers that.
  - **Maintainers of a fork that publishes its own release feed:** add an optional boolean field `security_fix` to the `release` type, then run `elixir scripts/publish_releases.exs --all`. Without the field, releases are published as before and the run says the field is missing.
  - **Cutting the next minor fails until it has an entry in `rel/release_manifest.exs`.** That is on purpose: a minor must say whether it asks anything of the operator.
  - No migration, no new environment variable.

<a id="upgrade-requests"></a>

- **The database gains the upgrade request and the upgrade report, the first in-app piece of one-button upgrades.** Nothing uses them yet: there is no button and no updater. The endpoints an updater will reach them through are the next entry ([ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md), stage 2).
  - **An upgrade request** is a platform admin's wish to move to one named final version. It holds no image, digest or URL. At most one is open at a time; a pending one times out after an hour and a claimed one after two.
  - **An upgrade report** is what the updater will write: upgraded, refused, failed or rolled back, with a reason from a fixed list and no free text. A final report closes the request it names.
  - **Who can do what.** A signed-in platform admin asks, cancels and reads. An API key can do none of it, whatever its access. The updater, which is not a user, can read the open request, claim it and write reports, and nothing else.
  - **Six new entries in the installation's security log:** upgrade requested, claimed, canceled, expired, closed, and report received. Reading a request records nothing.
  - **A staging copy** drops both tables' rows when it is scrubbed.
  - One expand-only migration, `add_upgrade_requests_and_reports`, adds two tables. A sweep runs every five minutes to mark timed-out requests. No new environment variable.
  - **For developers.** `KilnCMS.Security.UpgradeRequest` and `KilnCMS.Security.UpgradeReport` are in the existing `KilnCMS.Security` domain, so an overlay project's `:ash_domains` list does not change. `KilnCMS.Security.Updater` is the actor.

<a id="updater-credential"></a>

- **The updater has a credential and three endpoints, the second in-app piece of one-button upgrades.** No updater exists yet and the console has no way to create the credential, so nothing calls them ([ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md), stage 2).
  - **The credential** is its own kind, not an API key. Its token starts with `kilnup_`, is shown once when it is made, and is stored only as a hash. It expires within a year at most, can be bound to networks like an API key, and can do three things: read the open upgrade request, claim it, and write a report. It signs in as no user, so it reads no content and reaches no other API.
  - **The endpoints** are `GET /api/updater/request`, `POST /api/updater/request/claim` and `POST /api/updater/reports` ([Updater endpoints](../api.md#updater-endpoints)). They are **Experimental**. They answer the same 401 whatever was wrong with the token, are rate limited with sign-in, and are not behind the console's admin IP allowlist: an updater runs on the host and calls the site's public address.
  - **Revoking a credential** also releases a request it had claimed, so a stolen token cannot hold the button for the two hours a claim lasts.
  - **A restore** revokes every updater credential and ends every open upgrade request, as it already revokes API keys, so it brings back neither a revoked credential nor a wish that was since cancelled. **A staging copy** drops the credentials when it is scrubbed.
  - **Three new entries in the installation's security log:** credential created, credential revoked, and a credential presented from outside its networks. A token nobody issued records nothing.
  - One expand-only migration, `add_updater_credentials`, adds one table. No new environment variable.
  - **For developers.** `KilnCMS.Security.UpdaterCredential` is in the existing `KilnCMS.Security` domain. `KilnCMSWeb.Plugs.UpdaterAuth` turns the token into a `KilnCMS.Security.Updater` actor on a router pipeline of its own.

<a id="upgrade-policy-command"></a>

- **The image has a policy command, the third in-app piece of one-button upgrades.** `bin/upgrade-policy` decides whether an upgrade may go ahead. No updater exists yet, so nothing calls it ([ADR 0121](../decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). It is **Experimental**; its input, output and exit codes are in [The policy command](../releasing.md#the-policy-command).
  - **What it does.** An updater will check signatures and then hand this command the signed statements for the running image and for the candidate. The command answers `apply`, `refuse` with a reason, or `wait` with a time to try again. It reads the signing certificates itself and requires this repository, the release workflow, a version tag, the `release` environment and a GitHub-hosted runner.
  - **The rules.** Never a downgrade, a pre-release, a skipped minor or a major. A later patch of the running minor, or the next minor. A button press may apply a withdrawn release, with a warning; an automatic run may not. An automatic run applies only a security patch of the running minor that asks nothing of the operator, after its delay and inside the maintenance window. A site on a release candidate may move only to that version's final release, by the button.
  - **It runs with nothing.** No network, no environment variables, no secrets and a read-only file system. It is run from the image already running, so the first release that has it is the oldest an updater can upgrade from.
  - **A release can demand a newer policy.** A manifest may carry `requires.policy`; an older command refuses such a release instead of ignoring a rule it does not know. `mix kiln.release.manifest` cannot write that field yet.
  - **For release managers.** Once the release workflow has attested a manifest for a tag, do not run it for that tag again: a second run moves the version tag to a second signed image ([The release manifest](../releasing.md#the-release-manifest)).
  - **The reports API accepts more reasons.** `POST /api/updater/reports` knows the policy's refusal reasons, such as `policy_too_old` and `already_running`. No migration: an unknown reason was already stored as `other`.
  - The image also gains `share/upgrade-policy/selftest.json`, a made-up input the image build runs the command against. It names no real repository and is signed with a throwaway key.
  - No migration, no new environment variable, and nothing for a running site to do.
  - **For developers.** `Kiln.Release.UpgradePolicy` is Internal; the command's JSON is the contract. `reach/2` says which versions are in reach of a running one.

<a id="backup-setup-encryption-step"></a>

- **Backup setup has an Encryption step (#3824).** Encrypting backups arrived in 1.18 with only environment variables and a guide. The setup page (`/editor/backups/setup`, platform admins) now helps you get a key and says what to do with it. It is the fourth of five steps, before **First backup**, so the first backup can already be encrypted.
  - **Two ways to a key.** Make one offline with `age-keygen -pq` and paste its public `age1pq1…` recipient into **Check a recipient** (recommended: the secret never reaches the server). Or click **Generate a key here**: the key is shown once, to download or copy, and the page goes on only after you confirm you saved it. Kiln doesn't keep it.
  - **Public key only is the recommended setup.** The server then can't read its own old backups, and neither can anyone who takes it over. The guide used to recommend a key on the server plus an offline one; it now lists that as the simpler, less safe choice ([compare them](../backups.md#encrypting-backups)). Nothing changes for a site already set up either way.
  - **Then what to set.** The page shows the variable and value to set on every node, by the mode the node is already in, and reminds you that cron's `scripts/backup.sh` needs the same variable. It sets nothing itself: the step reads **Done** after you set the variable and restart. It reports only the node serving the page.
  - **Recommended, not required.** With encryption off, setup still finishes and the overview shows no reminder. A finished setup says "They aren't encrypted: encrypting them is recommended."
  - **When it won't generate.** Generating is off while the console shares its address with your organizations' sites (`KILN_CONSOLE_HOST` unset and more than one organization), and on a server whose OpenSSL has no ML-KEM-768, where a backup key would stop the boot.
  - **Losing the key loses the backups encrypted to it.** Keep it somewhere that doesn't depend on the server.
  - No migration and no new setting. Rolling back removes the step and leaves your encryption settings as they are.
  - Steps: [Make a backup key on the setup page](../backups.md#make-a-backup-key-on-the-setup-page). Changing a key, routinely or after a leak: [Backup encryption keys](../secrets-rotation.md#backup-encryption-keys).

<a id="form-mail-without-answers"></a>

- **A form's notification email can leave the submitted answers out (#3826).** Mail crosses relays whose key exchange Kiln can't choose, so a form that collects health or other sensitive data is better off mailing only that something arrived. The builder's **Notifications** tab has a new setting, **What the email contains**.
  - **Three choices.** "This installation's default", which says in brackets what it is; "The submitted answers"; and "Only a link to the form's entries in Kiln". The default is the answers, or the link under `KILN_CRYPTO_PROFILE=pq_required`.
  - **What the link-only mail says.** Its subject is "New form submission on" and the site's name, and its link opens the form's **Entries** tab. It leaves out the answers, the field names, the visitor's address and the form's name, because a form's name can say as much as an answer.
  - **Who can open the link.** Only an administrator of the site.
  - **When it applies.** The choice is read when the mail is sent, so a change also covers mail that is queued or retrying. The mail that holds the answers is unchanged.
  - **What it doesn't cover.** The visitor's confirmation email still carries each answer its text names with a `[field:…]` token (the tab says so when that applies), and the `form.submitted` webhook still carries every answer.
  - **For developers.** `KilnCMS.CMS.Form` has a public `notify_contents` attribute (`:default`, `:include` or `:omit`), accepted by `CMS.create_form` and `CMS.update_form`. `KilnCMS.Forms.NotificationContents.include?/2` gives the answer for a form. The form builder also opens on the tab named in `?tab=`, such as `/editor/forms/<id>?tab=entries`.
  - Upgrading or rolling back: [the upgrade note](#form-mail-link-upgrade). Steps: [Choose what the notification contains](../forms.md#choose-what-the-notification-contains).

<a id="minimal-push-payloads"></a>

- **Push notifications can leave out what happened (#3825).** Browsers fix how a push is encrypted (P-256), so one recorded today could be read by a future quantum computer. `KILN_PUSH_PAYLOAD=minimal` sends the same payload for every event and every site: "New notification", with a link to the inbox, where the detail is read over TLS.
  - **`full`** is what Kiln sent before: what happened, the content type's name, a link to a filtered list and the site's icon.
  - **Unset,** it is `minimal` under `KILN_CRYPTO_PROFILE=pq_required` and `full` otherwise. Any other value stops boot.
  - **When it applies.** The setting is read when a push is sent, so pushes that are queued or retrying follow it.
  - **Several sites.** A notification doesn't say which site it is about, and tapping it opens the inbox of the site the device subscribed on. Each site's inbox lists only its own, and [says where else you have unread notifications](#inbox-other-sites).
  - **What still shows.** The push service still sees which server sent the push, to which device and when.
  - **For developers.** `KilnCMS.Push.Payload` decides, and `KilnCMS.Push.Worker` asks it just before encrypting. The service worker reads a new `renotify` key.
  - Upgrading: [the upgrade note](#minimal-push-payloads-upgrade).

<a id="inbox-other-sites"></a>

- **The inbox says when you have unread notifications on your other sites (#3825).** A push reaches all your devices whichever site it is about, and with `KILN_PUSH_PAYLOAD=minimal` it opens the inbox of the site the device subscribed on, which could be empty with no hint where to look. For example, `/editor/inbox` now shows "3 unread on Clinic B", with a link to that site's unread inbox.
  - **Which sites.** Those you are an editor or admin of now, through a membership of the site. A site you were removed from isn't listed, even if notifications are still stored there. A platform admin is told only about sites they are a member of.
  - **Without `KILN_CONSOLE_HOST`,** when there are several organizations, the inbox says only that another of your sites has unread notifications, not which or how many. The console then shares an address with the sites, and script that a site's admin adds could read it.
  - **Only on the inbox.** The bell and its number still count the current site. If Kiln is already open on the device, tapping a push only brings it to the front, so open the inbox yourself.
  - No migration and no new setting.

<a id="minimal-workflow-mail"></a>

- **Workflow and task mail can leave out what it is about.** Mail crosses relays whose key exchange Kiln can't choose, so one recorded today could be read by a future quantum computer. `KILN_WORKFLOW_MAIL_CONTENTS=minimal` sends the same mail for every event: "New notification in Kiln", with a link to the reader's inbox, where the detail is read over TLS. The daily task digest has no inbox row, so it says "You have open tasks in Kiln" and links to the task list.
  - **`full`** is what Kiln sent before: the document's title, who acted, the start of the comment or the task's note, and a link to the document.
  - **Unset,** it is `minimal` under `KILN_CRYPTO_PROFILE=pq_required` and `full` otherwise. Any other value stops boot.
  - **When it applies.** The setting is read when a mail is sent, so queued and retrying mail follows it. Who gets the mail doesn't change.
  - **Why the link goes to the inbox.** A document's address names its content type, and "hiv-intake" says enough.
  - **What still shows.** The relay sees the sender, the recipient, the time and the link's host, which names the site.
  - **Language.** Minimal mail is in the installation's default language and has a plain-text part. Full mail is still in English.
  - **Not covered.** Automation rules' email, whose address an administrator chose. Registration, webhook, security and backup mail is unchanged too.
  - **On the settings page.** `/editor/settings` says so under **Email notifications** when mail is minimal.
  - **For developers.** `KilnCMS.Notifications.MailContents` decides, and `WorkflowMailWorker` and `TaskMailWorker` ask it after their recipient checks.
  - Upgrading: [the upgrade note](#minimal-workflow-mail-upgrade). Details: [What workflow and task mail says](../environment-variables.md#what-workflow-and-task-mail-says).

<a id="custom-where-several-conditions"></a>

- **A JSON:API query string can carry several `custom_where` conditions (#2912).** Number them from `0`: `custom_where[0][name]=price&custom_where[0][int][gt]=10&custom_where[1][name]=color&custom_where[1][string][eq]=red`. This form used to be a `400`. A record has to meet every condition. It works on the list, the published feed, the search routes and `/{id}`, takes `_or` / `_and` / `_not` groups, and keeps the same limits as GraphQL's `customWhere` (10 conditions at the top of the list). The numbers only set the order, so gaps are fine. The unnumbered `custom_where[][…]` form still works and still holds one condition; don't mix the two in one request. See [Typed conditions](../json-api.md#typed-conditions-custom_where).

<a id="site-own-human-verification-keys"></a>

- **A site admin can give their site's public forms their own human-verification provider and keys, or turn the check off for the whole site (#2505).** Until now every site used the operator's one provider account, whose key had to list every site's domain. **Configure → Integrations → Human verification** (`/editor/human-verification`) now takes a provider (Turnstile, reCAPTCHA v2, or the plugin's the operator names), a site key and a secret key, and can test the saved secret. Sign-in and registration keep the operator's keys on every site. With its own keys, a site's forms accept checks completed on that site's hosts and on `CHALLENGE_HOSTNAMES`, not on other sites' hosts. Settings that are saved but can't be used never take the check off: entries are held in Spam and the form builder says why. In that state a form's schema can have `"challenge": null` while submissions answer `"challenge": "held"`. The verify telemetry event gains `source` (`:site` or `:operator`). The secret is encrypted under `SECRET_KEY_BASE` and is never shown again. See [A site's own keys](../human-verification.md#a-sites-own-keys).

<a id="role-grant-and-webhook-endpoint-events"></a>

- **The security log records field grant changes and webhook endpoint changes (#3800, #4031).** Both decide who can touch content or where it is sent, and neither left a durable record.
  - **Role field grants changed** (`role_field_grants_changed`): a custom role's `field_grants` or `field_read_grants` changed on **Team**, by `mix kiln.fields.import --grants`, or by adding or deleting a role that has some. It holds how many entries and content types changed and whether the role now allows more than before, never the names. An import's dry run records nothing. A custom field rename that moves a grant to the new name records nothing: it changes no access.
  - **Webhook endpoint changed** (`webhook_endpoint_changed`): an endpoint was added, given another URL, or deleted. It holds which of the three and the format, never the URL or the secret.
  - **Member field grants changed** (`member_field_grants_changed`, #4031): a member's own `field_grants` or `field_read_grants` changed on **Team**, or an account's from code. It holds counts, whether the grants now allow more than before (judged together with the member's custom role and account), and `level`, `site` or `platform`. Never the names.
  - **Webhook endpoint changed** is also written when an endpoint is switched on or off or its events change (#4031): how many events were added and removed, whether it is on, and by name the events carrying unpublished content that its URL now receives and did not before. Kiln switching a failing endpoint off is not recorded.
  - **Site setting changed** for **Rename the key in these entries too** in the form builder now holds the old and new key (`from`, `to`).
  - Neither new event raises a security alert. No migration. After a rollback, the older release lists the new events as "Unrecognized event". See [The security log](../security-events.md#what-is-recorded).

<a id="breached-password-hint-settings-setup"></a>

- **The breached-password hint is on the change-password form and `/setup` (#3803).** While `BREACHED_PASSWORD_CHECK` is on, the new-password box in account settings and the admin password box in first-run setup say that a password found in a public breach may be flagged or refused, as the reset form does. The wording is the same for every account, so it says nothing about an account's role or a site's policy. It is hidden while the check is off.

<a id="site-registration-closed"></a>

- **A site admin can close registration on their own site.** Until now registration could only be closed for the whole deployment, at build time (`config :kiln_cms, :registration_enabled, false`). **Registrations → Settings → Close registration on this site** (`/editor/registrations`, the admin tier on the site) closes it for one site and leaves the others as they are. It is off by default and has no environment variable.
  - **No sign-ups.** A password sign-up on the site's host is refused before anything is created. An address that has an account and one that has none get the same answer, and nobody is mailed. The sign-in page stops showing the register form and the link to it, and `/register` goes to `/sign-in` with "Registration is closed on this site."
  - **The site's own single sign-on gives nobody a first membership.** An unknown address is not given an account, and an existing account with no membership or registration on the site is not given one. Both see "Registration is closed on this site, so its single sign-on admits only people who already belong to it. If you were invited, use the link in your invitation email." Someone who already has a membership or a registration there, in any state, signs in as before.
  - **Paying and re-applying give no first membership either.** Checkout for a paid membership is refused for an account that holds no tier on the site; one that already has access can still pay. An applicant the expiry turned away can't put themselves back on a closed site's waiting list from **Your account**.
  - **Earlier sign-ups that never confirmed can no longer confirm.** An account that signed up on the site before it closed and has not confirmed its address is refused by the confirmation link, by a password reset and by a magic link, with "Registration is closed on the site this account signed up on, so its email address can't be confirmed. Ask an administrator of the site for an invitation." **Send a new confirmation email** on **Your account** sends nothing and says the same. What decides is the site the account signed up on, not the host the link is opened on: a site where its own sign-up made it a *Viewer* no admin has touched since, or where its registration is waiting or was turned away. A membership an admin gave, approved or edited doesn't count, and an account with no membership at all is the default site's to decide.
  - **Closing does not remove anyone.** An unconfirmed account keeps whatever its sign-up gave it: on a site that did not hold sign-ups for approval it is already a *Viewer*, stays signed in and can still sign in with its password. Remove it on **Team**, or reject it on **Registrations**, to keep it out.
  - **Still open.** Invitations work, by the link and, for an address with no account, through the site's own single sign-on; an existing account accepts by the link. Accepting one confirms an unconfirmed account. The deployment's own single sign-on (`OIDC_*`) is unchanged, since it signs in to the whole installation. Confirmed accounts, `/setup` and every other site are untouched.
  - **Fails closed.** If the setting can't be read, the sign-up, the first single sign-on membership, the checkout, the re-queue or the confirmation is refused, and can be tried again: nothing is created and a confirmation link is not used up.
  - **It only narrows.** A site cannot open registration the deployment closed. While a site is closed its two approval switches have nothing to act on, and the page says so.
  - **From code.** `CMS.save_site_registration/2` takes `registration_closed`. A call that leaves it out keeps the stored value, unlike the approval switches, so only a save that names it opens a closed site. `KilnCMS.Accounts.RegistrationPolicy.settings/1` returns `registration_closed`, and `RegistrationPolicy.closed/1` answers that alone. `RegistrationRefused` gains the reason `:closed`, `KilnCMS.Accounts.ConfirmationResend.request/2` the error `:closed`, and `KilnCMS.Accounts.SiteSso.Admission` the refusal `:registration_closed`.
  - Steps: [Close registration on a site](../account-administration.md#close-registration-on-a-site). Why confirmation is refused too, and why the site signed up on decides: [ADR 0122](../decisions/0122-a-site-that-closes-registration-also-refuses-to-finish-registrations-in-progress-and-the-site-signed-up-on-decides.md).

<a id="form-entry-and-governance-export-events"></a>

- **The security log records form entry and governance downloads (#3816).** Both files can hold personal or legal records, and neither download left a trace.
  - **Form entries exported** (`form_entries_exported`): who, which form, the status filter, how many entries were sent, and whether the browser stayed to the end.
  - **Governance trail exported** (`governance_exported`): who, the content item and the format, for a JSON or CSV trail. A download of the content health list is recorded with the number of items.
  - Never what a file said. Refused downloads and `HEAD` requests record nothing. Neither raises a security alert. No migration. After a rollback, the older release lists the new events as "Unrecognized event". See [The security log](../security-events.md#what-is-recorded).

<a id="data-export-custom-role"></a>

- **The personal-data export names the custom role on each site membership (#3033).** Each entry under `site_memberships` in **Export my data** has a new `custom_role`: the role's name, or `null` when the membership has none. The role's description and grants are not included. People still can't read roles; the export reads only the names of the roles on the person's own memberships. See *Access / portability* in [data-flows.md](../data-flows.md).

<a id="malware-scanner"></a>

- **A malware scanner, ahead of file uploads on forms** (part of #2263). `KilnCMS.AntiVirus` sends a file to the operator's ClamAV daemon over TCP or a Unix socket. It scans the files of the [File upload field](#form-file-field). A file is clean only when all of it was sent and the daemon answered exactly `stream: OK`; not configured, down, slow, busy, over a limit, a cut or unknown answer and a crash all refuse it. One deadline (`CLAMAV_TIMEOUT_MS`, 30 seconds) covers the whole scan, and at most 4 run at once on a node. `CLAMAV_HOST` and `CLAMAV_SOCKET` together are refused, not resolved. Security posture has a new **Malware scanner** line: not applicable until a scanner is set up, then Review when it doesn't answer or its signatures are more than 7 days old. The compose files have an `antivirus` profile, which needs 3 to 4 GB of memory. `clamd` has no password and no encryption, and by default answers `OK` for files it gave up on: keep it on a private network and set the `clamd.conf` options in the environment variables guide.

<a id="custom-role-and-download-events"></a>

- **The security log records custom role changes and two more downloads (#4042).** A custom role decides what a member may edit and read, and changing it left no record.
  - **Member custom role changed** (`member_custom_role_changed`): a member was given a custom role, another one, or none. It is written for a change on **Team** or over the API, an accepted invitation, single sign-on, a removed membership, and a deleted role, which records one entry for each member who held it. It holds the roles' ids, never their names. If the entry can't be written, the change isn't made.
  - **Translation file exported** (`translations_exported`): who downloaded an XLIFF file, how many items, their content types and the target language. The file can hold unpublished text.
  - **Security log exported** (`security_log_exported`): who downloaded the log as CSV, the type filter, how many rows and whether the download finished. It never says which person the log was filtered by. The instance log records its own downloads.
  - **Webhook endpoint changed** now names `form.submitted` when an endpoint's URL starts receiving it, because it carries what visitors typed. New endpoints are subscribed to it by default.
  - Analytics, redirect and field definition downloads are still not recorded; [The security log](../security-events.md) gives the reasons.
  - None of the new events raises a security alert. No migration. After a rollback, the older release lists them as "Unrecognized event".

<a id="form-entry-files"></a>

- **Files attached to form entries: storage, deletion and download** (part of #2263). The [File upload field](#form-file-field) creates them.
  - **What is accepted.** PDF, Word, Excel, PowerPoint, JPEG, PNG, GIF and WebP up to 5 MB, told by the file's bytes. Macros, encrypted files and the old `.doc`, `.xls` and `.ppt` are refused, and so is every file when no malware scanner answers. Metadata is removed from images and PDFs, not from Office files.
  - **Private.** The file goes to the site's private storage, and only an admin of the site can download it. Each download is a `form_file_downloaded` event in the security log: ids, never the file name.
  - **Deleted with its entry**, whether by hand, the spam prune, retention, erasure by address or deleting the form, by a job queued with the deletion. An hourly job deletes what is left and uploads that never became an entry.
  - **New setting.** [`KILN_FORM_FILE_SWEEP_CRON`](../environment-variables.md), default `20 * * * *`. `false` turns the hourly job off. It runs on the `media_maintenance` queue.
  - **Backups.** Deleting an entry doesn't remove its files from a backup or from a bucket that keeps old versions.

<a id="ml-dsa-content-signing-keys"></a>

- **Kiln can store, publish and check ML-DSA-65 content-signing keys (first part of #3829).** This is the checking half of [post-quantum content signatures](#ml-dsa-signed-manifests), which are in this release too. Published content is signed with RSA, which a large enough quantum computer could forge, and a manifest is meant to be checked for years. A manifest can therefore carry an ML-DSA-65 signature beside its RSA one.
  - **`GET /api/provenance/public-key`** has a new `additional_keys`: the ML-DSA-65 keys, with the same fields as `keys`. `keys` stays RSA only, because some tools fail on any other kind. If a key can't be read, the field is left out and the answer isn't cacheable.
  - **Both verify endpoints** have a new `signatures`: the algorithm, key id and `result` of each signature. `status` keeps its four values, and existing manifests get the verdict they always got.
  - **If you wrote your own verifier,** ignore fields you don't know but leave them in the bytes you verify, and compare a manifest's `signed_with` list with the signatures it carries. [Verifying independently](../provenance.md#verifying-independently) has a script that does it.
  - **Settings.** `KILN_PROVENANCE_RETIRED_KEY_FILES` and `:retired_keys` also take ML-DSA-65 public keys, and `KILN_PROVENANCE_REVOKED_KEY_IDS` covers them.
  - **Upgrading.** One expand-only migration, `add_provenance_signing_keys`, adds an empty table and a nullable column, `published_artifacts.manifest_key_ids`. The ordinary migrate step is all it needs. The staging scrub empties the new table, and `mix kiln.vault.reencrypt` covers its two sealed columns.
  - **Rolling back is safe.** The older release ignores the table and the column, and skips an ML-DSA-65 file in the retired list with a warning. Artifacts it fires are counted by their earlier keys in the coverage telemetry after you upgrade again, until they are next fired.

<a id="ml-dsa-signed-manifests"></a>

- **Published content is signed with ML-DSA-65 as well as RSA, and you can require both signatures (second part of #3829).** Every manifest fired while there is an ML-DSA-65 key has both. Without a usable one it has RSA alone and says so, and publishing carries on.
  - **The key** is made at `/setup`, or about ten minutes after boot on an existing install. `KILN_PROVENANCE_ML_DSA_KEY_FILE` mounts one of your own, which then signs instead. A key that exists and can't sign is reported and never replaced by itself: [rotate it](#ml-dsa-key-rotation), or mount one. [Check the key](../provenance.md#check-the-key-and-try-again) lists each problem. The staging scrub has the clone make its own.
  - **By default the second signature is an addition.** An RSA signature alone still verifies, because everything fired before this has only that, so by default a forged RSA signature still passes. `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES=true` changes it: such a manifest is then `unverifiable`, with the new reason `signature_required`, or `signature_not_checked` on a server without ML-DSA-65. Fire all content again before you turn it on ([steps](../provenance.md#require-both-signatures)).
  - **What counts as verified.** With an ML-DSA-65 signature there, both must be valid, except that the RSA key may be revoked. Revoking an RSA key therefore leaves those manifests on the ML-DSA-65 signature alone. An RSA key id this instance has never held doesn't verify.
  - **`GET /api/provenance/public-key`** has a new `required_signatures`, so someone checking a copy can apply the same rule. The field is only as trustworthy as the TLS connection it came over. While the active RSA key is revoked, the `503` also carries `additional_keys` and `required_signatures`.
  - **`mix kiln.provenance.coverage`** has a new line, "Both signatures": how many published artifacts would verify with both required. The telemetry gauge is `kiln_cms.provenance.coverage.both_signed`.
  - **Manifests are about 4.5 KB larger**, for each surface of each document. ML-DSA-65 signatures are randomised, so the manifest of an artifact fired before 1.7, which is signed on request, differs each time. Don't hash or compare manifests.
  - **Unchanged.** History anchors, checkpoints and version signatures have an RSA signature only and ignore the setting.

<a id="ml-dsa-key-rotation"></a>

- **A platform admin can rotate the ML-DSA-65 key Kiln generated, and what the old key signed keeps verifying (third part of #3829).** Before, the only way to replace a key that no longer worked, or that you no longer trusted, was to mount one of your own.
  - **Where.** A new page, **Configure → Outbound → Content signing** (`/editor/content-signing`), for platform admins only. It shows the RSA key, the ML-DSA-65 key and the retired ones, whether each works and whether what it signed can be verified. **Rotate key** replaces the ML-DSA-65 one. From a shell, `bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key()'` shows the key and the command to rotate it. While the console shares its address with several organizations' sites, only the shell works. [Steps](../provenance.md#rotate-the-generated-ml-dsa-65-key).
  - **What it does.** A new key signs at once on every node, with no restart and nothing to fire again. The old one is kept as retired, and its private half is erased from the database, so a rotation can't be undone. Backups from before still have it.
  - **Save the new public key outside the database.** The page shows it to copy. After you restore an older backup, it lets you go on [verifying what the new key signed](../provenance.md#after-you-restore-an-older-database).
  - **Rotating doesn't revoke.** If the old key leaked, also list its id in `KILN_PROVENANCE_REVOKED_KEY_IDS`, restart every node, and fire your content again, [in that order](../provenance.md#if-the-generated-ml-dsa-65-key-leaked). If `SECRET_KEY_BASE` leaked, change it before you rotate.
  - **It repairs a key that can't sign:** one that can't be decrypted, was altered or is revoked. Old content that didn't verify before doesn't afterwards either, and has to be fired again.
  - **Refused** while an ML-DSA-65 key is mounted, while provenance is off, and on a server that can't use ML-DSA-65.
  - **Forget** deletes a retired key that no configured `SECRET_KEY_BASE` opens, on the same page or with `KilnCMS.Release.forget_provenance_signing_key/1`. `mix kiln.vault.reencrypt` reports such a key as unreadable every time, and now says what to do about it.
  - **Advice corrected.** The guides said to copy `public_key_pem` out of the database and register it when a key no longer opens. Fire the content again instead, or [check the key's id first](../provenance.md#register-a-public-half-from-the-database) against a copy kept outside the database.
  - **Recorded.** The instance security log gains [`provenance_key_rotated` and `provenance_key_forgotten`](../security-events.md#provenance-signing-keys), with the key ids and who did it.
  - **For developers.** `KilnCMS.Provenance.MlDsaKey` gains `state/0`, `rotate/2` and `forget/2`. Nothing is added to the JSON:API, GraphQL or MCP.
  - **Unchanged.** The generated RSA key has no rotate action: mount a key to replace it. No migration, no new setting and no upgrade step.

<a id="form-file-field"></a>

- **A form can take a file: the new File upload field (#2263).** An admin adds **File upload** from the builder's palette, and a visitor sends one file per field with the form. See [Take a file on a form](../forms.md#take-a-file-on-a-form).
  - **What is taken.** PDF, Word, Excel, PowerPoint, JPEG, PNG, GIF and WebP, told by the file's bytes. 5 MB per file and 8 MB for all the files of one submission. Over 8 MB the server stops reading and the visitor gets a plain "The files are too large" page (HTTP 413); with JavaScript the browser refuses the file before sending it.
  - **A file is taken only after a passed human check.** A form with a file field needs a human check that is enforced and usable. Otherwise uploads are off for that form. A submission with a file whose check did not pass is refused; without a file it is still held in Spam, as before.
  - **What happens to it.** The file is read only after every cheaper check: the other fields, its size and type, the human check, and two byte budgets (40 MB a minute per address, 2 GB in ten minutes per form, counted per node). Then it is scanned by ClamAV, cleaned and stored privately. If the scanner doesn't answer, the file is refused.
  - **What is not cleaned.** Metadata is removed from images and PDFs, so a signed PDF loses its signature. Word, Excel and PowerPoint files keep their author and company names. The builder says both under the field.
  - **Download.** On the **Entries** tab the file's name is a download link, for admins of the site only. Each download is a `form_file_downloaded` event with ids, never the name. No preview and no signed links.
  - **Only the name travels.** The notification mail, the autoresponder, the `form.submitted` webhook and the CSV export carry the file's name, never the file.
  - **HTML forms only.** `POST /api/forms/:slug` takes no file. A form with a required file field answers 422 with `code: "file_upload_unsupported"`. `GET /api/forms/:slug` lists each field with `supported` (false for a file field), `accept` and `max_bytes`. The JS client's types and the Elixir client's docs have them.
  - **When the site can't take files** (no scanner, no qpdf 11.10 or newer, no private storage): an optional file field is not shown and the form still works; a form with a required one is closed with a fixed text that doesn't say why. The builder says why. A scanner that is set up but down closes nothing: each file is refused with "try again in a few minutes".
  - **Security posture.** **Malware scanner** is now **Review** when no scanner is set up and any form has a file field, and **Not applicable** only while none has.
  - **Telemetry.** `[:kiln_cms, :forms, :upload]`, with the result only, exported as `kiln_cms.forms.upload.count` ([Observability](../observability.md#form-file-uploads)).
  - **The sweep** now leaves a store alone for the rest of a run after it refused three deletes in a row.
  - No migration. [What to set up first](#form-file-field-upgrade).

<a id="withdrawn-page-still-shown"></a>

- **Kiln tells a site's admins when a withdrawn page is still shown (#3980).** Before, nobody was told when a page check ended "Still shown": you had to go and look, on the item's governance page for instance.
  - **Who hears about it.** The admins who hear about the site's webhook failures get a notification. Those with the webhook failure emails switched on, which is the default, also get an email. That switch now covers both, and its label says so.
  - **When.** Once per check, when Kiln has stopped looking and the last answer still showed the item. A check that ended "No usable answer" or "Can't tell" sends nothing.
  - **What it says.** What Kiln saw and when it last looked. The email names the endpoint with its address masked and leaves out the item's title.
  - **When it clears.** A newer check of the same item on the same endpoint marks older unread notices read. Nothing is sent if the item is published again first.
  - **Page checks panel.** Removing an address moves the keyboard focus to the panel's heading and keeps a form you have open for another address. The panel links to the guide.
  - No migration and no new setting. See [When a withdrawn page is still shown](../webhooks.md#when-a-withdrawn-page-is-still-shown).

<a id="backup-rescan-destinations"></a>

- **Rescan finds backups on your destinations that aren't in History, and adds them (#3838).** After a server or its database was rebuilt, the backups on a destination were still there, but History didn't list them. A platform admin can now select **Rescan** beside **History** on the Backups page, or someone on the server can run `bin/backup rescan --destinations`. See [Rescan for backups missing from History](../backups.md#rescan-for-backups-missing-from-history).
  - **What is added.** Whole backups that aren't in History and whose newest file is more than 24 hours old. The same backup on several destinations is one entry. It shows as imported and unverified, doesn't count in the backup status, and is never deleted automatically, on this server or on a destination. The entry can't be removed. If another installation keeps its backups in the same place, those are added too.
  - **What is reported instead.** Incomplete backups, one with an empty `.sha256` file included, and copies whose files or sizes differ or can't be compared.
  - **Limits.** 500 new backups per rescan, 2 minutes per destination and 10 minutes for all of them. A destination that fails doesn't stop the others. Destinations are only read, disabled ones included.
  - **Who.** Platform admins, and the server's command line. The page refuses it while the console shares its address with several organizations' sites.
  - **Security log.** Each rescan is one `backup_rescanned` event in the instance log. That includes `bin/backup rescan` without `--destinations`, which still looks only in this server's backup directory.
  - **Destinations that can't be listed whole.** A listing now fails, instead of leaving files out, when a server directory can't be read, when a WebDAV or S3 server doesn't tell the size of a file with a backup's name, or when a link or a folder has such a name (server directory and SFTP; folders on WebDAV). Retention is skipped there until that file is moved away, and the Backups page names it. A missing `db/` or `media/` folder still counts as empty.
  - **Scripts.** `--destinations` adds keys to the JSON of `bin/backup rescan`; without it the keys are as before. In `bin/backup list --json`, a backup found this way has the `origin` `"found"`.
  - **Plugins.** A backup destination's `list/1` may answer `bytes: nil` when the store doesn't tell a file's size.
  - **Upgrade and rollback.** No migration and no new setting. After a rollback, v1.14.0 to v1.18.1 keep a found backup and show its origin as `found`. Don't roll back past v1.14.0 once History holds one: older releases can't read that entry.

<a id="row-editor-inputs"></a>

- **More editor inputs inside rows, items and connections (#3944).** #2673 gave sub-fields a choice of input for a select and plain text only. An admin picks the input in the sub-field's or link field's own form, under **Editor input**.
  - **Slider.** An integer or float sub-field with both a minimum and a maximum offers **Slider**, in a group and in flexible items at any depth. **Set a value** and **Clear** act on that one cell. **Clear** shows on a required sub-field too, so a row can go back to blank.
  - **Dropdown list.** An item type's relationship sub-field offers **Dropdown list**, with the limit a field of the record has: up to 100 records the editor may read, and the search box past that. The items of one field share a single read when the editor opens.
  - **Link fields.** A select offers **Dropdown**, **Radio buttons** and **Buttons**; plain text offers **One line** (the default, as before) and **Several lines**. The input shows on both sides of the connection. A number keeps its number box.
  - **Badge.** A sub-field's or link field's line in the fields list names its input when it isn't the default.
  - **Schema export.** `x-kiln-widget` can now be `slider` or `number` on a sub-field, `dropdown` or `autocomplete` on an item's relationship, and any of the link-field inputs. Additive.
  - The rich or plain text choice for sub-fields follows separately.
  - No migration. Read the [upgrade note](#row-editor-inputs-upgrade) if you use field sync. See [Editor inputs on sub-fields](../extending-content.md#editor-inputs-on-sub-fields) and the section after it, on link fields.

<a id="form-check-unusable-alert"></a>

- **Security alert when a site's own human-verification settings can't be used (#4017).** While they can't, every form on the site that asks for a check holds its entries in Spam, even when the visitor completed the check, and refuses submissions with a file. Spam is deleted after 30 days by default, so real entries could go before anyone looked. Now the first submission that finds the problem records a `form_check_unusable` security event and raises the site alert of the same name: the bell, an email to the site's admins with the cause and the fix, and the webhook event `security.form_check_unusable`.
  - **Three causes:** the saved secret key can't be decrypted (`secret_unreadable`), the provider refuses it (`secret_refused`), or the provider is no longer available (`provider_gone`).
  - **What doesn't alert:** a provider outage, a check this server couldn't run, settings that couldn't be read, keys changed while a check was running, and the operator's own keys. A wrong reCAPTCHA secret key doesn't either: Google answers it like a bad token, so visitors get the form back and nothing is held.
  - **Once per site since the settings were last saved with a change,** not per form or entry, and again once retention deletes the event. Settings repaired without a save (the old `SECRET_KEY_BASE` put back, or `mix kiln.vault.reencrypt`) that later break again don't alert a second time.
  - If the settings are saved again within the same 15 minutes and still can't be used, the window's summary email says so; the security log has each event with its reason.
  - The event holds the reason and the id and slug of the form it was noticed on, never a key, the provider's answer or anything from the submission.
  - On by default; turn it off under **Security alerts** → **Human verification can't be used**. See [Get your forms working again after the alert](../human-verification.md#get-your-forms-working-again-after-the-alert) and the [upgrade note](#form-check-unusable-alert-upgrade).

<a id="api-key-form-proxy-warning"></a>

- **The API key form warns when Kiln may not see the caller's real address (#3942).** Behind a proxy with neither `TRUSTED_PROXIES` nor `CLIENT_IP_HEADER` in effect, Kiln checks a key's networks against the proxy's address. The key is then refused everywhere, or accepted from anywhere if its networks include the proxy.
  - **When it shows.** While **Allowed networks** has an entry and your own connection arrived with a forwarding header Kiln doesn't trust. You can still create the key.
  - **What it can't notice.** A proxy that sends only the `Forwarded` header, a `TRUSTED_PROXIES` value that isn't a valid list, or API calls that take another path than your browser.
  - **Now documented.** A rotated-away key sent for rotation again revokes its whole chain and alerts the platform admins from any address, also outside the key's networks. A key refused outside its networks is recorded in the security log and raises no alert. Neither is a change.

## Changed

<a id="toolchain-otp-29-2"></a>

- **The release image runs OTP 29.2.1 and Elixir 1.20.5**, up from 29.1.1 and
  1.20.4, and CI tests on the same pair. Both carry upstream security fixes;
  see the [OTP 29.2 notes](https://github.com/erlang/otp/releases/tag/OTP-29.2)
  and the [Elixir 1.20.5 changelog](https://github.com/elixir-lang/elixir/blob/v1.20.5/CHANGELOG.md).
  The builder and runner bases move to Debian's trixie-20261218.

  OTP 29.2 can also derive an ML-DSA public key from its 32-byte seed, which
  29.1.1 could not. Post-quantum signing keys
  ([#3828](https://github.com/The-Verscienta/kiln_cms/issues/3828)) need that;
  nothing in Kiln signs with one yet.

  `:httpc` still caps response headers at 10240 bytes in 29.2.1, so the
  build-time patch for GitHub's release downloads stays.

<a id="block-events-recorded-on-save"></a>

- **Saving a document now writes the block event log.** The log (`document_events`, `KilnCMS.History`) was there, but nothing wrote to it, so `History.replay/3` answered an empty document. Every write that changes the live blocks of a document now appends what changed, in the same transaction, for every content type (pages, posts, generated types, and entries of the types defined in the console): the editor's save and autosave, the APIs, MCP, a publish of pending changes, a version restore, an unpublish that folds a working copy, a scheduled transition, a resolved embed.
  - **What is written.** One event per top-level block added, removed, updated or moved, or one snapshot of the whole list: when the document is created, when no block id survives the write (a `body_markdown` write, a client that sends no ids), and on every 50th event. A save that leaves the blocks as they were writes nothing. A document that predates this release gets a snapshot of its stored blocks at its first changed save.
  - **Who reads it.** The site's admins only, where an editor could read it before. An event holds block content, drafts included, and the log is not divided by content type as an editor's access can be. The content editor reads it for the document it has open, to list that document's saves for someone who can read its version history ([the Changes list](#editor-changes-list)).
  - **Attribution and erasure.** An event names the user who saved (the key's owner, for an API key), or nobody for a save no user made. Erasing an account still clears it from its events. Purging a document deletes its events; trashing keeps them.
  - **How a document is named.** By `document_type` and id: a page, a post or a generated type under its own type (`:page`, `:product`), and every entry under `:entry`, whichever type it belongs to. An event that names anything else is refused. `mix kiln.promote_data` moves a type's events from `:entry` to the generated type along with its entries.
  - **Not recorded:** the working copy of a published document until it is published, and a generated type whose domain is not listed in `:content_domains`, which saves as before and logs nothing.
  - **For operators.** `document_events` grows with every save that changes blocks, so a daily job (`10 4 * * *`, `KILN_DOCUMENT_EVENT_PRUNE_CRON`) prunes it: for each document it deletes the events below the newest snapshot older than 90 days, and keeps that snapshot and everything after it. The current state always replays, and history back to that snapshot; going back further returns an empty document. A document nobody has saved since keeps its last log whatever its age. Set `KILN_DOCUMENT_EVENT_RETENTION_DAYS` to change the 90 days (`0` keeps everything), or the cron to `false` to turn the job off. A scrubbed staging clone keeps the table, as it keeps the content it mirrors. If the log cannot be written the save fails. One expand-only migration, `document_event_snapshot_index`, adds an index for the prune, built `CONCURRENTLY`.

<a id="crawler-resolver-health"></a>

- **Crawler verification: an answered PTR query means the resolver works (#2840).** The 404 guard needs to know whether a DNS silence is one address's doing or this node's own resolver failing. A lookup whose PTR query was answered but whose forward query was not used to count as "no answer", though the resolver had just answered. It now counts as an answer, for the health check, for its canary and for the "20 DNS lookups in a row" warning. A PTR query that errors, or a lookup killed at its 3-second deadline, is still no answer.
  - **With `KILN_SCANNER_BLOCKING` on, this counts more claims during a partial DNS failure.** A lookup's own PTR answer vouches for the resolver when its IPv6 `/64` is marked. So a forward query that fails for a name outside the engine's documented crawl hosts, or that a slow PTR answer cut short, marks the `/64` even if the canary had found the resolver failing. A slow resolver can cause this for genuine crawlers too.
  - **The log warning can stay silent** on a node whose reverse queries work and whose forward queries fail. Watch `kiln_cms_crawler_verification_lookup_count{result=~"timeout|error"}` instead.
  - [ADR 0054](../decisions/0054-in-crawler-verification-a-silence-the-claimant-controls-counts-against-it-and-one-the-vendor-controls-does-not.md) and [ADR 0086](../decisions/0086-an-ipv6-64-that-produced-claimant-controlled-negative-evidence-loses-the-404-exemption-for-unproven-claims.md) record the rule and its costs.

<a id="scrub-staff-text"></a>

- **The staging scrub removes staff free text (#2976).** A scrubbed clone used to keep comment bodies, task notes and who granted a content consent, so a name or address typed there reached staging even though the author's account was anonymized. Each comment body and task note now reads `[removed by the staging scrub]`, and a consent's `grantor` and `note` are cleared. Threads, replies, resolved state, task status and due dates stay, and so do a consent's kind, date and `reference`, so content cleared on production still passes the publish gate on the clone. The staff note on every paid membership is cleared too, and a scrub that stopped part-way still queues staging's signing key when it's run again. The summary has three new counts: `comment_bodies_redacted`, `task_notes_redacted` and `content_consents_cleared`. [What the scrub keeps](../staging-environments.md#what-the-scrub-keeps) lists the staff text that is still kept. A clone scrubbed by an earlier version keeps its text until it is scrubbed again.

<a id="semantic-neighbors-rename"></a>

- **`KilnCMS.Search.semantic_neighbours/3` is now `semantic_neighbors/3` (#2840).** The old name still works and warns at compile time. An overlay or plugin that calls it should switch.

<a id="legacy-notification-mail-args-removed"></a>

- **Workflow and task mail jobs in the pre-1.11 shape are no longer read (#3888).** Since 1.11 (#3019) these jobs carry ids, and the worker reads the recipient, title and names when it sends. Until now the workers still read the older shape, which carried the address, title, actor name and excerpt or note. This finishes what #3445 did for form mail and automation in 1.16.0.
  - **The job.** It is canceled with the reason "queued by a release before 1.11", and those keys are dropped from its row. They stay registered in `KilnCMS.Jobs.PrivateArgs`, so the daily scrub and the Sentry filter still cover rows that hold them.
  - **Where it is listed.** Marked jobs appear on `/editor/site-mail` as well as `/editor/mail`, badged "not sent". Form mail jobs already canceled by 1.16.0 to 1.18.1 have no marker, so they stay on `/editor/mail` only.
  - Upgrade path: [upgrade note](#legacy-notification-mail-args-removed-upgrade).

<a id="openapi-custom-where-spelling"></a>

- **The OpenAPI document says how to spell `custom_where` in a query string (#4012).** OpenAPI has no way to express an array of objects there, so a generated client has to build this parameter itself; its description now gives the spelling and an example. An `in` list may also be numbered: `custom_where[0][int][in][0]=10&custom_where[0][int][in][1]=20` used to be a 400 and now means the same as `[in][]=10&[in][]=20`. Use one of the two in a list, not both. See [Typed conditions](../json-api.md#typed-conditions-custom_where).

<a id="search-name-fields-in-one-pass"></a>

- **Search reads a record's flagged name fields in one pass (#3760).** The alias and compound legs of search used to read a record's `custom_fields` again for each field flagged as a name. They now test every flagged field in one pass. On 2,060 synthetic records with three flagged fields and about 47 KB of custom fields each, alias reads went from 33–77 ms to 28–59 ms. With very small custom fields the same reads take 1–3 ms longer. A search over several content types also splits the query into the term gate's words when the first type needs them and reuses them for the rest. Results and ranking are unchanged. No migration, no setting, nothing to index again.

<a id="block-field-locks"></a>

- **In the content editor, every text and number field of a block is reserved for the person typing in it (#4025).** Only a block's first text field was, so two people could type in the same citation, caption or FAQ answer without being told.
  - **What you see.** While someone is in a field, it is read-only for others, with a ring and that person's name. Click it to take it over. Each field is held by itself, so two people can work in one block.
  - **Which fields.** The text and number fields of every block type, each row of an FAQ, how-to, accordion or gallery, and the rows a plugin block declares with `item_keys:`. Not a block's choices and checkboxes, and not the fields of a block inside a column.
  - **Markdown view.** It doesn't open while a colleague is in any of these fields. Before, only a block's first field or its rich text kept it closed.
  - **Preview.** These fields now send what you type after a pause of 0.3 seconds, like the title, so an open preview follows a moment later.
  - See [When you take over a field](../working-copy.md#when-you-take-over-a-field).

<a id="sftp-unlistable-parent-refused"></a>

- **An SFTP backup destination no longer creates a folder it can't check for (#3766).** A folder made on a Mac or by some NAS software can hold the same accented name in other bytes. Kiln looks for it among the parent's entries before creating one. When the account couldn't list the parent, Kiln took that as "not there" and created a second folder that looked the same, and backups went into it.
  - **Now it refuses.** A Test, a backup, a listing and a delete all fail with "the server has no folder … spelled as Kiln stores it, and the account can't list the folder it belongs in, …". Let the account list the parent folder, or create the folder yourself if there is none.
  - **What changes for you.** Nothing for a folder the server has as stored, or for a path of plain ASCII letters. A destination whose accented folder has been deleted under such a parent used to have it made again; it now fails, and retention there stops instead of finding nothing to do. See [What a path may hold](../backups.md#what-an-sftp-path-may-hold).

<a id="scoping-strict-org"></a>

- **For plugin authors: `KilnCMS.Accounts.Scoping` raises when it is given something that names no site (#3174).** `effective_tier/2`, `field_grant/3`, `audiences/2` and the rest take a site id, an `%Organization{}`, a query, changeset or action input, or a map with a `tenant`. Anything else, such as a user or a content record, used to be judged on the default site and could give a wrong answer for a member of another site. It now raises `ArgumentError`. `nil`, and a query, changeset, action input or map with no tenant, still mean the default site. If your plugin passes a record, pass its `org_id` instead.

<a id="content-export-type-all"></a>

- **`type` is `"all"` in the content export's log line and telemetry when no type was chosen (#3816).** `[:kiln_cms, :content_export, :stop]` and `:exception` carried `nil` or `""` there. The security log already said `all`.

<a id="plugin-check-shared-origin"></a>

- **A platform administrator's token or read-write key can start a plugin health check while the console shares an origin with sites (#3863).** The call was refused with a `403` until `KILN_CONSOLE_HOST` was set. It takes a bearer credential only, never the browser session a script on a site could use, and it lets the caller choose nothing about the request. ADR 0093 records the exception. **Check plugins now** in the console stays off there.

<a id="plugin-location-untold-edit"></a>

- **An edit after which a backup plugin can't tell where its destination writes is refused (#3864).** Blanking a setting the plugin needed used to turn off the rule that a destination can't be moved. A destination whose saved settings already don't tell can still be edited.

<a id="api-write-conflict"></a>

- **A JSON:API or GraphQL write that loses a race to another write answers a conflict instead of not-found (#4030).** The server reads a record and then writes it. When someone saved, published, unpublished or archived it in between, nothing was written, but the client got a `404` `not_found` for a record that was still there. JSON:API now answers `409` with code `conflict`, and GraphQL an error with that code. `meta` (or `vars`) holds the record's current `etag`, `lock_version`, `state` and `current_state`.
  - It covers updates and the submit, return, publish and unpublish calls of every content type. A publish that meets a mere save still succeeds.
  - A record that was trashed or deleted meanwhile, or that the caller can no longer read, is still not-found. A failed `If-Match` or `expectedLockVersion` is still `precondition_failed`.
  - GraphQL's `add*References`, `remove*References` and `move*Reference` answered `invalid_state_transition` in this case. They now answer `conflict` or `not_found` too.
  - An overlay's own API-routed action keeps answering not-found unless it declares `KilnCMS.CMS.Changes.ReportWriteConflict` ([overlay contract](../overlay-contract.md)).

<a id="restore-leaves-out"></a>

- **Restoring a version brings back everything it can and lists what it left out (#3995).** One value a field could no longer hold used to refuse the whole restore. The value is now converted where changing the field's type would convert it, and left out otherwise; the rest is restored. The preview lists what can't come back and why, under *These values can't be brought back*, and the message after the restore names the fields. This covers options since removed, media, documents and people that no longer exist, unique values another record has taken, and a category or featured image that is gone. In a list or a group only the part that doesn't fit is missing. A required field can be blank after a restore; the next save asks for it. **Publish changes** still refuses such a value. `POST /api/content/:type/:id/revisions/:version_id/restore` answers with `left_out`, one entry per field with `field`, `reason` and `message`, and `[]` when everything came back. A release rollback lands the same way and logs the fields it left out.

<a id="entry-type-held-by-the-tree"></a>

- **An entry's type is held by its place in the content tree (#4028).** Sending another `type_definition_id` for an entry of an admin-defined type used to leave it under a parent of the old type, and its children under it. It is now refused, with an error on `type_definition_id` (a `400` over JSON:API), while the entry has a parent or documents beneath it. Documents in the trash count: an admin restores and moves them, or deletes them permanently. A move made at the same moment as a change of type is refused too. **If a script changes the type of nested entries, move them to the top level in the editor first.** Pairs of two types from before this release stay as they are, can be edited, and can be moved to the top level. No migration. See [Change the type of an entry](../extending-content.md#change-the-type-of-an-entry).

<a id="s3-retention-versions"></a>

- **Retention on an S3 destination removes the versions of what it prunes (#3918).** In a bucket with versioning on, a delete only adds a delete marker: the file leaves the listing and every version stays and is billed. For each file of a backup retention chose, Kiln now lists the versions of that exact key, deletes the older versions and delete markers by version id, and the current version last. It never deletes by prefix.
  - **The key needs two more permissions for this:** `s3:ListBucketVersions` on the bucket and `s3:DeleteObjectVersion` on the objects. Grant both or neither ([upgrade note](#s3-retention-versions-upgrade)). With neither, Kiln deletes as before and the run's log says the bucket still holds versions. On a bucket without Object Lock, a key with `s3:DeleteObjectVersion` can delete every version, so read the guide's warning before you grant it.
  - **A backup the store won't delete is kept, and that is not a failure.** A locked version, or a key that may not delete: no delete marker is added, the backup is not recorded as pruned, and the pass goes on and tries again after the next backup. The run's log names the backups and the reason, and `kiln_cms_backups_retention_store_kept_count` counts them. Kiln never sends a governance-bypass header.
  - **Not gone back for:** versions an earlier release left behind a delete marker, and the versions each Test leaves under `.kiln-test/`. The guide has the lifecycle rule for both.
  - **New in the guide:** [A ransomware-resistant setup](../backups.md#a-ransomware-resistant-setup): a key that can't delete, versioning and Object Lock, separate credentials, a copy the server can't reach, and what you give up. **It has not been tested on real buckets yet** (#3089): it follows AWS's documentation and runs in Kiln's tests against a simulated store. Try it on a scratch bucket before you rely on it.
  - A backup only partly removed is counted apart in the log ("2 backup(s) in full, 1 in part"). No migration, no new environment variable. A plugin's destination is unaffected.

<a id="person-filter-picker"></a>

- **In the content list, a condition on a person field is chosen from a searchable list of the site's people instead of typed as an id, and its chip shows the person's name (#3937).** Under **More filters** → **Field conditions**, a **User** field with **Is** (or **Has** / **Doesn't have** when it holds several people) gets a search box as its **Value**. Click it to see the site's people, type part of a name, and pick one with the mouse or with Down, Up and Enter. **Number of items** and **Empty or not** keep their own controls, and reference and media fields still take an id (a UUID).
  - **What the list shows.** A person's name, or their email address when they have no name, as in the content editor's person field. A person with a name is found by email only when you type their whole address. People who share a name get the first characters of their account id after it, such as `Alex Kim (a3f9)`. The list shows 20 people and counts the rest.
  - **Who can be picked.** Everyone with a role on the site, read again each time the list loads. An id sent through the form that is not one of them is refused with *That field filter is not valid here.*
  - **Links and saved views are unchanged.** They still accept any id, so a view saved before this release keeps filtering. An id that is not one of the site's people (someone who left, an account on another site, an id that never existed) shows as `Unknown person` in the chip, in the same words for each.
  - No migration and no new setting. Rolling back is safe. See [Filter and sort the content list by custom fields](../extending-content.md#filter-and-sort-the-content-list-by-custom-fields).

<a id="security-log-value-labels"></a>

- **The security log shows more stored values as words, and every metadata key has a label (#3943).** An admin allowlist event's `state`, a refused API key's `surface`, and who two-step sign-in is required for now read as words instead of stored values. `requeued`, `expired`, `entry_id` and `file_id` have labels of their own.
  - **Two-step sign-in.** A requirement changed from the server console reads "the server operator" in the log (it was "server console"). The two-step sign-in page takes its wording from the log, so the two can't drift. On that page, a previous choice this release doesn't know is shown as stored instead of being left out.
  - **The CSV is unchanged:** it carries values as stored. See [The security log](../security-events.md).

<a id="admin-allowlist-confirmation"></a>

- **Confirming a new admin allowlist checks more, and a refused collaboration connection reloads the page (#3941).**
  - **Your live connection is checked too.** On a network with IPv4 and IPv6, a new list can admit the page and lock out its live connection. The page already disabled its button for that; now the server checks both addresses when you confirm, and a refusal names the one the list leaves out.
  - **The current list must be the one the new list was compared with.** Otherwise you are asked to save again.
  - **Saving says what became of a list that was waiting:** replaced, or dropped and not applied.
  - **A list nobody confirms in 10 minutes is recorded** as "new list lapsed unconfirmed" in the security log, once, within about 5 minutes.
  - **Entries count together.** Replacing a range with parts that cover the same addresses applies at once.
  - **Collaborative editing.** When the allowlist refuses the connection, the page reloads instead of letting you edit on alone. Unsaved text gets up to 10 seconds to be saved first; if someone else saved meanwhile, the page stays until you have dealt with the conflict banner. If the page loads but the connection is refused again, the tab says that editing together isn't available from this network and stops reloading.
  - **Where the live connection can't see your address** (a missing platform header, for example), editing together now works on the address the page was loaded from, for 5 minutes at a time, as other console pages do. It was refused before.
  - See [Admin allowlist](../admin-allowlist.md) and the amendment of 2026-12-26 in [ADR 0019](../decisions/0019-the-admin-allowlist-fails-closed-and-only-the-operator-lifts-it-from-outside.md). [What to do when you upgrade](#admin-allowlist-confirmation-upgrade).

<a id="security-releases-guide"></a>

- **The releasing guide describes how a security fix is built privately and released (#3920).** [Security releases](../releasing.md#security-releases) takes a maintainer from the draft advisory to the published notice.
  - **Before the window.** The fix is built and reviewed in the advisory's private fork. No CI runs there, so the guide lists the checks to run by hand. The release, the backports and the advisory's public text are prepared before anything is pushed.
  - **The window.** One order for the pull request, tags, images, advisory and GitHub releases, with what to do when a check is red.
  - **If it gets out early.** What to save, publish and ship first.
  - **Policy.** The security policy and the contributing guide say that a security fix lands on `main` together with its release, and that a fix is offered in the private advisory, not in a pull request.

## Fixed

<a id="search-embed-slots"></a>

- **Overlapping searches no longer lose their semantic results on an install that embeds one query at a time (#4102).** `batch_size` was both the embedding serving's compiled shape and the limit on query embeddings in flight. With `batch_size: 1`, the documented choice for interactive search, one search at a time could embed its query. Any search that overlapped it skipped the `semantic`, `block` and `tag` legs at once and answered `partial: true`, however fast the serving was. A site that sends a query together with its synonyms hit this on almost every such search. The limit is now its own setting, `embed_slots` (`config :kiln_cms, KilnCMS.Search`), which defaults to `batch_size` and at least 4. Installs with a `batch_size` of 4 or more, the default 8 included, see no change.

<a id="timed-out-statement-not-resent"></a>

- **A count of what a field type change would lose stops at its 10-minute limit (#3881).** The connection pool ends a statement that runs out of time by closing its connection. Now and then the caller saw only the closed connection, took it for a lost one, and sent the statement again: up to three more times, each with the full 10 minutes. Every statement under `KilnCMS.Repo.with_timeout/2` is now sent once. The reason shown was right before and hasn't changed. In return, these statements fail, instead of moving to another connection, when the database had already closed the one they were given.

<a id="crawler-claim-release"></a>

- **A failing rate limiter no longer leaves a crawler's address pending (#2840).** When the limiter failed while a lookup's caps were charged, the address stayed marked as being looked up for about 4 seconds, with no lookup running. The mark is now released at once.

<a id="newsletter-subscriber-buttons"></a>

- **The newsletter page's subscriber buttons follow the policies (#2993).** *Remove* and *Confirm* on `/editor/newsletter` were shown on every row, whoever was looking. The actions have always refused anyone below admin, so nothing could be changed, but someone who lost the admin role with the list still open was offered buttons that would fail. The page now asks `can_destroy_subscriber?` and `can_confirm_subscriber?` each time it loads the list, once for the list rather than once per row.

<a id="erasure-fails-closed"></a>

- **An erasure that can't end paid memberships fails (#3991).** Erasing an account cancels its paid memberships and removes the payment provider's identifiers from them. If that cancellation was refused, the result was dropped and the erasure reported success, with the membership as it was. Now a refused or failed read or cancellation, on any site, rolls the whole erasure back and returns an error, so it can be run again. The log names the site, never a provider id. Revoking the account's sign-in tokens is checked the same way.
  - **Accounts erased earlier are repaired.** `KilnCMS.Accounts.ErasureBackfill` finds any membership of an erased account that isn't canceled, or still holds a provider customer id, a subscription id or an operator's note, cancels it in Kiln and clears all three. Its result has a new count, `billing_memberships`.
  - A membership that had already ended keeps its original `canceled_at` when the account is erased.
  - `Accounts.anonymize_user/2` returns `{:error, _}` where an Ash error in one of its steps used to raise.

<a id="erased-account-page"></a>

- **An erased account's page no longer offers changes that can only fail (#3023, #3034).** `/editor/accounts/:id` kept showing **Save access**, **Save audiences** and **Grant** for an erased account, and you learned they were refused only after clicking. The page now shows one note in place of those three panels: "This account was erased. It can't be given a platform role, a temporary role or audiences."
  - If the account is erased while you have its page open, the first change you try is refused, the page reloads to show the note, and the message says nothing was changed.
  - An erased account with no memberships is no longer described as using its platform role on the default site.
  - A person field that names someone who isn't on the site is now refused with "must be a person on this site (they may have been removed from it, or their account erased)", for single fields and lists. It names both possibilities and never says which one applies.
  - What the server refuses hasn't changed.

<a id="billing-sweep-unreadable-credentials"></a>

- **The billing sweep says when it can't read its credentials (#3992).** The hourly sweep that repairs memberships whose provider events were lost does nothing until billing is configured. It treated a credential it could not read the same way: after a `SECRET_KEY_BASE` change, or with a variable or file gone, every run checked nothing, succeeded and logged nothing. It now logs a warning that names the credential (API key, webhook signing secret, or both) and the reason, never the key.
  - **How often.** When the reason changes, then about once a day while it stays the same, on each node, and again after a restart.
  - **Still silent** when billing was never set up, was disconnected, or has one secret stored and the other never entered.
  - **A blank source has its own message.** A variable or file holding only whitespace reads "the configured source exists but is empty", also on the billing page, instead of "no key has been generated yet".
  - No migration and no new setting. What to do for each reason: [When the reconcile cannot read its credentials](../memberships.md#when-the-reconcile-cannot-read-its-credentials).

<a id="canceled-mail-job-stays-canceled"></a>

- **A canceled old mail job stays canceled (#3888).** A mail job in an old shape is canceled, and its private keys are dropped before Oban records the cancel. If the node was lost in between, the job ran again without its data and was completed, so the unsent mail left no trace. The cancel now also marks the row `"unsent": true`, and a run that finds the marker cancels again. This covers form notification and autoresponder jobs too.

<a id="held-uploads-survive-storage-outage"></a>

- **A held video or audio upload survives a storage outage (#3990).** With `KILN_AV_STRIP_MODE=deferred`, an upload is held privately until its metadata is stripped. If storage was away while the strip ran, the strip gave up within minutes, and the upload was deleted once it was 24 hours old.
  - **It is tried again.** The hourly media sweep (`KILN_MEDIA_DERIVE_SWEEP_CRON`) asks for the strip again while the upload's private store answers. This includes uploads already held when you upgrade.
  - **What still deletes one.** `KILN_MEDIA_QUARANTINE_MAX_AGE_HOURS` is now a minimum age. Past it, an upload is deleted only when storage confirms its file is gone, or when its strip failed 5 times while storage was answering (ffmpeg hit its time limit, or the job was killed). A full temp disk doesn't count. A strip that refuses a file still deletes it at once.
  - **What you see.** While uploads wait, the reaper logs "Keeping (n) quarantined upload(s) in …" with the reason on every run. [What each reason means](../media-pipeline.md#a-held-upload-whose-strip-ran-out-of-attempts).
  - **Some uploads now stay until you delete them.** If storage can't confirm that a file is gone, the item stays: for example with S3 credentials that lack `s3:ListBucket`, or on local storage when the private directory holds no older file.
  - **On local storage, keep the bare mount points empty.** With old files under an unmounted private volume's mount point, its uploads read as gone and are deleted from the library.
  - **With the sweep off,** no strip is tried again, and only uploads whose file is gone are deleted.
  - **API.** `POST …/uploads/complete` answers `503 storage_unavailable` instead of `422 not_uploaded` when the store's bucket is missing. The token isn't spent, so retry the same call.
  - **Staging.** A scrubbed clone drops its held uploads without touching their files.
  - **Rolling back.** Earlier releases delete every held upload past the maximum age. If uploads are waiting, set `KILN_MEDIA_QUARANTINE_REAPER_CRON=false` before you roll back.
  - No migration and no new setting.

<a id="input-hints-announced"></a>

- **Screen readers announce a field's help text (#3804).** The console's shared `<.input>` showed its `hint` under the field without linking the two, so a screen reader didn't read it with the field. The control now names the hint, any `aria-describedby` its caller passes, and its errors, in that order. Before, a caller's own `aria-describedby` was lost whenever the field had errors. The hint's id is the field's id plus `-hint`. An input without an id shows its hint but can't be linked to it.

<a id="checkbox-hints"></a>

- **Checkboxes show their help text (#4022).** `<.input type="checkbox">` ignored `hint`, so an editor never saw the description of a boolean block field, such as "Also ask for a name." on the newsletter sign-up block. It now shows under the checkbox and is linked to it. Overlays and plugins that describe a boolean block field will see that text appear.

<a id="editor-phone-width"></a>

- **The content editor no longer scrolls sideways on a phone (#3935).** Below the desktop breakpoint, the inspector's Preview, Settings and History tabs set a minimum width for the whole editor, so with a wider font the page was wider than a 375px screen. The columns now keep to the screen's width, the tabs wrap when they don't fit, and a long unbroken title wraps in the preview.

<a id="unmounted-public-volume"></a>

- **An unmounted public media volume no longer swallows uploads (#4020).** On local storage, if the public volume wasn't mounted when a held audio or video upload's metadata strip finished, the stripped copy went into the bare mount point and the private copy was deleted. Now, when the public directory is empty although other media items should have files there, the upload stays held, its private copy is kept, and the strip is tried again until the volume is back. These attempts don't count toward the limit after which an upload is removed. Making a restricted item public again is refused in the same situation. On every store, the private copy is now deleted only after the public one has been read back at its full size. A new installation's empty directory works as before. Not covered: a mount point that already holds another file, such as one uploaded during the outage.

<a id="direct-upload-copy-failure"></a>

- **A storage failure while a direct upload is copied is retryable (#4019).** `POST /api/media/uploads/complete` now answers `503 storage_unavailable` with `retry-after`, keeps the staged file, and leaves the token usable, so the same call can be repeated without uploading again. A server that runs out of temp disk during the copy answers `502 storage_failed` instead of `415 unsupported_media_type`.

<a id="trashed-media-remaining-writes"></a>

- **Nothing tags or edits a trashed media item any more (#3900).** 1.16.1 made a trashed media item refuse edits (#2891) but left three gaps.
  - **APIs.** A JSON:API `PATCH /api/json/media-items/:id` or GraphQL `updateMediaItem` that carried only tag arguments, and raced someone trashing the item, still changed its tags. It now answers not-found and writes nothing. A write that supplies a tag argument also moves the item's `updated_at`, which a tag-only write did not do before.
  - **Bulk tagging in the media library.** It tagged and untagged items someone had trashed since the page loaded. Those now keep the tags they had and are counted as failed (*Tagged 2; 1 couldn't be updated.*). The library then reloads without them, and the details panel closes if it showed one.
  - **Rotate and flip.** The edited file is stored before the item is written, so a refused edit left a file nothing used. It is now deleted. If the store refuses the delete, a warning in the log names the file.
  - **Overlays.** An update action of your own that manages a relationship from an argument needs `optimistic_lock` or `KilnCMS.CMS.Changes.TouchOnManagedArguments`, or an API write that changes only the relationship can still reach a trashed record. See [the overlay contract](../overlay-contract.md).

<a id="paginated-unnumbered-object-lists"></a>

- **A paginated JSON:API request with an unnumbered list of objects no longer answers 500 (#4011).** `page[limit]=1&custom_where[][name]=price&custom_where[][int][gt]=10` failed while its page links were built, and so did any other parameter spelled that way, even one Kiln doesn't read. It now answers 200, and the links carry the list numbered (`custom_where[0][name]=…`), or without its `[]` under `not` and a relationship in a filter. They mean the same as what was sent. See [Pagination](../json-api.md#pagination).

<a id="editor-lock-after-reconnect"></a>

- **In the content editor, the field you were typing in stays yours after a short connection drop (#3978).** When a connection dropped for a moment without the server noticing, the page came back on a new process while the old one still held the field's lock. Your own field was then read-only until you left it and came back later.
  - **After a drop.** The page takes its own lock back at once, in input fields and rich-text blocks, and the inspector stays on the panel you had open. If you left the field while the line was down, colleagues can use it as soon as you are back.
  - **Other people.** A colleague who had already asked to take the field over still gets it. Your own second tab still counts as another editor.
  - **Quick typing.** Typing within 0.3 seconds of clicking into a field skipped the lock, so two people could type in one field without being told. It no longer does.

<a id="editor-messages-off-banner"></a>

- **In the content editor, a message no longer covers the conflict banner's buttons (#3979).** While the *Someone else saved changes* banner or the strip about unsaved related records is showing, messages and connection notices appear at the bottom of the window. This also works on narrow screens and when editing in place.

<a id="field-settings-from-a-newer-release"></a>

- **A custom-field setting from a newer release no longer breaks its content type after a rollback (#3890).** If a newer release had stored a value this one doesn't know in one of six settings of a custom field, reading any field of that type failed after a rollback, so its documents could not be created or saved. Such a value now loads and acts as a fallback:
  - **Width:** the full row. **Localization:** a separate value per translation. **Default source** and **Schema.org property:** none.
  - **Text format:** sanitized when saved, and shown as text with its tags.
  - **Delete rule:** a linked record can't be deleted for good.
  - The Fields page marks the field "newer setting" and shows the stored text. Editing something else keeps the stored value, and so does a field sync file that doesn't mention it, so rolling forward restores the behavior. Writes that name an unknown value are still refused.
  - JSON:API and MCP return the stored text, which can be outside the documented list.
  - This helps rollbacks to this release or later; earlier releases still fail on such a value. See [New values in an atom column](../releasing.md#new-values-in-an-atom-column).

<a id="field-rename-carries-its-references"></a>

- **Renaming a custom field carries the references it used to leave behind (#3902).** Since 1.16.1 (#3374) a rename moved grants, saved views with a type, and list columns.
  - **Patterns of a dynamic type.** `[field:<name>]` tokens in the slug, path alias, SEO title and SEO description patterns, and `{{ field.<name> }}` in the title template, now follow. They used to expand to nothing. If the longer name makes a pattern too long, the rename is refused and the error says which pattern. A compiled type's patterns are code: change its `use` line yourself.
  - **Saved views without a type**, saved where the content list has only one type, now follow, unless another field of the site has the old name.
  - **Archived types.** Renaming a field of an archived type moves its references too, so they are right when the type is restored.
  - **Team page.** Saving a role or member whose field grants changed since you clicked **Edit** is refused, and the form closes with a message. In code, `Accounts.update_role/3` and `Accounts.update_org_membership/3` return `Ash.Error.Changes.StaleRecord` in that case.
  - **Clearer message.** When what names the field can't be updated, the Fields page says that, instead of blaming the stored values. `KilnCMS.CMS.Errors.FieldValuesNotSynced` has a new `subject`, `:values` or `:references`.
  - **Other fields that name the renamed one**, and content type forms opened before the rename, are covered by [the #4027 entry](#field-rename-carries-other-fields).
  - No migration. References left behind by an earlier rename are not repaired: edit the pattern or save the view again. See [Patterns follow a rename](../extending-content.md#patterns-follow-a-rename).

<a id="entry-parent-of-its-own-type"></a>

- **An entry's parent has to be of its own type (#3891).** Entries of every admin-defined type share one table, so code that calls `move_entry` could place a recipe under an article. The parent is now looked up among entries of the same type, and any other is refused with "is not a <type> in this site". The console only ever offered the same type. Entries already under another type stay where they are and can be edited, but nothing can be placed beneath them until they are moved to a parent of their own type or to the top level. Restoring a document from the trash still doesn't check the depth limit again; [trash.md](../trash.md) says why.

<a id="resend-keeps-pruned-marks"></a>

- **A backup re-send no longer drops the record that retention deleted a file (#3448).** A re-send of a partly off-site backup wrote back the per-file outcomes it had read when it started. If retention deleted one of that backup's files meanwhile, the re-send erased its "pruned" mark, and History showed a copy that was gone. The re-send now merges its outcomes into the current record. A "pruned" mark gives way only to a copy whose upload began after the mark.
  - The time recorded with a file's off-site copy is now when that file's upload began, not when all the files were done.
  - Marks lost before this upgrade are not restored.
  - No migration and no new setting. During a rolling deploy, a re-send on a node that still runs the old release can still drop a mark.

<a id="crawler-lookup-deadline"></a>

- **Crawler verification: a lookup that runs out of time always ends the same way (#4013).** When the forward query used up a lookup's 3 seconds, the resolver's own timeout and the lookup's deadline fell about a millisecond apart, and which came first decided whether the lookup counted as proof that this node's resolver works. The resolver's time now ends 100 ms before the deadline. If the reverse (PTR) query was answered, the lookup counts as answered; if the PTR query itself ran out, it does not. A node whose PTR queries work and whose forward queries all fail therefore doesn't log the "20 DNS lookups in a row" warning; the `lookup` telemetry event still shows it. Also, when the rate limiter fails while a lookup is being charged, the node now logs one warning. Before, claims went unchecked with nothing in the log. [ADR 0054](../decisions/0054-in-crawler-verification-a-silence-the-claimant-controls-counts-against-it-and-one-the-vendor-controls-does-not.md) has the reasoning.

<a id="sweep-follow-up-purge"></a>

- **A re-fire sweep that outlasts its 6-hour wait gets a second CDN purge (#3933).** After `mix kiln.refire_all --notify`, each site's CDN is purged once its re-renders have finished, or after 6 hours at the latest. On a sweep longer than that, documents rendered after the purge kept their old cached copy until it expired (300 seconds for a fired artifact) or the site next published.
  - **Now** the site is purged at 6 hours as before, and once more when the remaining re-renders finish. That second wait is also 6 hours at most; at its end the site is purged a last time and the log says `and no more`. A sweep sends a site at most two purges. `purge_wait_seconds` sets the length of both waits.
  - **An alert on the log text:** the warning at the first deadline now ends "purging its CDN now, and once more when they finish". `still has fires queued` matches both.
  - **The guide was wrong about documents already waiting to be rendered.** It said they could land after the purge. The sweep queues its own render for every published document, so the purge waits for those too ([Releasing](../releasing.md)).
  - **For contributors:** `mix kiln.migrations.check` now refuses a non-concurrent index on `published_artifacts`, which has a row per published document and surface.

<a id="type-restore-still-trashed"></a>

- **Restoring a content type that is not in the trash is refused instead of reported as restored (#3901).** `KilnCMS.CMS.TypeDefinition`'s `:restore` took any row, so a second restore of a type someone had already restored "succeeded" on a live type. It now takes only an archived row, as content's and media's restores do, and answers `Ash.Error.Changes.StaleRecord` otherwise. ADR 0052 is corrected too: a content write that loses the race to someone's trash answers not-found over JSON:API and GraphQL, not a `409`. The answer itself did not change. [Trashed before it was processed](../media-pipeline.md#trashed-before-it-was-processed) explains that a media file trashed before its background job ran is finished by the hourly sweep after a restore.

<a id="slack-endpoint-rotation-refused"></a>

- **A Slack-format endpoint's signing secret can't be rotated from code (#3807).** The page already hid **Rotate secret** for it, but `KilnCMS.CMS.rotate_webhook_secret/2` replaced a secret nobody checks. It now returns an error: "Slack endpoints have no signing secret to rotate: regenerate the URL in Slack, then set it on this endpoint". Also documented: a build compiled with `config :kiln_cms, :strict_tenancy, false` is supported for one organization only, because a read without a tenant crosses sites there. Published releases are strict and not affected. See [Fail-open builds are single-site only](../multi-tenancy.md#fail-open-builds-are-single-site-only).

<a id="webhook-buttons-name-their-delivery"></a>

- **Webhook buttons say what they act on (#3788).** Each **Redeliver** button in **Recent deliveries** now names the event, the endpoint and the time to the second for a screen reader. Two endpoints on one host with short paths mask to the same URL; those rows, their buttons and their deliveries now also show the start of the endpoint's id, such as **ID 3f2a1b9c**. URLs stay masked as before. See [See or change an endpoint URL](../webhooks.md#see-or-change-an-endpoint-url).

<a id="console-errors-name-the-field"></a>

- **Console error messages use the page's own field labels, translated (#3865).** A refused value on Accounts, Site SSO, Outgoing mail, Object storage, Branding, the form pages and the other settings pages used to be named in English from the attribute ("Granted role expires at: …"). It now shows the label the page shows, in the admin's language. A missing field reads "Port: is required." instead of "attribute port is required", and a refused action argument no longer repeats the value that was typed. French messages have a space before the colon.

<a id="field-rename-carries-other-fields"></a>

- **Renaming a custom field now also updates the other fields that name it (#4027).** This works for dynamic and compiled types, in the same transaction as the rename.
  - **What follows:** the formulas of the same type's computed fields, the defaults of the same type's fields that copy the renamed one, and the conditions on it in the selection of any reference field on the site. Before, the formula read the field as empty, the default copied nothing and the condition stopped narrowing. A field that copied the renamed one also couldn't be saved until its default was corrected.
  - **A formula that gets too long refuses the rename.** The limit is 2,000 characters. The error on the name says which field's formula it is, and nothing is changed.
  - **A form opened before the rename.** Saving it is refused if you edited a pattern, formula, copied default or selection that already named the field, or renamed the same field again. The form closes and the page asks you to open it again. The same happens if another admin changed that setting meanwhile; before, your save overwrote theirs. Edits of other settings, such as the label, still save.
  - **Not caught:** an old form in which you name the old field for the first time. It can save, and the old name then reads as empty.
  - **In code,** `CMS.update_type_definition/3` and `CMS.update_field_definition/3` now return `Ash.Error.Changes.StaleRecord` when the struct you pass is out of date in a setting the call changes. For a content type these are `slug_pattern`, `alias_pattern`, `title_template`, `seo_title_pattern` and `seo_description_pattern`. For a field they are `name`, `compute`, `default_field` and `selection`. Scripts that make several such updates should pass on the struct each call returns, or read the record again.
  - **Not updated:** the names in the site's safety fields. Tick the field again under **Content model → Safety fields**. A public field's copied default doesn't follow onto a private field.
  - No migration. References broken by a rename in an earlier release are not repaired: correct them by hand. See [Patterns follow a rename](../extending-content.md#patterns-follow-a-rename).

<a id="media-storage-markers"></a>

- **Kiln knows its own media volume and private bucket (#4024, #4021).** With local storage, a file uploaded while the media volume wasn't mounted went into the bare mount point and disappeared once the volume was back. With S3, a private bucket setting that named another existing bucket made held audio and video uploads read as gone, and they were deleted from the media library after 24 hours.
  - **Volumes.** The hourly media sweep puts a small `.kiln-volume` file in each media directory that is on a mounted volume. While that volume is away, uploads are refused, held uploads stay held, and an item can't be moved between public and restricted. Everything goes on by itself once it is mounted. A directory that isn't on a volume of its own is never marked, and refuses uploads only if a volume was marked there before.
  - **Buckets.** Kiln leaves a `kiln-store-marker` object in the private bucket. A held upload counts as gone only if that marker is there and is older than the upload.
  - **Files gone for good?** Run `bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:public)'`, and the same with `:private`.
  - **Held uploads that keep failing** are tried again less and less often, down to about once a week instead of once a day (#4021).
  - **Held uploads whose file is gone, in a directory that isn't a volume,** are now kept until you delete them, with a log line that says so.
  - One migration adds the table `storage_markers`. No new setting. Rolling back is safe: the older release ignores the table and the marker files.
  - Guide: [Volume markers](../media-pipeline.md#volume-markers).

<a id="embed-tab-inactive-form"></a>

- **The Embed tab says what an inactive form's embed really shows (#3984).** It always said the embed shows "Form not found", even for a form with a **Message while closed**, whose embed shows that message. It now says which of the two visitors get.

<a id="indexnow-dropped-batch"></a>

- **The IndexNow page says when a refused batch was dropped (#3986).** When the search engine refuses a batch for good (HTTP 400 or 422, for example), Kiln drops its URLs, because sending them again can't succeed. The page showed only the error. It now also says how many URLs were dropped, that they won't be sent again, and that a page is queued again when it next changes. What is sent and dropped is unchanged.

<a id="reload-latest-clears-message"></a>

- **In the content editor, Reload latest also takes away the message that came with the conflict (#4025).** *This content changed elsewhere* stayed after the reload and moved back to the top right once the banner was gone, although there was nothing left to reload.

<a id="erasure-names-the-failed-step"></a>

- **A failed account erasure names the step, quotes no data, and always returns an error (#4018).** When erasing an account failed on a database error, the Accounts page and several log lines could show the database's own message, which quotes the failing row: an email address, or a payment provider's id. Both now show the step that failed and the kind of error, and nothing from the row. The log line starts `account erasure failed at step`. The erasure backfill's messages end with the kind of error in the same way.
  - **Every failed step comes back as an error.** Some failures used to leave `Accounts.anonymize_user/2` as an exception. It now returns `{:error, _}` holding `KilnCMS.Accounts.Errors.ErasureFailed`, with the `step` and the `error` as text, and the erasure is rolled back. Code that matched the specific Ash error from a failed step should match this instead. Refusals, such as the last admin's, keep their own errors.
  - **Rejecting a registration.** When the site erases rejected applicants and the erasure fails, the page says the account couldn't be erased and the registration is still waiting. In a bulk run that row is counted as one that couldn't be erased, and the run goes on.
  - The steps are listed in [When an erasure fails](../data-flows.md#when-an-erasure-fails).

<a id="drag-survives-page-updates"></a>

- **Dragging a block, menu item or list row no longer fails when the page updates mid-drag (#4036).** Pressing a drag handle takes the focus out of the field you were typing in, and the server answers that with a page update. If the update arrived before the pointer moved, the browser never started the drag. If one arrived later, such as an autosave, the item jumped back, and letting go without moving again kept the old order.
  - This affected the drag-and-drop lists across the console: blocks, nested blocks in columns, galleries, custom field rows, menus, form fields and the calendar.
  - An item being dragged now stays where you have it, and the rest of the update still applies. The up and down buttons were never affected.

<a id="nightly-delete-races"></a>

- **The nightly trash purge and untitled-draft sweep leave alone a record that changed while they ran (#3132).** Both jobs read a record, then delete it a moment later, and the second step didn't check that the record still qualified. A record restored and trashed again in between was deleted for good, although its 30 days had just started over. An empty "Untitled" draft that someone edited or published in between went to the trash. Each job now runs its own action, `:purge_expired` and `:sweep_untitled`, which writes only while the record still meets the job's condition; otherwise the job ends as canceled. "Empty trash", *Delete permanently* and *Move to trash* work as before. During a rolling deploy, nodes on the older release keep the old behavior until they are replaced.
  - **Version history.** A draft the sweep trashes is now recorded as `sweep_untitled` instead of `destroy`, in the revisions API's `action` and the MCP version tools' `version_action_name`. The action type is still `destroy`; filter on that to get both.
  - **Overlays.** Content types get both actions from the macro, and `mix kiln.gen.content` writes their interfaces for new types. Existing types need no change, unless one already defines an action named `:purge_expired` or `:sweep_untitled`: rename yours.

<a id="invitation-custom-role-not-applied"></a>

- **An accepted invitation says when its custom role was not applied (#3180).** An invitation never lowers anyone, so when the person already holds the invited tier or a higher one, or the invitation may not raise them, nothing on their membership changes. That includes a custom role the invitation named, which used to be dropped without a word. It is still not applied. Now the page they accept on says so, and the *Invitation accepted* entry in the site's security log shows **Custom role: not applied**. The inviter gets no notice, so check the log or the member's row on Team if you meant to restrict someone this way. **Add or invite** says the same when it keeps an account's higher legacy tier, and `Accounts.add_or_invite_member/2` returns `custom_role_dropped?` with `:kept_legacy_tier`. See [account-administration.md](../account-administration.md).

<a id="seeded-accounts-audited"></a>

- **Accounts the seed script adds to an instance that already has an admin are recorded, and a new admin raises an alert (#3320).** `priv/repo/seeds.exs` wrote the `ADMIN_EMAIL` and `EDITOR_EMAIL` accounts with their roles already set, so a new administrator appeared with no trace. When the instance already has an admin, each new account is now recorded as *Role granted* in the default site's log, and a new admin raises the `new_admin` alert. On a fresh database nothing is recorded, as with `/setup`.
  - **An account that already exists keeps its role.** The script prints the role it has and where to change it. If `ADMIN_EMAIL` isn't an admin, missing demo content is skipped.

<a id="sftp-refusal-kept-until-recorded"></a>

- **A changed SFTP host key stops retention even when it couldn't be recorded (#3767).** Two SFTP destinations with nested paths may both prune only while each is proven to be its own server, and a refused host key ends that proof. If the database didn't answer at that moment, the refusal was only logged, and the pair kept pruning.
  - **Now it is remembered.** The server that met the refusal counts it at once, on the Destinations tab too, and records it with the time it happened before it next prunes an SFTP destination. While it can't, it prunes no SFTP destination and says why.
  - **The limit.** Only that server remembers it, and only until it restarts. See [When the server's host key changes](../backups.md#when-the-servers-host-key-changes).

<a id="sftp-test-event-fingerprint"></a>

- **The security log names the host key an SFTP destination's Test verified (#3768).** A passing Test's **Backup destination tested** event now has `fingerprint`. A key trusted or an edit saved while a Test runs is also in what the Test answers, instead of the row as it was at the start.

<a id="plugin-location-deadline"></a>

- **A backup plugin that blocks while saying where it writes no longer holds up backups or the Destinations page (#3864).** An adapter's optional `location/1` ran in Kiln's own process with no limit, once per stored destination. It is now asked in a separate process, once per distinct destination, with one second for the whole pass. A missing answer is not treated as "can't tell", because it might have been the one showing that two destinations overlap. So retention skips the destination on that pass ("its plugin didn't say in time where it writes", `location_timed_out` in `prune --json`), and skips other plugin destinations beside it. A save that needs the answer is refused and can be tried again. Replacing secrets and enabling a destination don't ask the plugin.

<a id="plugins-doctor-deadlines"></a>

- **`mix kiln.plugins.doctor` reports a plugin callback that blocks or crashes instead of hanging (#3854).** Every manifest callback gets one second, all at once: `my_plugin: blocks/0 did not answer within 1000 ms`. Each block, field type, image backend, backup destination and verification provider is checked on its own within five seconds, and the line names the module and the step. The other plugins and modules are still checked. A callback the core needs that a hand-written `@behaviour Kiln.Plugin` leaves out is a line too. The task compiles the project first, and a plugin that blocks during compilation still hangs `mix compile`.

<a id="plugin-check-busy"></a>

- **`POST /api/security/plugin-health/check` answers `503` when the server couldn't start a check (#3863).** With no free background task it answered `202` `in_flight`, and a monitor polled for a check that never ran. It now answers `temporarily_unavailable` with `retry-after: 5`, and the attempt doesn't use up the once-a-minute limit.

<a id="site-mail-links"></a>

- **Workflow and task mail for a site other than the default one links to that site's console.** The console shows the site its host belongs to, but every link in this mail used the installation's main address. On an installation with several sites, a review request, a published or changes-requested notice, a comment, a mention, a task assignment or a task digest from a second site opened the default site's console, where the document isn't.
  - **Where the links go now.** To the site's own domain, or `<slug>.<base host>` if it has none. With `KILN_CONSOLE_HOST` set, to the site's console host, `<slug>.<console host>`. Invitations already link this way. Someone signed in only on the main address has to sign in on the site's host.
  - **The default site's links are unchanged,** and so is minimal mail, which already linked to the site's own host.
  - **When it applies.** The link is built when a mail is sent, so queued and retrying mail gets the right one. If the site can't be read then, the job fails and is retried. Mail already sent keeps its old link.
  - **For developers.** `KilnCMS.Notifications.Link.editor_url` now takes the organization as its fourth argument, `nil` for the default site, and the two- and three-argument forms are gone. `Link.site_url/2` builds the URL of any console path on a site's console.
  - No migration, no setting.

<a id="own-cache-bust"></a>

- **A page or setting read just after a save is cached the first time (#3695).** A save clears its cached values on its own node and tells the other nodes to do the same. The message also came back to the node that sent it, which cleared them again a moment later and refused to store anything read in between, so the next request read the database once more. That node now ignores its own message. It still acts on it if the first clear ran inside a transaction or couldn't be recorded. Other nodes behave as before, and a cluster can run old and new releases together.
  - **Old addresses.** A sitemap, news sitemap, feed, calendar or `llms.txt` requested while a site's slug or domain was being changed could be cached with the old address for up to five minutes. It is now served once and not stored.
  - **Metrics.** Expect `kiln_cms.cache.fill_discarded.count` with `reason="busted"` to drop on nodes that take writes.

<a id="billing-webhook-unreadable-keys"></a>

- **Refused payment webhooks are logged when the billing keys can't be read, and Disconnect is offered then (#4035).** When a billing secret was set up but unreadable, for example after a `SECRET_KEY_BASE` change or with a variable gone, the webhook endpoint answered the provider `404` and logged nothing. It still answers `404`, and now logs a warning that names the secret and the reason, never the key: when the reason changes, then about once a day per node. The billing sweep's warning (#3992) is limited separately, so requests to the public endpoint can't silence it. On `/editor/billing`, **Disconnect** was hidden unless both secrets could be read; it now shows whenever either is set up. It also clears a secret another admin stored after the page was opened, which used to stay in place. Disconnect deletes the stored secrets for good, so after a `SECRET_KEY_BASE` change follow the [rotation procedure](../secrets-rotation.md#secret_key_base) instead. See [When the reconcile cannot read its credentials](../memberships.md#when-the-reconcile-cannot-read-its-credentials).

<a id="restore-keeps-unsaved"></a>

- **Restoring a version no longer drops unsaved text and settings (#3969).** The editor saves text that is waiting for autosave before it shows the preview, and again before it restores, so the text is in the history. If it can't be saved, nothing is restored. Unsaved settings on a live document stay on screen, unless the version would change settings: the editor then asks you to save them first. **Reload latest** now says that unsaved changes to related records are kept, and the message about a related record that couldn't be saved names the field it is in.

<a id="rename-copies-account-grants"></a>

- **A field rename keeps grants set on the account (#3903).** Field grants set on an account apply on every site where the membership and its custom role have none for the type. A rename left them on the old name when the account belonged to several sites, or when the field was on a site other than the default one, so the editor could no longer edit the renamed field, or see it if it was private. Kiln now writes the account's list for that type, with the new name, onto the membership of the field's site, in the rename's own transaction.
  - **The copy stays.** It shows as the member's own list on the Team page, and later changes to the account's or the role's list for that type no longer reach that member. Set the type to **Inherit** to undo it.
  - **Open pages.** A member's open pages use the new name within seconds. An account with no membership on any site is reconnected once, without signing in again.
  - Grants left behind by an earlier rename are not repaired: set them again on the Team page. No migration. See [A field rename can copy account grants onto a membership](../granular-rbac.md#a-field-rename-can-copy-account-grants-onto-a-membership).

<a id="refused-choice-says-why"></a>

- **A refused choice in a reference field says why, under the field (#4033, #4044).** Choosing another record in a dropdown could be refused, and the dropdown went back with the reason given only to screen readers, or not at all. The reason now shows under the dropdown, in the console's language, and is announced once.
  - **What it tells you.** The current record's card has unsaved edits, failed a check, couldn't be saved, may not be changed or is out of date; the record you chose is full or no longer available; or the field itself can't be changed. Removing a record whose card has unsaved edits says so in the same place.
  - **When it goes.** When a later choice goes through, or the card is saved, discarded or reloaded.
  - **Dropdown.** It also goes back to its record when the one you chose was full or gone. Before, it kept showing the refused one, though the field was unchanged.
  - **Role changes.** Text typed in a card is no longer dropped by the next choice when your role ended and the record had changed meanwhile.

<a id="plugin-callbacks-deadline"></a>

- **A backup destination plugin that blocks or crashes no longer holds up a backup, a save or the Destinations tab (#4043).** #3864 put a deadline on `location/1` only. `backup_destinations/0`, `kind/0`, `label/0`, `fields/0` and `supports/0` still ran in Kiln's own process with no limit, and a crash in `supports/0` read as "can't list and delete", which cleared the destination's retention notice. They now run in processes of their own, all at once, with a second for the plugins' lists and another for their adapters, once per page, save or destination step. A missing answer is its own answer: retention is skipped (`plugin_unanswered`), nothing is listed, deleted or marked pruned, and a save that needs the answer is refused. A backup asks again after its uploads, before it deletes. The Destinations tab names the plugin and the callback, and a destination whose settings can't be read can still be renamed, disabled or have pruning turned off. Kiln's own kinds ask no plugin.

<a id="webdav-unlisted-folder"></a>

- **A WebDAV destination no longer creates a second folder that looks like the first (#4040).** Servers can hold `Société` in either of two Unicode forms. When the folder wasn't there as Kiln stores it and its parent couldn't be listed, Kiln created it, possibly beside the real one. It now creates nothing and says to let the account list the parent folder, as SFTP destinations have since #3766. Paths of plain ASCII letters, and folders found as stored, need no list access.

<a id="background-job-values-from-a-newer-release"></a>

- **After a rollback, a value only the newer release knows no longer breaks the records that background jobs work on (#3508).** If a newer release had stored such a value in one of eleven columns, every read of that row failed on the older one. Screens that listed it broke, and a nightly job that picked it up failed on every attempt and was queued again. The row now loads, and this release does the following with it:
  - **Form entries.** An entry whose status is unknown is held. It isn't mailed, doesn't count toward the form's entry limits, isn't deleted as spam and can't be marked as spam or reviewed. **Entries** shows the stored status. You can delete it, and the form's retention and an erasure still do. A form that was full may take entries again. An unknown human-verification result is shown as stored.
  - **Webhook deliveries.** One whose status is unknown isn't sent and has no **Redeliver**. It stays in the log past the 30 days, payload included, until a release that knows the status runs again.
  - **Federation deliveries.** One in an unknown state isn't sent. One with an unknown activity type is sent as stored.
  - **Propagation records.** One of an unknown kind is left out of the numbers and the governance trail. One whose CDN purge status is unknown stays open.
  - **Referrer analytics.** An unknown source hides the referrer breakdown of that page and day, and of any total that includes it, because the other figures would give its count away.
  - **Branding.** An unknown theme shows as the standard theme. Saving another setting keeps the stored one.
  - **Accounts.** An unknown sidebar setting shows every screen, and an unknown status mark setting shows words. An expired temporary role is still removed.
  - **Held mail and deliveries don't wait forever.** Their jobs retry on the usual schedule: about 81 minutes for form mail, about two minutes for most webhooks, about a day for a retraction. After that they are not sent, and rolling forward doesn't queue them again.
  - **Covered elsewhere.** Roles, membership status, audiences and content states are converted in [the last part of #3508](#roles-audiences-and-states-from-a-newer-release).
  - No migration. This helps rollbacks to this release or later; earlier releases still fail on such a value. See [New values in an atom column](../releasing.md#new-values-in-an-atom-column).

<a id="generated-graphql-fragment-cost"></a>

- **Generated GraphQL fragments fit the complexity limit (#3346).** The fragment for a type with even one list field cost 631 against a limit of 200, so the server refused it. Two things changed. The server now prices a custom-field value at the most expensive type the query covers, because a value has only one type; it used to add all of them up. No query costs more than before. The fragment now reads each field on its own line and selects only the kinds that field holds. Ten simple fields, a list of strings, a group and a flexible field with settings fit in one query for one record, and that mix is tested. The limit is still 200: the [GraphQL guide](../headless-graphql-api.md#generate-types-and-fragments-for-your-site) lists what each field costs and how to split a larger type.

<a id="generated-models-unread-values"></a>

- **Generated Swift and Kotlin models read a value they don't know (#3346).** The models failed on a whole response when a flexible item held an image, a reference or a nested flexible field, which the fragment doesn't read. Such a value now decodes as unknown, and so does a sub-field of a kind added after you generated the file.

<a id="billing-release-and-expiry-values-from-a-newer-release"></a>

- **After a rollback, a value only the newer release knows no longer breaks billing events, idempotency keys, releases or content with an expiry action (#3508).** Every read of such a row failed on the older release. The row now loads, and this release does the following with it:
  - **Payment events.** An event whose status or provider is unknown isn't applied, so it grants and cancels nothing. Its job retries for about 15 hours, and a redelivery of an event in an unknown status is answered `500` so that the provider tries again. The server logs each attempt.
  - **Idempotency keys.** A retry with a key whose status is unknown gets `409 idempotency_request_in_progress` with `retry-after: 60`. Before, the write ran a second time.
  - **Releases.** One in an unknown state isn't shipped, rolled back, archived or deleted, and its items can't be changed. **Releases** lists it under **Planned** with the stored state.
  - **Expiry actions.** Content with an unknown one stays published past its date and is marked expired. After a rollback, check for content that must not be read past its date and take it down by hand.
  - **APIs.** `expiry_action` and a release's `state` answer the stored text.
  - No migration. This helps rollbacks to this release or later. Roles, audiences, membership status and content states are converted in [the last part of #3508](#roles-audiences-and-states-from-a-newer-release). See [New values in an atom column](../releasing.md#new-values-in-an-atom-column).

<a id="idempotency-key-racing-retries"></a>

- **An `Idempotency-Key` no longer lets racing retries run a write twice (#3508).** Two retries could both take over an abandoned request, and a slow request could overwrite the record of the one that replaced it. A key reused after its 24 hours ran the write again on every retry until the hourly cleanup; it now runs once and is kept for another 24 hours.

<a id="expiry-badge-names-the-action"></a>

- **The editor's expiry badge names what will happen (#3508).** It said "Unpublishes" for content set to be archived or flagged, too.

<a id="federation-delivery-prune"></a>

- **The nightly prune of the fediverse delivery log deletes rows older than 30 days (#4057).** `KilnCMS.Federation.Delivery` had a trigger but no policy that admits AshOban, so the scheduler found no rows and nothing was reported. A test now checks that every resource with a trigger admits its own jobs.

<a id="app-icon-recheck"></a>

- **The nightly app icon re-check runs and stores its result (#4058).** The bypass on `SiteBranding` came after the policy that refused the write. `KilnCMS.CMS.OrgSettings` now puts it first for any settings resource that uses AshOban. The re-check also leaves an icon alone if it was replaced while the old one was being fetched, still runs when a stored image host is no longer allowed, and changes page ETags only when the icon's size changed. A branding page left open overnight no longer puts back the old size.

<a id="roles-audiences-and-states-from-a-newer-release"></a>

- **After a rollback, a role, audience, membership status or content state only the newer release knows no longer breaks accounts or content (#3508).** Every read of such a row failed on the older release: the account could not sign in, and lists holding the record did not load. The row now loads, and this release does the following with it:
  - **Roles.** An account or membership with an unknown role has no access until a platform admin chooses a role under **Accounts** or **Team**. An unknown temporary role raises nothing and still ends on its date. If every admin holds an unknown role, the first-run setup page stays closed; set a role from `bin/kiln_cms remote`, or roll forward.
  - **Membership status.** A membership in an unknown status gives no access and can't be approved here.
  - **Invitations.** One at an unknown tier can't be accepted or sent again. It can be revoked.
  - **Content state.** A record in an unknown state is not public. Staff can read it, but can't edit, publish, trash, restore or delete it, and no schedule or release moves it.
  - **Audiences.** A record with an unknown audience is read by staff only and has no paywall teaser. An unknown audience on a person opens nothing, and is dropped the next time their audiences are changed or their paid membership starts or ends. The security log names what was dropped.
  - **Removed audiences.** An audience taken out of `config :kiln_cms, :audiences` while records or people still hold it is treated the same way. The editor's Audience select offers the stored audience, and a save keeps it.
  - **APIs.** `state` and `audience` answer the stored text, which is outside the documented list.
  - No migration. This completes #3508: every atom column of a record that background jobs work on now loads an unknown value. See [New values in an atom column](../releasing.md#new-values-in-an-atom-column) and the [upgrade note](#roles-audiences-and-states-upgrade).

<a id="removed-audience-files-tiers-segments"></a>

- **An audience taken out of the configuration no longer breaks the media library, billing and the newsletter page (#3508).** A file, membership tier or newsletter segment that still held an audience removed from `config :kiln_cms, :audiences` could fail to load, and every list with it. One such tier also stopped every paid membership on the installation from starting or ending: its payment events failed and were retried. Content, accounts and memberships already loaded. These rows now load too, and fail closed:
  - **Files** stay in private storage, and only staff can open them. The media library and JSON:API show the stored audience.
  - **Tiers** grant nothing. The join page no longer offers one and checkout refuses it, since a buyer would pay for nothing. People who already pay for it aren't canceled: end those subscriptions in the provider's dashboard, or put the audience back. When a paid membership ends meanwhile, the audience is taken off the person's account. **Billing** still lists the tier with its warning.
  - **Segments** get public posts only.
  - **The entitlement trail** still loads, with the names of audiences removed since.
  - No migration. See [Remove an audience](../memberships.md#remove-an-audience).

<a id="smtp-relay-middlebox"></a>

- **Mail through an SMTP relay that leaves out TLS 1.3's middlebox-compatibility message no longer fails with `tls_failed` (#4053).** With `MAIL_MODE=smtp`, or a site's own relay, every send through a relay running Exim built with GnuTLS (the stock Debian and Ubuntu package) failed during STARTTLS, before sign-in. Such a server leaves out a message that TLS 1.3 makes optional (RFC 8446 §D.4), and Erlang's client insisted on it. Kiln no longer asks for it on either relay path; direct delivery already didn't (#432). The TLS version, the certificate check and the key exchange groups are unchanged, under `pq_preferred` and `pq_required`. `mix kiln.crypto.check`'s SMTP probe does the same, so it no longer reports such a relay as refusing the hybrid group. If you set your own mailer `tls_options`, read the [upgrade note](#smtp-tls-override-upgrade).

<a id="sftp-retention-one-lookup"></a>

- **A retention pass on an SFTP destination looks up its base path once (#3765).** A path with accented or other non-ASCII folder names was resolved against the server (which spelling, composed or decomposed, the folder has) again for every list and every delete. The pass now asks once and remembers the answer for that pass only. If a folder is renamed while the pass runs, the next delete notices the base is gone, asks once more and carries on there; a file is never counted as deleted because its folder went missing. WebDAV destinations still look the path up per call.

<a id="pre-operation-backup-edge-cases"></a>

- **Remaining gaps in backups before Empty trash and form deletes (#3852).**
  - **A second delete of a form.** A form is closed while its delete waits for a backup. If that job was killed and an admin asked again before the sweep ran, the second job didn't know the form had been open, so when it didn't delete the form either, the form stayed closed. It now knows, unless someone changed the form in between. A delete request and every reopen of a form also take one lock, so a form isn't opened again while a delete of it is queued.
  - **What the page says.** "The backup taken before it is kept until a platform admin releases it" showed for every deletion that failed part-way. When no backup is held, Forms and Trash now say so and ask you to check what is left.
  - **A database that doesn't answer.** Kiln took jobs it couldn't read for "nothing is waiting". The request is now refused and the form stays open; a form closed by an interrupted delete is opened by a later sweep.
  - **Many interrupted jobs.** The sweep looked at the oldest 100 each time, so jobs it couldn't settle could keep newer ones waiting. It now goes through all of them, for up to a minute, and the next sweep goes on where it stopped.
  - **The pre-migrate log.** In the detail of an unknown failure, a credential of any type now shows as `***`, as does the argument after a command's credential option. A binary that isn't text shows only its size.
  - No migration and no new environment variable. See [Backups before an editor operation](../backups.md#backups-before-an-editor-operation).

<a id="mcp-write-conflict"></a>

- **An MCP content tool that loses a race to another write says so instead of "could not be found" (#4070).** A tool reads the record and then writes it. When someone saved it or moved it to another workflow state in between, nothing was written, but the model was told that the record could not be found, and could give up on it or create a duplicate. `update_*` and `save_*_working_copy`, for pages, posts and entries, now answer `isError: true` with "This content was changed by someone else while the request was running, so nothing was written. Read it again and retry." `submit_*_for_review` does the same when the state changed; one that meets a mere save still goes through. This is what #4030 did for JSON:API and GraphQL. See [When the record changes during a call](../mcp.md#when-the-record-changes-during-a-call).
  - A record that was trashed or deleted, or that the key can no longer read, answers "could not be found", as an unknown id does.
  - **Clearer refusals.** An `expected_lock_version` that doesn't match, a submit of a record that isn't a draft, and a first value for a custom field that someone is changing used to answer "unexpected error occurred". They now say what happened. `save_*_working_copy` on a record that isn't published names `update_*` as the tool to use.
  - **JSON:API and GraphQL.** A write that sets a first value for a custom field while someone changes that field follows the rule of #4030 too: if the record was trashed meanwhile, or the caller can no longer read it, the answer is not-found.
  - **Overlays.** An overlay's own MCP update tool that filters on the row gives the conflict answer when its action declares `KilnCMS.CMS.Changes.ReportWriteConflict`. The action must also refuse a record that was in the wrong state when it was read ([overlay contract](../overlay-contract.md)).
  - No migration and no new setting. A client that matches the old error texts sees new ones.

<a id="api-key-form-keeps-fields"></a>

- **The API key form keeps what you entered (#3942).** Changing **Access** redrew the form and could set the other fields back to their defaults: an empty name, yourself under **Acts as**, 30 days, no self-rotation and no networks. A key created without noticing had the wrong owner, or worked from anywhere.
  - **Check your keys.** At `/editor/api-keys`, a key limited to networks shows how many. A key's networks can't be changed, so create a new key and revoke the old one.
  - A key that is refused now leaves the form as you filled it in. A created key empties it.

<a id="old-retraction-notices-masked"></a>

- **Old "Retraction not delivered" notices no longer hold the full webhook URL (#2795).** Since v1.10.0 Kiln masks a webhook's URL in these notices, because a Slack, Teams or Discord webhook URL works like a password. Notices stored earlier still had the full URL. A migration now masks those too. Read the [upgrade note](#old-retraction-notices-upgrade) first.
  - **What you see.** The host and the last four characters, as on the Webhooks page, followed by the reason the delivery failed. Where the stored text was cut off inside the URL, only the host is left, or "••••" if even that is unclear. Quoted text in a reason is replaced with "…".

## Security

<a id="dependency-audit-release-gate"></a>

- **A release image isn't published while its dependency audit fails, and the audit runs every night (#3908, #3910, #3911).** The audit ran only when someone pushed, and nothing stopped a release while it was red.
  - **Coverage.** Every `mix.lock` in the repository is checked against two advisory databases, and every `package-lock.json` with `npm audit` for high and critical advisories. Before, two of the five Mix lockfiles were checked and no npm one.
  - **Nightly.** A run on `main` keeps one issue open while the audit fails and closes it when it passes.
  - **Releases.** The release workflow audits the root `mix.lock` and the production dependencies in `assets/` on the tagged commit, and publishes no image when that fails. A maintainer can override it with a stated reason, which the run records. On a pull request the audit still only reports.
  - **Installs.** CI and the image build hold to the committed lockfiles, and npm runs no install scripts.
  - **npm advisories.** Dependabot groups its pull requests for them, and opens no routine npm updates.
  - **Actions.** Every GitHub Action, GitHub's own included, is pinned to a commit, and a test fails on one that isn't.

<a id="ash-3-43-advisories"></a>

- **`ash` 3.42.1 → 3.43.0 and `ash_json_api` 1.8.0 → 1.9.0 fix seven upstream advisories.** They were published on 2026-12-26 and concern fields hidden by field policies, filter input, and filter checks that name the actor.
  - **`ash`:** [GHSA-387c-69m2-f84c](https://github.com/ash-project/ash/security/advisories/GHSA-387c-69m2-f84c) (high), [GHSA-pjjf-9wr5-2qg4](https://github.com/ash-project/ash/security/advisories/GHSA-pjjf-9wr5-2qg4), [GHSA-35qg-5ggg-xq97](https://github.com/ash-project/ash/security/advisories/GHSA-35qg-5ggg-xq97), [GHSA-5hwm-3jc5-p5wq](https://github.com/ash-project/ash/security/advisories/GHSA-5hwm-3jc5-p5wq), [GHSA-6g69-v6gw-9j92](https://github.com/ash-project/ash/security/advisories/GHSA-6g69-v6gw-9j92), [GHSA-pcf2-cch2-ff94](https://github.com/ash-project/ash/security/advisories/GHSA-pcf2-cch2-ff94).
  - **`ash_json_api`:** [GHSA-6f3x-5xr2-7x23](https://github.com/ash-project/ash_json_api/security/advisories/GHSA-6f3x-5xr2-7x23).
  - **The OpenAPI document** now lists the length and range limits the API already applied, the `meta`, `links` and `jsonapi` members of a response, and an array parameter under the name a request uses (`tag_ids[]`). If you generate a client from it, generate it again.
  - **JSON:API paging.** An empty page past the last or before the first record now links back to the records it came from.
  - No migration and no new setting.
