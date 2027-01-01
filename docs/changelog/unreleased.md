# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Upgrade notes

<a id="business-hours-rollback"></a>

- **After adding a business hours field to a repeating group or a flexible field, do not edit those records on v1.19 or earlier.** Those releases do not know the type, and saving a record there drops the hours from every row. If you roll back, leave such records alone until you are forward again, or restore the version from before the edit. A business hours field of the record itself is kept, and an address or another existing type in a row makes the older release refuse the save, which loses nothing.
- **`business_hours` is now a reserved field type name.** An overlay or plugin that registers a type of that name must rename it; `mix kiln.plugins.doctor` says so. A type under another name (`vs_business_hours`) is not affected.

<a id="webhook-urls-encrypted-upgrade"></a>

- **Before you roll back past this release, run `KilnCMS.Webhooks.UrlBackfill.revert()` on a new node, or webhooks stop and are switched off. During a rolling deploy, don't add a webhook or change its URL.** Webhook URLs are now stored encrypted (#2794). The migration keeps the plaintext for nodes of the previous release, and a job empties it about ten minutes after the first new node boots.
  - **During a rolling deploy.** A node of the previous release can't read a URL saved on a new node. An attempt that runs there fails, and a delivery that uses up its attempts counts toward auto-disable. An old node may also send a test ping with a masked `endpoint_url`.
  - **A rolling deploy longer than ten minutes.** Set `config :kiln_cms, :webhook_url_backfill_on_boot, false` in `config/project.exs`. Once the last old node has stopped, run `bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.run())'`.
  - **Rolling back.** As the last step before you switch the image, run `bin/kiln_cms rpc 'IO.inspect(KilnCMS.Webhooks.UrlBackfill.revert())'` on a node of this release. After it, save no endpoint's URL and boot no node of this release, or run it again. Leave the migrations in place. The delivery log stays masked. See [Rolling back past encrypted webhook URLs](../releasing.md#rolling-back-past-encrypted-webhook-urls).
  - **Old backups.** Database backups and dumps taken before the upgrade still hold every URL in full. If one may have been read, regenerate the URL at the provider, then save the new one on the endpoint.
  - **Staging.** Run the scrub with the same `SECRET_KEY_BASE` as the staging application. Otherwise webhook URLs and secrets show as unreadable there, and deliveries are refused.

<a id="legacy-account-mail-args-removed-upgrade"></a>

