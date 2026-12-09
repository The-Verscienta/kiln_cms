# KilnCMS Unreleased — full release notes

The long-form entries behind the Unreleased section of
[CHANGELOG.md](../../CHANGELOG.md), as they were written when each change
merged. `CHANGELOG.md` carries the one-line summary of each; this file
carries the reasoning.

## Fixed

<a id="collab-remote-edits-relay"></a>

- **Other peers' rich text reaches the server once, from the persisting tab, and does not count as activity (#3462).** Under collaboration the Yjs binding applies another peer's text as an ordinary ProseMirror transaction, and TipTap fires `onUpdate` for it as for local typing. Every tab in a room therefore pushed `rich_text_body` (debounced, 300 ms) for each remote change: one keystroke became one event and one form validation per open tab, and since a LiveView event is activity to `KilnCMSWeb.IdleSession`, a tab nobody touched was kept awake as long as anyone else typed. v1.15.0 shipped this as a known issue.
  - The rich-text host carries `data-collab-persister`, the same election `Session` uses for autosave (lowest user id present). A transaction from the Yjs binding (`isChangeOrigin` from `@tiptap/extension-collaboration`) is skipped by every other tab, and relayed by the persister's tab as `rich_text_mirror` (`assets/js/rich_text_push.js`).
  - `rich_text_mirror` is handled exactly as `rich_text_body`, but is listed with the other automatic events in `IdleSession.activity_event?/1`, so a passive persister idles out too.
  - A tab that skipped remote text catches its form up before it can be written: on a Save or workflow button (`data-flush-body`), on a lock takeover's `flush_body`, and when it is elected persister because the previous one left.
  - A non-persisting tab's own in-page preview, word count and SEO checks now follow other peers' text only when its person next types or saves; the pop-out preview follows the persister's broadcasts as before.

<a id="editor-typed-field-shape"></a>

- **A map or list in a number, date, select, people or plugin-typed custom field no longer crashes the content editor (#3687).** #3643 read such a value as empty in string, text and URL custom fields only. Every other single-valued field the editor draws as one scalar control still put it in the input's `value=` (or `to_string/1` for a select or people picker), and the editor's LiveView crashed for that user. v1.15.0 shipped this as a known issue.
  - The rule is now the input's shape, not a list of types: `KilnCMSWeb.ContentEditor.StringParams.scalar_input?/1` is true for a single-valued core scalar (`:string`, `:text`, `:url`, `:integer`, `:float`, `:boolean`, `:date`, `:datetime`, `:select`, `:user`) and for any `Kiln.FieldType`, built-in or plugin, with no composite parts, except `:json` and `:key_value`, whose inputs render a structure as text. A plugin type added later is covered without a change here.
  - A posted map or list in such a field becomes `nil` in `validate` and `save`, as #3643 does for strings. This also keeps a plugin type's `cast/2` from being handed a map it may not expect.
  - A stored one (raw SQL, an old backup, a field whose type changed from `:json`) never passed the save-time checks, so the panel and group and flexible cells draw it as empty through `StringParams.input_value/2`. The stored value is untouched until the record is saved.
  - Composite types (`:range`, `:address`, `:geolocation`, …), `:json`, `:key_value`, `:media`, `:group`, `:flexible` and every `multiple` field keep the structure they post.
