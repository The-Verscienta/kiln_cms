# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="backup-s3-bucket-in-endpoint-hint"></a>

- **The Edit form of an S3 destination whose endpoint names a bucket says so, and the store table behind that check follows each provider's documentation (#3619).** A destination stored before #3141 with an endpoint like `https://kiln.s3.amazonaws.com` showed only the generic "Where a destination writes can't be changed…" line on **Edit**. It now also reads "This endpoint names a bucket. To move it to the service endpoint, delete this destination, then add it again with the bucket in Bucket.", with a link to [Move a destination off an endpoint that names its bucket](../backups.md#move-a-destination-off-an-endpoint-that-names-its-bucket). The line is worked out from the stored endpoint, never the form's.
  - **The table of stores** (`KilnCMS.Backups.Destination.S3.Endpoint.bucket_in_host/1`) was checked against each provider's docs. Cloudflare R2's `us` jurisdiction (`<account id>.us.r2.cloudflarestorage.com`) is added. In China, AWS documents only the regional and dualstack hosts (`s3[.dualstack].cn-<region>.amazonaws.com.cn`), with no global host, FIPS or Transfer Acceleration there, so the global, legacy `s3-<region>`, FIPS and `s3-accelerate` forms under `amazonaws.com.cn` are no longer read as a bucket's host. Scaleway (`s3.<region>.scw.cloud`), OVHcloud (`s3.<region>.io.cloud.ovh.net`, and the legacy `perf` host) and Transfer Acceleration (`s3-accelerate[.dualstack].amazonaws.com`) are kept as documented. None was run against a live store.
  - **`docs/backups.md`'s "the bucket does not exist" row** now says what such a destination's Test checks: the bucket `<Bucket>.<host bucket>` with **Path style** unticked, and an object named like **Bucket** in the host's bucket with it ticked. A test pins both request URLs.
  - No migration, no API or configuration change. Rolling back is safe.

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.