- **Before the first node of this release starts, check that no mail job queued by a release before 1.11 is still waiting, and check again before you roll back (#3045).** Such a job doesn't say which account it was for. This release cancels it instead of sending it, and erasing an account no longer withholds it. Releases 1.11.0 to 1.19.1 still send it without checking the account, so while both run, or after a rollback, an older node can mail someone who has been erased.
  - **The check** must return 0:

    ```sql
    SELECT count(*) FROM oban_jobs
    WHERE worker = 'KilnCMS.Mail.DeliveryWorker'
      AND NOT args ? 'user_id' AND NOT args ? 'withheld'
      AND state IN ('available', 'scheduled', 'retryable', 'executing', 'suspended');
    ```

  - **From 1.11 or later**, run it too. Such jobs are only expected where the `mail` queue was paused for a long time, or after restoring a backup taken before 1.11. If the count isn't 0, let the queue drain on the release you run, which sends them. To have them canceled instead, stop every older node before the first new one starts.
  - **From 1.10 or earlier**, step through a release from 1.12.0 to 1.15.1 first and let the `mail` and `default` queues drain there, as for [1.19.0](v1.19.0.md#legacy-notification-mail-args-removed-upgrade). With a stop-the-world deploy you can instead stop all traffic, leave an old node running until the `mail` queue is drained, stop it, and start this release.
  - **Rolling back** cannot resend a canceled job, because its address and message are dropped. [Account mail that names its account](../releasing.md#account-mail-that-names-its-account) has the SQL for finding what was not sent.

<a id="release-item-prior-state-upgrade"></a>

- **If you generate an API client from the OpenAPI file, regenerate it: a release item's `prior_state` is now an enum (#4083).** The field and its single-value filters, such as `eq`, were an open string. Correct any code that passes a plain string. After Kiln is rolled back to an older release, the field can hold a state outside the list, so don't fail on an unknown value. `@kilncms/client` keeps `string | null` and needs no change. The values sent are the same.

## Breaking

<a id="webhook-url-reader"></a>

- **Overlay code must read a webhook endpoint's URL with `KilnCMS.CMS.WebhookEndpoint.url/1`, and can't filter or sort endpoints by `url` any more.** Until a later release drops the plaintext column, that column can hold a newer URL than the encrypted one, and only `url/1` decides between them (#2794). It returns `nil` for a URL that can't be decrypted. A query that selects its fields must include `WebhookEndpoint.url_fields/0`. A filter or sort on `url` is refused: read the endpoints and compare in Elixir. Creating and updating with `url:` is unchanged, except that a blank URL is refused.

## Added

<a id="business-hours"></a>

- **Business hours field type.** `:business_hours` holds a place's opening hours for the week: a row per day with opening, closing and up to three breaks, special dates such as public holidays, ranges of dates, a "by appointment only" mark and a note. The editor reads the week back as one line (*Mon–Fri 9–5, closed Sat–Sun*), says what each day's times come to, copies Monday to the weekdays or the whole week, and clears a day. The value is one object of `HH:MM` times (`mon_opens`, `mon_closes`, …) with an optional `time_zone`. **Add a last day** makes a special date a range, such as a summer closure. See [Business hours fields](../extending-content.md#business-hours-fields).

<a id="business-hours-paste"></a>

- **Opening hours can be pasted as text.** **Paste opening hours** in a Business hours field reads text such as *Mon-Fri 9-5, Sat 10am-2pm, closed Sunday* and fills the week in, for a field of the record, in a repeating group's rows and in a flexible field's items. It reads day names and ranges, 12- and 24-hour times, hours in parts, breaks, *closed*, *24 hours* and *by appointment only*, in English, Spanish and French, and the line the field itself prints. It is a fixed set of rules, not a model: what cannot be read for certain is listed with the reason and left blank. Hours under a heading it does not know (*Christmas week:*, *Horario de verano*), or on a line with words that may limit them (*Sat 10-2, every other week*), are shown with those words and filled in only after **Use as the regular week**. A day that already has other times keeps them until the editor asks for them to be replaced. So that the printed line always reads back, it now says "am" and "pm" for a day that opens before 7 (*6 am–2 pm*, no longer *6–2*) and for both ends of hours that start at 7 pm or later (*8 pm–10 pm*). See [Business hours fields](../extending-content.md#business-hours-fields).

<a id="business-hours-json-ld"></a>

- **Opening hours in structured data.** Public business hours are published as schema.org `Place` nodes with `openingHoursSpecification`, breaks and special dates included, on Kiln's pages and in the `json_ld` artifact. A location in a repeating group needs a text field called `name`, `title`, `location_name` or `location` to be named by. See [Business hours fields](../extending-content.md#business-hours-fields).

<a id="business-hours-open-now"></a>

- **Whether a place is open now.** `GET /api/content/:type/:slug/open-now` says, for each set of business hours a published document shows, whether the place is open at this moment, when that changes, whether it closes within half an hour, why it is closed (a break, a special date) and today's hours, with breaks, special dates, ranges, hours past midnight and clock changes counted. Without a time zone in the hours the answer is `unknown`; the server's own zone is never assumed. A place that is by appointment only is `by_appointment`, never `open`. The editor shows the same under the hours (*Open now, until 5 pm*). The JavaScript and Elixir clients have `openNow()` and `open_now/3`. Kiln's own pages do not show it. See [Open now](../api.md#open-now).

<a id="business-hours-bulk-special-date"></a>

- **One special date can be added to many locations at once.** A public holiday had to be entered in each location's business hours. **Add a date to several locations**, above a record's custom fields, puts one date (closed, or with its own hours, and an optional note) into the ticked rows, items and fields of that record, as an edit like any other, which a draft saves by itself. **Add a special date**, on the content list's bulk bar, does it for every location of the ticked records.
  - Each record goes through the editor's own save as the person doing it: a draft's `:update`, a published record's working copy. Policies, field grants, shared translation fields, version history and the stale check apply as they do there.
  - **Preview** first shows what each location would get and every entry that would be overwritten, and writes nothing. A record that changed after the preview is refused.
  - **Undo**, in the dialog after adding, restores what each location had, through the same saves. A record changed since is left alone.
  - The dialog reports each location as changed, skipped (it has the date already, holds 60 dates, or has no business hours) or refused. An existing entry for the date is kept unless **Replace existing entries for this date** is ticked.
  - No migration, and no new API. See [Add one special date to many locations](../extending-content.md#add-one-special-date-to-many-locations).

<a id="composite-sub-fields"></a>

- **A repeating group's rows and a flexible field's items take every field type that holds a value of its own.** Sub-fields used to be plain values only, so a list of locations could not have an address, or hours, per location. They can now be any built-in or plugin `Kiln.FieldType` except `:computed` and `:recurrence`, which speak about the whole record. A plugin type keeps its editor input there, its client hook included: the hook's `data-field` is the address of its cell, which a hook that sends it back unchanged does not notice.
  - **A removed plugin's values stay in their rows.** A sub-field whose type is no longer registered is hidden from the editor. A save used to drop its value from each row; now it is kept, and a save that would lose it is refused with the reason.

<a id="unpublished-changes-filter"></a>

- **The content list can show only published content that has unpublished changes.** A live document edited since it was published was marked *edited since publishing* on its row, but nothing gathered those rows, so an editor had to page through the list to find changes still waiting for **Publish changes**.
  - **Unpublished changes** is a new built-in view above the list, and **Only published with unpublished changes** a checkbox under **More filters**, which combines with type, author, tag and the rest. In the URL it is `/editor?unpublished_changes=1`. It can be saved as a view, and the CSV and JSON export follows it.
  - It covers every content type. A row leaves the list once its changes are published or discarded. No migration.
  - See [The working copy of a live document](../working-copy.md#using-it).

<a id="bulk-publish-changes"></a>

- **The unpublished changes of many live records can be published at once.** The content list's **Publish** only takes drafts and content in review, so after a change to many live records, such as a public holiday in the hours of 40 locations, each one had to be opened to publish it. **Publish changes** on the bulk bar now does it for every ticked record that is live with changes waiting.
  - It is its own action, so **Publish** still means "make this draft live". It is offered to whoever may **Publish**; other editors still publish changes one record at a time in the editor.
  - Each record goes through its own `:publish_changes` as the person doing it, so policies, validations, version history and the stale check apply. Only the version that was confirmed is published: a record saved in the meantime is refused.
  - Records with nothing to publish are skipped. Refused records are listed with a link and the reason: a safety field that needs a severity, a change note the site asks for, a conflict with a newer live edit, a permission, or something that needs fixing.
  - Pressing a bulk action's confirm button twice no longer crashes the content list.
  - No migration, and no new API. See [Publish the changes of many records at once](../working-copy.md#publish-the-changes-of-many-records-at-once).

<a id="mailer-tls-options-warning"></a>

- **A boot warning for mailer TLS options that can't work together (#4074).** Since v1.19.0 Kiln sets `middlebox_comp_mode: false` on the operator's SMTP relay. Erlang refuses that option when TLS 1.3 is not among the `versions`, so a deployment that still forces TLS 1.2 in `config/project.exs` has every email sent with STARTTLS fail with `tls_failed`, which names neither option. Kiln now logs a warning at boot that names both and says what to change: remove `versions`, or add TLS 1.3 to it, and rebuild. It changes no option itself and never prints their values. See [Troubleshooting](../direct-email-delivery.md#mail-fails-with-tls_failed) and the [v1.19.0 upgrade note](v1.19.0.md#smtp-tls-override-upgrade).

## Changed

<a id="touch-targets"></a>

- **Controls are larger on a touch screen.** Under `pointer: coarse`, the kit's buttons, tabs, pills, menu items and sidebar links, and all text fields and selects, are at least 2.75rem (44px) high. Buttons in the rich-text formatting toolbars are 2.25rem (36px), because fifteen of them share a row. Every other button, checkbox and radio is at least 1.75rem (28px). 44 and 28 are the default and minimum iOS control sizes in Apple's Human Interface Guidelines. On a phone, 26 of the editor's 45 controls were below 28px. Mouse layouts keep their sizes.
  - **Public pages too.** The rules are in the shared stylesheet, so public forms and buttons grow on phones as well. Your own custom CSS still wins; if it sizes these controls, check a page on a phone.

<a id="pressed-states"></a>

- **Controls show when they are pressed.** Kit controls get an inset wash of the text colour, and other buttons dim, as soon as they are pressed. Before, nothing changed until the server answered. Nothing moves, so Reduce Motion needs no exception.

<a id="confirm-dialog"></a>

- **Confirmations have a dialog of their own.** All 121 controls with a `data-confirm`, and the editor's question about leaving with unsaved changes, asked in the browser's box, whose buttons say only OK and Cancel. They now open one shared dialog that follows the console's theme and language. Its button names the action ("Delete menu", "Revoke key"), a destructive one is red, and focus then starts on the other button. Escape declines, and focus returns to the control.
  - **Nothing is done if the control changed.** The browser's box froze the page and this doesn't, so another person's change can arrive while the question is open. If the control now stands for something else, or its question reads differently, the dialog says so and does nothing.
  - **Still the browser's.** Closing the tab or reloading with unsaved changes, which a page can't replace, and any page with a root layout of its own.
  - **Your own browser tests** that accept a native dialog in the console have to click the dialog's button: `#confirm-dialog [data-confirm-accept]`.
  - **Plugins** keep working. Add `data-confirm-action`, and `data-confirm-danger` where it applies, or the button says "Continue". See [Design language](../design-language.md).
  - A click on a link with ⌘, Ctrl or Shift held, which opens another tab or window, no longer asks about unsaved changes, since the page stays.

<a id="increase-contrast"></a>

- **The system's Increase Contrast setting is honoured.** With `prefers-contrast: more`, secondary text is drawn at full strength, accents used as text move further from the surface, and borders are drawn as solid lines, in both themes. Before, the setting changed nothing.

<a id="legacy-account-mail-args-removed"></a>

- **Mail jobs queued by a release before 1.11 are canceled instead of sent (#3045).** Since 1.11 (#3035) every job of `KilnCMS.Mail.DeliveryWorker` says which account it is for, or that there is none, and account mail is checked against the account when it is sent. An older job says neither, so the person may have been erased since. Until now such a job was sent unchecked, and erasure withheld the ones to the person's address, including invitations and newsletter confirmations that weren't account mail. That was meant for one release.
  - **The job.** It is canceled with the reason "queued by a release before 1.11", and its address and message are dropped from its row. It is badged "not sent" on `/editor/mail`, and on `/editor/site-mail` if it was sent for a site. The people it was for have to ask for the link, or be invited, again.
  - **Erasure** no longer touches these jobs. One that is still waiting keeps the address and the sealed message until it runs. See [Account mail still waiting to run](../data-flows.md#account-mail-still-waiting-to-run).
  - **Overlays and plugins** that insert `KilnCMS.Mail.DeliveryWorker` jobs directly must call `KilnCMS.Mail.enqueue!/2` instead, or their mail is canceled. `KilnCMS.Mail.withhold_pending` no longer takes an address, only the account's id.
  - Upgrade path: [upgrade note](#legacy-account-mail-args-removed-upgrade).

<a id="release-item-prior-state-values"></a>

- **The API reference lists the values of a release item's `prior_state` (#4083):** `draft`, `in_review`, `published`, `archived` or `null`. It was an open string. The values sent are the same. A strictly typed client has to be generated again: see the [upgrade note](#release-item-prior-state-upgrade).

## Fixed

<a id="unused-part-markers"></a>

- **A field of several inputs no longer refuses a value because some of its inputs were not touched.** The browser marks each input nobody has focused, and the content editor passed those marks on as parts of the value, so an address could be refused with *may only have country, address_line1, …* while it was being filled in.

<a id="console-muted-text"></a>

- **Secondary text in the console meets WCAG AA in the light theme.** Text at `text-base-content/60` measured 4.12:1 on white, `/50` 3.09:1, and the editor's "Insert" line 1.88:1, against a minimum of 4.5:1. All of it is now `/70`, at least 5.1:1, and so are the component kit's own secondary text and comments in highlighted code blocks. Decorative icons keep their lighter shade. The baseline that `muted_text_contrast_test.exs` ratchets against drops accordingly.

<a id="refused-live-connection"></a>

- **A console page whose live connection the admin allowlist refuses now says so, and keeps what was typed.** A network with both IPv4 and IPv6 can load a page from a listed address and open its live connection from one that isn't. The page then reloaded once and ended on a generic "Access denied" page, and unsaved text went with it. (#4093)
  - With nothing unsaved, the tab goes once to a page headed "The console can't connect from this network" and stays there. It names the usual cause but no address. If Kiln couldn't read the list, or couldn't tell where the connection came from, it says "Kiln can't check this connection right now" instead.
  - With unsaved text, the page stays open. A notice names the cause, the page connects again by itself, and the text can be saved once a connection is let in. **Leave this page** gives up on it, after the browser asks. Text is kept only on the open page, so closing the tab loses it.
  - What you typed is not put over a value somebody else changed meanwhile, and a form you had to click to open may not come back. A message then says that some changes could not be restored.
  - Outside the content editor Kiln can't always tell whether what you typed into a form was saved, so such a page may also stay open after a save.
  - Who is let in has not changed: the server still judges every connection.
  - See [The admin allowlist](../admin-allowlist.md).

<a id="crypto-check-middlebox"></a>

- **`mix kiln.crypto.check` tells a missing middlebox message from a refused key exchange (#4075).** TLS 1.3 has an optional message for old network equipment, and some servers leave it out.
  - **Site.** Browsers connect to such an edge, but the check reported it as refusing `x25519mlkem768`. It now passes.
  - **Postgres.** Kiln's database connection does wait for the message, so this stays a **FAIL**, now with the reason and the fix: `config :kiln_cms, KilnCMS.Repo, ssl: [middlebox_comp_mode: false]` for production in `config/project.exs`. With that set, the check passes too. See [A database proxy that leaves out the middlebox message](../post-quantum.md#a-database-proxy-that-leaves-out-the-middlebox-message).
  - **Your own database TLS options.** The row also fails when the `versions` or `supported_groups` you set on `KilnCMS.Repo` keep Kiln's connection off the hybrid.
  - Kiln's real connections are unchanged. No migration and no new environment variable.

<a id="release-rollback-unknown-state"></a>

- **Rolling back a content release no longer guesses** (#4083). A release item records the state its document had. If a newer Kiln recorded a state this one doesn't know, reading the item failed. Now it loads, and the rollback is refused as a whole: nothing moves. A document that couldn't be read also stops the rollback; it used to be recorded as undone. A deleted document is still recorded as undone.
  - **The release page says when a rollback failed**, why, and at which document. Before, the release just went back to Published. A failed go-live names its document too.

<a id="export-unknown-state"></a>

- **Content exports say what they left out** (#4084). With no `--state`, records in a state this version doesn't know are counted per type in the JSON header (`left_out_unknown_state`) and in a warning on stderr. CSV gets the warning only.

<a id="unknown-tier-and-status"></a>

- **Unknown values are shown as stored** (#4084). Team and Registrations show an invitation's unknown tier. Accounts and Settings show an unknown membership status as "No access (…)" instead of awaiting approval. An account or member with an unknown role is no longer said to hold the highest one.

## Security

<a id="webhook-urls-encrypted"></a>

- **Webhook URLs are encrypted in the database, and the delivery log keeps only the masked form.** For a Slack, Teams, Discord or Zapier webhook the URL is the credential, and a database dump, backup or replica held every one in full, in the endpoint and in each delivery (#2794).
  - An endpoint's URL is encrypted under a key derived from `SECRET_KEY_BASE`, like its signing secret, and moves with `mix kiln.vault.reencrypt`. This is the first of three steps; later releases stop reading the plaintext column and then drop it.
  - The delivery log stores the host and, for a longer path, its last four characters. A migration masks the rows already there, which can't be undone. A test ping is stored masked too, and the receiver still gets its full URL.
  - If the key is lost, the row says "URL unreadable", deliveries are refused, and an admin enters the URL again. On a Slack-format endpoint that replaces the unreadable signing secret too; on others, use **Rotate secret**. See [Mend an endpoint whose URL is unreadable](../webhooks.md#mend-an-endpoint-whose-url-is-unreadable).
  - The staging scrub gives every endpoint, inactive ones too, the address `https://webhook-<id>.invalid/` and a new signing secret.
