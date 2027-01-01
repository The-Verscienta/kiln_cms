# Editorial automation (a Directus Flows answer)

A no-code **"when X happens, do Y"** layer for editorial workflows
([#342](https://github.com/The-Verscienta/kiln_cms/issues/342)) — Kiln's answer
to Directus Flows, without an embedded scripting runtime. It's pure Elixir over
the primitives Kiln already runs in production: the content **state machine**
(the triggers), **Oban** (the executor), and **PubSub / MTA / cache** (the
reactions).

## The asymmetry

Automation platforms bolt on a JavaScript/visual scripting engine. Kiln doesn't
need one: publishing already emits editorial events (the same funnel the webhook
system uses), Oban already runs isolated, retried background jobs, and the MTA /
PubSub / cache are already wired. Automation is a thin, admin-managed rule model
on top.

## Using it

Manage rules at **`/editor/automation`** (admin-only). Above the builder,
**Start from a recipe** offers common rules ready-made ("Email me when
something is published", "Create a task when content goes stale", "Announce
new posts on social media", …). A recipe only fills in the builder: you finish
what it can't know (which network, whose inbox) and add the rule as usual, and
nothing is saved until you do (`KilnCMSWeb.AutomationLive.Recipes`).

The builder is numbered steps:

1. **When this happens** — a content type (`post`, a dynamic type's name,
   *Tasks*, or *any*) and an event, grouped as editorial changes
   (`published`, `unpublished`, `updated`, `in_review`, `returned_to_draft`),
   tasks (`assigned`, `overdue`) and content health (`health_overdue` /
   `health_expired`). A task event scoped to a content type — or a content
   event scoped to *Tasks* — can never fire, and the builder says so.
2. **Do this** — one reaction (below), picked from cards grouped as *Notify
   people*, *Review & follow-up* and *Keep the site fresh*.
3. **Set it up** — the reaction's settings, as ordinary fields generated from
   the `config` table below (`KilnCMSWeb.AutomationLive.ConfigFields`). API
   clients and seeds still write `config` as JSON.
4. **Name it** — optional. While you build, the form reads the rule back as
   one sentence ("When Post content is published, email team@example.com.");
   a rule saved with no name is named by that sentence, and keeps following
   it when the rule is edited until you type a name of your own. The rules
   list shows each rule's sentence under its name.
5. **Try it** — optional, on both the add and the edit form. Pick a recent
   piece of content and the builder shows what the rule would do to it: the
   email with its subject and body rendered, the social post text and how many
   accounts would post it, the task with its assignee, due date and note — or
   why nothing would happen (an open review task already covers it, a
   newsletter skips translations, nobody can hold the task). It follows the
   rule as you edit it and sends, posts and saves nothing. The effects come
   from `KilnCMS.Automation.RuleWorker.preview/4`, which sits beside the real
   reaction and shares its templating, defaults and checks, and the event
   payload from that event's own builder — so `create_task` on a *publish*
   honestly previews "nobody to assign": only the health events carry the
   author. The four intelligence reactions are described, not run: running
   them costs what the rule costs, and `suggest_metadata` may send the page
   off-site.

### Pause, edit or delete a rule

Each rule in the **Rules** list on `/editor/automation` has three buttons on
its right. Like the page itself, they are for admins only.

1. **Disable** stops the rule without losing it. The dot beside its name turns
   from green to grey, and the button now reads **Enable**. Click **Enable**
   to turn it back on.
2. **Edit** opens the same numbered steps in place of the row, with an
   **Enabled** box. Change what you need and click **Save**, or **Cancel** to
   leave the rule as it was. A rule whose name you never typed takes its new
   sentence as its name.
3. **Delete** is the red button labeled **Delete**. Kiln asks *Delete this
   rule? Its actions stop running on content events.* Click **Delete rule**,
   and the rule leaves the list with the message *Rule deleted.*

Disabling and deleting both reach events that already fired: each queued job
re-reads its rule before it acts, and does nothing if the rule is gone or
disabled. What a reaction already sent, posted or created stays.

What can go wrong:

- *That rule no longer exists.* when you click **Edit**: someone deleted the
  rule, in another tab or another session. The list is refreshed.
- *Couldn't update that rule.* or *Couldn't delete that rule.*: the rule is
  gone, or your account is no longer an admin on this site. Reload the page.

### Reactions

| Action | What it does | `config` |
| --- | --- | --- |
| `send_email` | Deliver an email via the MTA | `to`, `subject`, `body` (templated) |
| `broadcast` | `Phoenix.PubSub` broadcast `{:automation_event, event, payload}` | `topic` (default `"automation"`) |
| `invalidate_cache` | Bust the record's content cache (+ sitemap/llms) | — |
| `create_task` | Raise an editorial `Task` on the record, assigned to its author (falling back to `assignee_id`). Either must be an editor or admin who can open the record's content type (their `readable_types` scope covers it); with neither, no task is raised. Idempotent per {content, kind} | `assignee_id`, `due_in_days` (1–365, default 7), `note` (templated) |
| `reindex` | Re-fire the record (refreshes artifacts + search indexes) | — |
| `newsletter` | Send the published document to subscribers (#376) | `segment_id` (omit = all confirmed), `subject` (defaults to the title) |
| `flag_duplicates` | Email near-duplicate findings for the document (#377) | `to` |
| `suggest_tags` | Email semantic tag suggestions for the document (#377) | `to` |
| `suggest_links` | Email internal-link suggestions for the document (#377) | `to` |
| `suggest_metadata` | Email proposed `seo_title` / `seo_description` / `seo_keywords` (#377) | `to`, `allow_egress` |
| `social_post` | Announce the publish on Bluesky / Mastodon (#497). Only a document that is published when the job runs is posted, whatever the rule's trigger — see [social-posting.md](social-posting.md) | `provider` (required), `template` |

`send_email` subject/body and templates support `{{title}}`, `{{slug}}`,
`{{id}}`, `{{type}}`, `{{event}}` (each HTML-escaped).

The four intelligence reactions take `deliver_as` (#946) to choose where their
findings land: `"email"` (the default, to `to`), `"comment"` (a document-level
comment on the document, needs nothing else) or `"task"` (a task for
`assignee`, due in `due_in_days`, default 3).

`send_email`, and the four intelligence reactions when they deliver by email,
check their `to` against the instance-wide suppression list (`/editor/mail`)
and the rule's site's own (`/editor/site-mail`) when the job runs (#3051). A suppressed address is sent
nothing: the job completes, and a warning names the rule and the site, never
the address:

```text
Automation rule 7a2e4c91-5d3b-4f60-8e1a-c94b2d7f3e05 sent nothing: its `to` address is suppressed (org 0c4d6e2a-8b7f-4a19-b3e5-71f2c9d0a6b4); clear it on /editor/mail or /editor/site-mail
```

If a rule's mail stops arriving, look for that line, then **Remove** the
address under **Delivery health** on either page once the mailbox works again.
A suppression list that cannot be read fails the job, which retries rather
than sending past the list.

### `social_post` is the one reaction that cannot be undone

Every other reaction writes somewhere the operator controls — an inbox, a cache,
an index. `social_post` writes to a public timeline in front of an audience, and
a duplicate cannot be taken back.

So it is the one reaction that is **at most once** rather than at least once: it
claims a ledger row before it posts, never retries an ambiguous outcome, and
runs with Oban retries off. The cost is that a genuinely lost announcement stays
lost until someone looks at `/editor/social`. See
[social-posting.md](social-posting.md).

### The intelligence reactions suggest, and never write

The last four rows compute something about the document and **report the
findings** by email, as a comment or as a task (`deliver_as`). None of them
touches the record, and that is a design decision
rather than an unfinished one.

Generated metadata lands in `<meta>` tags on the public site, so a successful
prompt injection through a document body buys SEO cloaking on your own domain.
Human-in-the-loop is the *primary* control against that; the output constraints
in `KilnCMS.Seo.Draft` (no newlines, no HTML, no URLs, hard truncation) are only
the second layer. A reaction that wrote `seo_description` unattended on a state
transition would delete the primary control.

So automation makes the **computation** unattended — nobody has to remember to
open the panel and ask — while accepting a value stays a click in the editor,
where a human sees it before the public does.

Two consequences worth knowing:

- **They don't retry** — including when the *email* fails. An unconfigured
  generator, an exhausted budget bucket, a provider outage or a greylisting
  relay is logged and dropped. Retrying a nice-to-have suggestion five times
  per document spends real tokens to tell an editor something they can ask for
  directly, and an Oban retry re-runs the generation, not just the send. The
  one exception is a suppression list that cannot be read when the findings
  go by email (below): that retries, and the list is asked before the
  document is loaded, so a retry never repeats a generation.
- **A suppressed `to` gets nothing, and costs nothing** (#3051). Findings
  delivered by email (the default) are checked against the instance-wide
  suppression list and the rule's site's own before the reaction loads the
  document or calls a generator, so a skip spends no tokens. Findings
  delivered as a comment or a task (`"deliver_as": "comment"` or `"task"`)
  send no mail and are not checked. A `"task"` delivery's `assignee` must be
  able to open the document's content type; when they can't, the task is
  refused, and the refusal is logged and dropped like any other delivery
  failure.
- **The SEO draft budget is shared with the editor panel, but people keep a
  reserve.** The org ceiling is `KilnCMS.Seo` `per_org_limit` (default
  200/hour) and every caller draws on it. A `suggest_metadata` rule is keyed
  into its own per-rule bucket on top, so one runaway rule can't starve the
  others — note that bucket's *size* is the same `per_user_limit` that sizes
  every editor's, so there is no separate knob for how fast one rule may run.

  Because it runs unattended, it also stops once the org has spent
  `unattended_share` of the window (default `0.5`), counting **every** caller's
  spend. At the defaults an editor clicking "Suggest with AI" always has at
  least 100 of the 200 available. Without that, a busy day on a
  `*.updated → suggest_metadata` rule ended with every editor getting a
  rate-limit error caused by a rule they can't see and — since this page is
  admin-only — can't inspect.

  Reading the shared counter is deliberate: automation's room shrinks as
  editors work, and a rule can be refused having spent nothing itself. That is
  the priority order this is for. Set `unattended_share: 0.0` to keep
  automation off this budget entirely, or `1.0` for the old shared-bucket
  behaviour. Scope rules to `in_review` rather than `updated`, and raise
  `per_org_limit` if you mean to run them broadly.

  **This covers the SEO draft budget only.** `flag_duplicates` and
  `suggest_tags` have their own bucket — see below.
- **`flag_duplicates` and `suggest_tags` spend a separate embedding budget**
  (#1076). Both reach `KilnCMS.Search.Related`, which computes an embedding per
  block for a document that has none stored, and `suggest_tags` additionally
  embeds every taxonomy tag whose name has no **stored** vector yet — once per
  tag, not per call, since #1085 persists it in `tag_embeddings`. That is
  `config :kiln_cms, KilnCMS.Search` `embedding_per_user_limit` (default
  60/minute) / `embedding_per_org_limit` (default 600/hour) — higher than the
  SEO draft budget because a single local embedding is far cheaper than an LLM
  completion, and `suggest_tags` can spend one unit per untagged taxonomy tag
  in a single call. `embedding_unattended_share` (default `0.5`) is the same
  #943 reserve as `unattended_share` above, so a rule can't leave an editor's
  own "duplicates & tags" panel rate-limited by something it can't see. A rule
  scoped to `in_review` is exactly the case that computes rather than reads —
  a bulk move to that state now stops spending embeddings once the reserve is
  hit, instead of running unbounded.

  **Bulk tag review shares this reserve** (`/editor/organize`, #1596). An
  editor's review run is attended, but it is the multiplied caller this
  reserve exists for, so it charges as an *unattended* caller under the
  editor's own id: it stops once the org has spent `embedding_unattended_share`
  of its window, and can never take the half an editor's per-document panel
  relies on. Two consequences: with `embedding_unattended_share: 0.0`, bulk
  review of anything that needs computing is off too (the page says so, and
  published documents with stored vectors still review, since they cost
  nothing); and once rules have used the background share, a review run stops
  with a message naming automation, while the per-document panel keeps
  working. Each run spends at most one per-user window (`embedding_per_user_limit`,
  60 by default) and sizes every document to the room left before charging, so
  the reserve check (`spent >= ceiling`, not `spent + units`) is never
  overshot by more than one document's cost — in practice not at all.
- **`suggest_metadata` needs `"allow_egress": true`** when the configured model
  provider is off-site (`KilnCMS.Seo.egress?/0`). The editor panel is one
  person deciding to spend one request; a rule is every matching document,
  forever, with nobody watching — a different posture than the one an operator
  agreed to when they pointed the *panel* at a third-party provider. Opting in
  per rule keeps a later provider switch from silently turning the publish
  pipeline into an outbound feed. On-prem (`ollama`/`vllm` on a loopback or
  private endpoint) needs no opt-in, because nothing leaves.

`suggest_links` needs no such flag: both its legs are local — pgvector over
content this deployment already indexed, falling back to Postgres full-text —
so it works on a default install with semantic search off. It emits paths to
paste, not insertions; see `KilnCMS.Seo.Links` for why server-side insertion
into the block tree is ruled out.

**HTTP / Slack notifications** are deliberately *not* an automation action —
that's exactly what the signed, SSRF-safe [Webhooks](webhooks.md) feature does.
Automation complements it with the reactions webhooks can't do.

### Examples

```
When post.published        → send_email  {"to": "editors@example.com", "subject": "Live: {{title}}"}
When *.published           → reindex
When *.updated             → invalidate_cache
When page.unpublished      → broadcast   {"topic": "site:page"}
When post.in_review        → suggest_links     {"to": "editors@example.com"}
When post.in_review        → suggest_metadata  {"to": "editors@example.com"}
```

### What a rule on `unpublished` sees

Taking a live page down turns its saved, unpublished changes into the draft. A
rule on `unpublished` describes the page as readers had it:

- **`send_email` and `broadcast`** use the event's payload, so `{{title}}` and
  `{{slug}}` are the live title and address, not the draft's. `state` is the new
  one (`draft` or `archived`).
- **The four intelligence reactions** read the document when the job runs, so
  their findings are about the draft.
- **`social_post`** posts nothing.

## How it works

- **Trigger.** Every editorial event funnels through `KilnCMS.Webhooks.dispatch/2`
  (`<type>.published` / `.unpublished` / `.updated`). It calls
  `KilnCMS.Automation.handle_event/2`, which finds the enabled rules that match
  and enqueues one `KilnCMS.Automation.RuleWorker` per rule. `handle_event/2`
  never raises — a rule problem can't break the publish that triggered it.
- **Execute.** Each `RuleWorker` job loads its rule and performs the reaction,
  off-request, isolated, and retried by Oban. A slow email or a failing reaction
  affects neither the content action nor the other rules.
- **Payload.** Reactions receive the same serialized content map webhooks get
  (`KilnCMS.CMS.ContentSerializer`), so it has the title, slug, id, state,
  `audience`, `locked` and the block tree. Note the asymmetry: a **broadcast**
  forwards that whole map, so a PubSub consumer can check `audience`/`locked`
  the way a webhook subscriber does (#1014) — but the email and webhook
  reactions render from a fixed variable whitelist (`title`, `slug`, `id`,
  `type`, `event`), and rule matching is trigger + content type only. There is
  no condition surface on which to say "only public documents", so a rule that
  forwards content outward forwards gated content too.
- **The payload travels in the job.** It is the document as it was when the
  event fired, drafts included, and a reaction needs that snapshot, so the
  `DispatchWorker` and `RuleWorker` jobs carry it rather than an id to read
  back. It is dropped from the job's row once the job finishes, whether it
  succeeded, was canceled or discarded, or failed for the last time (#2992);
  a job that fails with attempts left keeps it for the retry. Since 1.12 it
  is written sealed, so a pending job's row and Oban's `job:start` /
  `job:stop` log lines show ciphertext. A job whose payload can't be read
  (sealed under a `SECRET_KEY_BASE` the deployment no longer has, or missing)
  is canceled with a reason saying so. So is a job queued by a release
  before 1.12, which carries it in the clear: this release no longer reads
  that shape (#3445): upgrading from one, step through a release from 1.12.0
  to 1.15.1 first ([Releasing](releasing.md#rolling-back-past-form-mail-jobs-that-carry-ids)). See
  [Job args retention](data-flows.md#job-args-retention).

Modules: `KilnCMS.Automation` (domain + executor), `KilnCMS.Automation.Rule`
(the admin-managed resource), `KilnCMS.Automation.RuleWorker` (the reactions),
`KilnCMSWeb.AutomationLive` (the no-code builder).

## Scope & follow-ons

Phase-1 slice:

- **Triggers** are the webhook lifecycle events: `published` / `unpublished` /
  `updated`, plus the review-workflow transitions `in_review` /
  `returned_to_draft` (#375) — `submit_for_review` and `return_to_draft` emit
  `<type>.in_review` / `<type>.returned_to_draft` through the same webhook
  funnel, so both rules ("on `in_review` → notify") and webhook subscriptions
  can react to them.
- **One reaction per rule.** Multi-step flows (do A then B) are modeled today as
  several rules on the same trigger; a sequenced multi-action rule is a follow-on.
- **Reaction set** covers email / broadcast / cache / reindex / newsletter
  (#376 — "on `published` → send to segment X", deduped per {rule, content,
  publish revision} on the campaign ledger, so re-fires never double-send),
  plus the editorial-intelligence reactions (#377): `flag_duplicates`,
  `suggest_tags`, `suggest_links` and `suggest_metadata` pair naturally with
  the `in_review` trigger as lightweight review gates — silent when nothing is
  found, and inert rather than broken when the capability they need
  (semantic search, a configured generator) isn't there. All four suggest and
  never write; see above for why that boundary is the point rather than a
  limitation.

  What remains outside the CMS is an LLM acting *through the MCP surface* with
  tools it can call. These reactions take strings and return strings, and the
  `KilnCMS.Search.Related` / `KilnCMS.Seo.Links` seams are what such an agent
  would consume.
- **Pending-duplicate dedupe:** a re-fired duplicate event collapses onto the
  still-queued job for the same {rule, event, document}; an event arriving
  while the first job runs or retries is never dropped.
- **Config** is a JSON map on the rule. The admin builder fills it from one
  field per key (`KilnCMSWeb.AutomationLive.ConfigFields`); API clients and
  seeds write the JSON themselves. Either way it is **validated against the
  selected action at save time** (`KilnCMS.Automation.Validations.ActionConfig`).
  A required key that is missing, a value of the wrong type, and a key the
  action does not recognize are all refused beside the field rather than
  accepted and warned about at runtime — a rule that cannot work should not be
  able to sit in the list looking enabled. `ActionConfig.shapes/0` is the
  single description of what each reaction accepts, and the builder's fields
  are generated from that table — so the form cannot offer a key the save
  would refuse, or leave out one it requires.

  Two mistakes it exists to catch in hand-written JSON: `"allow_egress": "true"`
  (the string; the runtime gate correctly fails closed on it, and the builder's
  toggle always sends the boolean), and a missing `to` on `send_email` or on
  any of the four intelligence reactions delivering by email (the default; a
  `"task"` delivery needs an `assignee` instead, and a `"comment"` needs
  neither).

  Rules written before this validation existed are not re-checked, and
  AshAdmin writes the attribute directly, so the executor keeps its own
  guards.
