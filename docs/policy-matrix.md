# Authorization Policy Matrix

KilnCMS authorizes every resource action through `Ash.Policy.Authorizer`. This
document is the per-resource reference for **who may do what** — the source of
truth is each resource's `policies do … end` block; this table mirrors it and is
backed by the policy test suite (`test/kiln_cms/**/​*_policies_test.exs` plus
`policies_test.exs` / `version_policies_test.exs`).

## Roles

The `role` attribute on `KilnCMS.Accounts.User` (`lib/kiln_cms/accounts/user.ex`)
has three values:

| Role      | Intent                                                            |
|-----------|-------------------------------------------------------------------|
| `:admin`  | Full access. A `bypass` clause on every resource short-circuits all checks. |
| `:editor` | Authors content, manages taxonomy/media, runs draft→review transitions. |
| `:viewer` | Default on registration, on the site registered on only (on a site that holds sign-ups for approval, only once approved: until then the account holds no tier anywhere). Reads published content only; no authoring. |

### Audiences (the read axis)

`role` gates **authoring**. A separate, orthogonal **audience** axis gates which
signed-in end-users may *read* a published record — the consumer-facing access
model (cf. Directus role-based read access). Configured via
`config :kiln_cms, :audiences` (`KilnCMS.CMS.Audiences`); `:public` is always
implied.

- Each content record carries one `audience` (default `:public`).
- Each user carries a set of `audiences`, assigned by an admin via
  `:manage_access` — **or granted by an active paid membership** (#337 Phase 2),
  through a system-only recompute. Never self-service either way.
- Audiences resolve **per organization** (`KilnCMS.Accounts.Scoping.audiences/2`,
  applied by `KilnCMS.CMS.Checks.InAudience`): a member's
  `OrgMembership.audiences` for the site being served; `[]` for an actor
  affiliated elsewhere but not here (**fail-closed**, since the org comes from a
  client-controlled host); `[]` for an account with no memberships at all. The
  global `User.audiences` column is read by no policy: its fallback for
  membership-less accounts was removed at 1.0 (#1543), and a post-deploy job
  moves such accounts onto a default-org membership carrying it.
- A published record is readable when its audience is `:public`, **or** its
  audience is one the reader holds *on that org*. Editors/admins see everything.

So the content read row below is `:public`-published for anonymous/viewer;
audience-restricted published rows additionally require membership.

Two non-role actors also appear below:

- **anonymous** — no actor (`authorize?: true` with no `actor:`); the public site / headless API.
- **system** — trusted internal callers: workers, Oban jobs, the AshOban
  scheduler, delivery-path bookkeeping, mix tasks. Not a role, because it is
  not a person: it is either `%KilnCMS.SystemActor{}` running *under* the
  policies (see [The system actor](#the-system-actor) below — the direction of
  travel, #1402) or, still, a raw `authorize?: false` that runs around them.

  Because a raw bypass skips *every* policy on the resource, each remaining
  site is a piece of the authorization surface this matrix does not show. So
  each one has to say why it is safe, with a marker directly above the call
  (or inside it):

  ```elixir
  # authorize?: false — delivery: `:public_by_slug` filters published +
  # audience + unlock itself, and `tenant:` scopes it to this site.
  CMS.get_published_page_by_slug!(slug, locale, args, authorize?: false, tenant: org)
  ```

  The dash is `—` or `--`, and the reason must say something — at least three
  words: a delivery action whose own filter carries the published/audience/
  unlock grant, a tenant already scoped by the router, a pre-auth flow with no
  actor, a system read of display data on a self-only-read resource. "Directly
  above" means the comment block touching the statement the call is part of
  (above `x =`, a pipeline's head, a `with` clause, a `case` pattern); a
  marker above a `def ... do` does not reach into its body. A comment that
  only *mentions* a bypass (`multitenancy :bypass`, "the admin bypass above")
  justifies nothing (#1739). One marker covers one call: a second bypass
  pasted under a justified one — or a pipeline that reads and then loads —
  needs its own. `mix kiln.authz.check` (part of `mix precommit` and CI)
  fails on a site without one (#1309, #1739).

  **The gate covers all of `lib/`** (#1402). Files that predate the
  system-actor migration and still carry unexplained bypasses are listed in the
  task's `@backlog` with the exact count each one has — 129 files, 313 sites
  when that landed. It is a ratchet, not an exemption: a file with no entry
  must be clean, so new code is gated from the day it lands; a listed file may
  not gain a site; and a listed file that *loses* one fails too, with the
  number to write, because an allowance nobody maintains stops being a
  ratchet. Nothing may be added. Emptying it finishes #1402.

### Platform-admin power while the console shares an origin

Every ✅ for a **platform admin** in this document is conditional
([ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md),
threat model residual 16). While `KilnCMSWeb.Tenant.console_origin_refusal/0`
is non-nil (`KILN_CONSOLE_HOST` unset and more than one organization, or a
count that can't be told), `Accounts.Checks.PlatformAdmin` does not match:

- **any write** (create, update, destroy, or a generic action), except the
  pairs in `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`:
  `Backups.Run` `cancel`, `cancel_resume`, `cancel_resend`; `ApiKey`
  `revoke`; `User` and `OrgMembership` `revoke_temporary_role` and
  `expire_role_grant`; `InstanceSessions` `sign_out_everyone`;
  `OrgMembership` `destroy`; `Invitation` `revoke`; `DestinationConfig`
  `destroy` and `reorder`; `Security.UpgradeRequest` `cancel`;
  `Security.UpdaterCredential` `revoke`. A generic action that only reads operational
  state (`PluginHealthReport` `cached`, `Backups.Run` `check_download`) counts
  as a read, and `PluginHealthReport` `check`, the one entry of
  `ConsoleOrigin.power_neutral/0`, stays allowed (#3863);
- **any read** of `User`, `OrgMembership`, `Invitation`, `ApiKey`,
  `PushSubscription`, `Passkey`, `Mail.SuppressedRecipient`,
  `Billing.WebhookEvent` or `Security.InstanceEvent`. Except: the
  `OrgMembership` and `Invitation` rows of the request's own org (the query's
  tenant, from the host) stay readable to a platform admin
  (`Accounts.Checks.PlatformAdminOnRequestOrg`, a filter on
  `organization_id`), so the Team page can still remove, revoke and end a
  tier there.

Under the refusal, removing a membership that isn't `:active`, or an
account's last one, is refused (`Validations.RemovalReducesPower`): either
would give the account its `User.role` on the default org. A last `:active`
one may go when the account has no more than a plain `:viewer` role to fall
back to, as everyone who only signed up has (ADR 0118).

A `bypass PlatformAdmin` that doesn't match falls through to the resource's
own policies, so a platform admin then gets what any signed-in user gets
there: their own record, profile and passkeys. The same rule withdraws the
platform branch of the tier in `Accounts.Checks.AdminOfMembershipOrg` (the
registration queue and its decisions), where only an active admin membership
on the row's org then counts (for the decisions, one whose standing role is
admin, #2515). `OrgAdmin` on the request's own org is not
affected. A `%KilnCMS.SystemActor{}` never matches `PlatformAdmin`, so system
code is unaffected.

### The system actor

`%KilnCMS.SystemActor{}` (`lib/kiln_cms/system_actor.ex`) is the actor a worker,
an Oban job, a delivery-path bookkeeping write or a mix task passes instead of
`authorize?: false`. `KilnCMS.Checks.SystemActor` is the policy check that
admits it. The actor answers **who**, never **which org**: a system call still
passes `tenant:` explicitly and `multitenancy strategy :attribute` is untouched.

**It is not a privilege boundary against our own code** — any module that can
build a system actor could have written `authorize?: false` instead. Three
things it does buy:

1. **The grant is declared** where every other grant is, so this document can
   list it. The table below is enforced: `KilnCMS.PolicyCoverageTest` fails the
   build when a resource admits `Checks.SystemActor` without a row here.
2. **A policy added tomorrow still applies.** An `authorize_if` clause grants
   exactly the policy it sits in; a bypass (and `authorize?: false`) grants
   everything, forever, including policies that do not exist yet.
3. **Validations, changes and the tenant filter keep running**, exactly as they
   do for a person.

**Admitted with `authorize_if`, never `bypass`.** A `bypass
Checks.SystemActor` is the same standing grant `authorize?: false` gave, only
spelled differently, and it would swallow every policy declared beneath it —
including ones a later PR adds, which is the thing this exists to stop.
`PolicyCoverageTest` fails the build on a system-actor bypass. (The one
top-of-stack clause that IS right is `bypass
AshOban.Checks.AshObanInteraction` on `publish_scheduled`: there the caller
genuinely *is* the AshOban scheduler and Ash itself vouches for it from the
trigger metadata on the changeset, rather than from an actor the caller chose.
Prefer that check wherever the caller is the scheduler. `ContentRelease` has
the same bypass, and its `start_scheduled`, the `:go_live` trigger's claim, has
no other policy, so no person may run it, admin included.)

Ash **ANDs** policies, so on a resource with a broad `action_type(:update)`
policy written for people, a second policy admitting system code changes
nothing — the broad one still refuses — and widening *it* would grant system
every update on the resource. The answer is still not a bypass: narrow the
grant inside the policy that would otherwise refuse, with `action/1` as a
check.

```elixir
policy action_type([:create, :update]) do
  authorize_if KilnCMS.CMS.Checks.EditableContentType

  # System-only actions, and only those — each to its own caller.
  forbid_unless action([:reindex_search_text, :set_embedding])
  authorize_if {KilnCMS.Checks.SystemActor, subsystem: :firing, action: :reindex_search_text}
  authorize_if {KilnCMS.Checks.SystemActor, subsystem: :search, action: :set_embedding}
end
```

For a person the first clause has already decided; for a system actor every
other action forbids at the second. Nothing is short-circuited.

**Scope is per resource, action *and* subsystem (#1747).** Every clause names
the subsystems it admits — `{KilnCMS.Checks.SystemActor, subsystem: [...]}`,
required, and a bare check fails the build — and those are the labels the
calling code builds its actor with (`SystemActor.new(:firing)`, a domain's
`system/0`). Before #1747 the check matched any system actor, so a grant one
worker needed was every worker's: admitting publishing to `Task :complete` let
the automation worker complete anyone's task. The rules the grants follow:

- **A write is admitted to exactly the subsystems whose code calls it.** When
  two writes in one clause have different callers, `action:` narrows the
  clause (`subsystem: :cms_bookkeeping, action: :complete`).
- **A read clause names every subsystem that reads through it.** An
  `action_type(:read)` grant admits those subsystems to each read action on
  the resource, and the row lists every one.
- **A label no clause names is admitted nowhere.** `:branding` and
  `:code_injection` label their resolvers' reads of a row every visitor may
  read anyway, and no grant names them.

The **Subsystems** column is the machine-readable half of each row: groups of
`` `action`, `action`: `:subsystem`, `:subsystem` `` separated by ` · `. It is
enforced in both directions. `KilnCMS.PolicyCoverageTest` fails when a clause
names a subsystem its row does not, and `KilnCMS.SystemActorScopeTest` asks Ash,
for every action on every resource below and every subsystem label in the
application, whether a system actor of that subsystem is admitted, and fails
unless the answer is exactly this column: each named subsystem in, every
other one out. `CMS.Bookkeeping` (`:cms_bookkeeping`) and `CMS.Housekeeping`
(`:cms_registry`, `:cms_settings`, `:releases`, `:promotion`) stay separate
labels because their grants barely overlap: folding them would hand the
release worker publishing's task and redirect writes, and the reverse.

The struct carries no `:id` and no `:role`, so every actor-attribute check
written for people resolves it to nothing: `Scoping.effective_tier/2` returns
`:none`, `Scoping.audiences/2` returns `[]`. A system actor can therefore only
ever be authorized by an explicit clause below — or by a branch that admits
everyone, the anonymous visitor included (published `:public` content, a
`:public` settings row, a redirect).

| Resource | Actions admitting `Checks.SystemActor` | Subsystems (per action) | Why |
|---|---|---|---|
| `Firing.ReferenceEdge` | `read`, `from_source`, `to_target`, `upsert`, `destroy` | `destroy`, `read`, `from_source`, `to_target`, `upsert`: `:firing` | The re-fire wave rebuilds a document's outgoing edges on every fire and walks them backwards to find referrers. The graph is derived from the document itself and has no caller-facing write path (`forbid_if always()` for everyone, admin included), so the fire path was the only thing the old bypass existed for. |
| `Firing.PublishedArtifact` | `read`, `for_document`, `get_surface`, `upsert`, `destroy`, `refire` | `read`, `for_document`, `get_surface`: `:delivery`, `:firing` · `destroy`, `upsert`: `:firing` · `refire`: `:overlay` | The firing engine is the only writer an artifact has ever had, and unpublish is the only destroyer. `refire` (#2048, `KilnCMS.Firing.refire/3`) is the covered way for an overlay's own code — a handler for another install's webhook, with no person behind it — to re-fire named documents, so it admits the `:overlay` label (and editors); it only queues the normal fire job, which then writes as `:firing`. On read the actor is admitted **alongside** `Checks.DocumentReadable`, not instead of it: delivery settles the audience question on the *document* first (`Firing.Delivery.resolve/5`) and then fetches the body by id, so re-running the document check there with the anonymous actor would refuse every gated page delivery had just unlocked. |
| `Firing.SyncExposure` | all (`read`, `for_documents`, `record`) | `read`, `record`, `for_documents`: `:feed`, `:sync` | The record of which document ids Kiln has disclosed to anonymous callers. Written by the sync API as `:sync` for each upsert it serves (`GET /api/sync`, `KilnCMS.Firing.Sync`, and `KilnCMS.Firing.SyncExposureBackfill`, which walks the sync snapshot to record what is already public), and by the change feed's publisher as `:feed` before it shows a public `published` / `updated` event to anonymous `GET /api/feed` streams (`KilnCMS.Delivery.Feed`, #2275). A sync tombstone may name only an id recorded here, and so may a feed `withdrawn`, except the ordinary unpublish of a still-public document; the table is what keeps a never-public draft, gated or locked document out of a delta and off the stream. No person has a read or write path — `forbid_if always()` for everyone, admin included. |
| `Provenance.SigningKey` | `rotate`, `forget` **only** | `rotate`, `forget`: `:release_provenance_keys` | The stored ML-DSA-65 content-signing keys (#3829), from a shell on the server: `KilnCMS.Release.rotate_provenance_signing_key/1` replaces the active key and `forget_provenance_signing_key/1` deletes a retired one that no secret opens, as `Provenance.MlDsaKey.shell/0`, because an operator there has no account to act as. Each records its event in the instance security log with no person and `via` `release`. The label may not read or `generate`: the release functions look the row up themselves (`authorize?: false`), and the action reads it again before it writes. |
| `Provenance.Settings` | `trust` **only** | `trust`: `:release_provenance_keys` | The generated RSA content-signing key, from a shell on the server: `KilnCMS.Release.trust_provenance_rsa_key/1` accepts a stored key that Kiln refuses, by its id, and records it in the instance security log with no person and `via` `release`. The label may not read or `generate`: the release function looks the row up itself (`authorize?: false`), and the action reads it again under a lock. |
| `Mail.Settings` | `trust_dkim` **only** | `trust_dkim`: `:release_provenance_keys` | The mail (DKIM) signing key, from a shell on the server: `KilnCMS.Release.trust_dkim_key/1` accepts a key that Kiln can't confirm it saved, by its id, and records `provenance_key_trusted` in the instance security log with no person and `via` `release`. The label may not read, generate or rotate: the release function looks the row up as `Mail.system/0`, and the action reads it again under a lock. |
| `CMS.TypeDefinition` | every read (`read`, `by_name`, `archived`, `get_by_id_including_archived`) | `read`, `archived`, `get_by_id_including_archived`, `by_name`: `:cms_registry`, `:firing`, `:operator`, `:promotion` | Read-only. The fire path resolves a dynamic document's public type name and its schema.org `@type` from its definition. Writing one is still admin-only. |
| `CMS.FieldDefinition` | `read`, `for_type`, `for_definition`, `inverse_of`, `refresh_time_dependent` | `read`, `for_type`, `for_definition`, `inverse_of`: `:cms_bookkeeping`, `:cms_registry`, `:computed_fields`, `:events`, `:firing`, `:localization`, `:schema_export` · `refresh_time_dependent`: `:computed_fields` | Read-only, plus the daily computed-field refresh. `refresh_time_dependent` (`Computed.DailyRefresh`) is the scheduled action that moves `today()` formulas to the site's new day; it walks every org, so it sits ABOVE the admin bypass and admits only the scheduler (`AshObanInteraction`) and `:computed_fields` (an operator running it by hand) — no admin. It reads the computed definitions as `:computed_fields` with `authorize_with: :error`, since a refused read would freeze every countdown silently. Firing needs the field schema to turn a document's `custom_fields` values into JSON-LD, and every content write validates against it (`Changes.ApplyCustomFields`, as `CMS.Bookkeeping.system/0`, #1659, with `authorize_with: :error` — a filtered "no definitions" would drop every stored value). Field-level localization (#1327, `:localization`) reads each field's `localization` mode to know which values to share between locale variants or fill along the fallback chain. Which reverse fields a type shows (R4, `inverse_of`) is read as `:cms_registry` by `CMS.ReverseFields` — the editor, GraphQL's `referencedBy(inverse:)` and the schema export — and by `Validations.InverseName` to keep the names unique. Defining a field is still admin-only. |
| `CMS.FieldSection` | every read (`read`, `for_type`, `for_definition`) | `read`, `for_type`, `for_definition`: `:schema_export` | Read-only. How each section of a type's custom fields is laid out in the editor (#2280); the schema export reports a fieldset or tab layout as `x-kiln-section-display`, reading it as it reads the field definitions — `authorize_with: :error`, so a refused read fails the export instead of dropping the annotation. Laying out a section is admin-only. |
| `Analytics.Funnel` | the primary `read` **only** | `read`: `:experiments`, `:operator` | Funnel *definitions*, never traffic (#1659). The experiment engine resolves a `:funnel_completion` goal to its funnel's last step — delivery's cached target map (`Experiments.funnel_targets/1`) and the `:start` guard (`GoalConfigured`) — and `mix kiln.experiment` resolves `--goal-funnel SLUG`. All three read as `Analytics.system/1` and fail closed (`authorize_with: :error`): a refused read under the filter answers `[]`, which delivery would cache as "no funnel targets". Narrowed inside the `action_type(:read)` policy with `forbid_unless action(:read)`, so `FunnelStep.:for_funnel` (the builder's read) and every write stay editor/admin. No traffic resource in this domain admits the system actor. |
| `Analytics.FunnelStep` | the primary `read` **only** | `read`: `:experiments` | Loaded with its funnel (`load: :steps`) by the experiment engine's two funnel reads above; `mix kiln.experiment` resolves a funnel's id alone and does not load its steps. The builder's `for_funnel` and every write stay editor/admin. |
| `Search.BlockEmbedding` | `read`, `for_document`, `for_documents`, `nearest`, `document_centroids`, `upsert`, `destroy` | `destroy`, `read`, `for_document`, `for_documents`, `upsert`, `nearest_to_vector`, `nearest`, `document_centroids`: `:search` | The per-block semantic index. `Search.BlockIndexer` is the only writer it has ever had — rows are derived from the document's own block tree — and `BlockSearch` / `Search.Related` / `Organize` are its only readers. `document_centroids` (#1596) is a read in all but name — the same rows, averaged per document in SQL — and admits the same two readers as `read`, the search system actor and editors. `for_documents` (#2814) is the relevance floor in `Search.hybrid/3` reading the blocks of hits it already holds, by id. Whether a *caller* may see a hit is decided one tier up, when the matching document is hydrated under their own authorization. |
| `Search.DocumentChunkEmbedding` | `read`, `for_document`, `for_documents`, `nearest_to_vector`, `create`, `destroy` | `create`, `destroy`, `read`, `for_document`, `for_documents`, `nearest_to_vector`: `:search` | Vectors over the part of a long document's `search_text` past the embedder's window (#1940). `Search.DocumentChunkIndexer` (inside `EmbeddingWorker`) and the content `:purge` are its only writers; the block leg of `Search.hybrid/3` and its relevance floor (`for_documents`, #2814, the chunks of hits it already holds, by id) its only readers. Rows hold no text, but read the way `BlockEmbedding` is — the search system actor and editors — and whether a *caller* may see the document a chunk points at is decided by reading the document under their own authorization. |
| `Search.TagEmbedding` | `read`, `for_tags`, `nearest`, `upsert`, `destroy` | `destroy`, `read`, `for_tags`, `upsert`, `nearest_to_vector`, `nearest_any`: `:search` | Same shape, for tag-name vectors: written by `TagEmbeddingWorker` and `Search.Related`, read by `Search.Related` only. |
| `CMS.StorageMarker` | all (`for_store`, `establish`, `record`, `forget`) | `for_store`, `establish`, `record`, `forget`: `:media` | The random id Kiln expects in a media volume's `.kiln-volume` file or a private bucket's marker object (#4021, #4024). `Storage.LocalVolume` reads it (`for_store`, with `authorize_with: :error`) before a file is stored on the Local adapter and before one is taken for gone, and records the volume it has proven (`record`, an upsert). `Storage.Marker` does the same for a bucket, recorded once (`establish`), for `AVStripWorker` and `QuarantineReaper`. `Release.trust_media_storage/1` drops or replaces one (`forget`, `record`). Installation-wide, with no tenant: all sites share the operator's store. No person reads or writes a row, platform admin included, and there is no API surface. |
| `CMS.MediaDerivative` | all (`read`, `for_item`, `record`, `destroy`) | `destroy`, `read`, `for_item`, `record`: `:media_transforms` | The bookkeeping row behind each cached on-the-fly image transform (`/media/:id/t/…`). `Media.Derivatives` is its only reader and writer: it counts an item's rows against the per-item budget, prunes the ones cut from a replaced original or around a moved focal point, and lists them for a purge. No person — admin included — reads or writes a row, and there is no API surface. Who may *see* a transform is decided on the `MediaItem`, by the transform controller's ordinary policy-checked read. |
| `CMS.MediaItem` | `read` **only**, named inside the `action_type(:read)` policy | `read`: `:publish_gate` | The alt-text publish gate (`Validations.MediaAltText`) asks which of a document's media ids are marked `decorative`. It also runs for `publish_scheduled`, whose caller is the AshOban scheduler with no actor, so it cannot read as the caller. Narrowed by `forbid_unless action(:read)`: through `library` or `search` it reads only what a stranger may (public, not quarantined), `trashed` stays admin-only, and it has no write. A refusal fails the publish closed ("alt text could not be checked"), never "not decorative". |
| `CMS.Consent` | `for_content` **only** | `for_content`: `:publish_gate` | The required-consent publish gate (`Validations.RequiredConsent`) lists one document's consents, for the same reason (the scheduler has no actor). It may not record a consent or list them all. A refusal fails the publish closed ("consents could not be checked"), never "nothing required". |
| `CMS.MediaItem` | `read`, `quarantine_expired`, `record_processing`, `release_quarantine`, `adopt_into_image_backend`, `request_derivation`, `complete_derivation`, `record_poster`, `record_derivation_attempt`, `abandon_derivation`, `derivation_due`, `derivation_given_up`, `record_strip_attempt`, `count_strip_attempt`, `excuse_strip_attempt`, `strip_due`, `note_public_copies`, and `purge_quarantined` of a **quarantined** item only | `read`, `release_quarantine`, `record_processing`, `adopt_into_image_backend`, `quarantine_expired`, `purge_quarantined`, `request_derivation`, `complete_derivation`, `record_poster`, `record_derivation_attempt`, `abandon_derivation`, `derivation_due`, `derivation_given_up`, `record_strip_attempt`, `count_strip_attempt`, `excuse_strip_attempt`, `strip_due`, `note_public_copies`: `:media` | The media pipeline, as `Media.system/0` (#1659). `VariantWorker`, `AVWorker` and `AVStripWorker` re-read the item they were enqueued for (quarantined or gated included) with `authorize_with: :error`, so a refused read fails the job rather than reading as "gone" — which for the strip would end the job and leave the upload quarantined. The derived fields (dimensions, duration, variants, `variant_failures`) are written through `record_processing`, never `update`, so the grant cannot gate an item or touch its tags or editor fields; the strip releases through `release_quarantine`. `QuarantineReaper` scans every site through `quarantine_expired` (a `multitenancy :bypass` read, admitted to the system actor **alone** by a policy above the admin bypass) and purges; the strip purges an upload it refuses. Both purge through `purge_quarantined` (#2610), which is the system actor's **alone** (a policy above the admin bypass) and admitted only while `quarantined == true`: a released item may be in use, and deleting it stays an admin act, through the trash's `purge`, which takes only a trashed item. The regeneration scan reads with `authorize_with: :error` too. `mix kiln.media.adopt_image_backend` (`Media.Adoption`, #1955) scans the same way and writes through `adopt_into_image_backend`, which only sets the image backend, key and URL of a row Kiln holds no file for (a row imported by URL) — never one it already stores or one a backend already holds. Outstanding derivation (#3295) is the system actor's **alone**, by a policy above the admin bypass: `Media.Derivation` records and clears an item's request through `request_derivation` and `complete_derivation` (which writes derived fields too), `AVWorker` adds a generated poster through `record_poster`, and `DeriveSweepWorker` reads one site's items through `derivation_due` and `derivation_given_up` and records what it did through `record_derivation_attempt` and `abandon_derivation`. A write that puts files in `variants` through either completing action matches only a public, unquarantined row. A held upload's strip attempts (#3990) are the system actor's **alone** by the same policy: `DeriveSweepWorker` reads one site's overdue uploads through `strip_due` and stamps each through `record_strip_attempt`, and `AVStripWorker` keeps the count of failed strips, which is what lets the reaper delete an upload, through `count_strip_attempt` and `excuse_strip_attempt`. All three write only a row that is still quarantined. `Media.PublicCopyRemoval` notes on an item which of the public files it used before it was restricted could not be deleted yet, through `note_public_copies`, the system actor's **alone** by the same policy: the note is what tells an editor the file can still be fetched, so no person sets or clears it. Not admitted: `update`, `update_metadata`, the soft `destroy`, `trashed`, `restore`, `purge`, `increment_downloads`. |
| `CMS.Form` | `read` **only** | `read`: `:forms`, `:form_retention` | The form pipeline, as `Forms.system/0` (#1659). `NotificationWorker` and `AutoresponderWorker` re-read the form a submission was queued for, active or not, with `authorize_with: :error`: a refused read would filter to "form deleted" and the mail would silently never go out, so it fails the job instead. The retention prune (#2265), as `:form_retention`, lists each site's forms (`Forms.RetentionWorker`) and reads the one it prunes (`FormSubmission` `prune_expired`), both with `authorize_with: :error`. Building, editing or deleting a form stays admin-only. |
| `CMS.FormField` | `for_form` **only** | `for_form`: `:forms` | The submission is validated against the form's fields; `AutoresponderWorker` and the autoresponder-template validation (`Forms.Autoresponder.fields_for_form/2`, which a seed or template instantiation reaches with no editor session) read them too. Every one runs with `authorize_with: :error`: a refused read filtering to `[]` would accept a submission with every required field skipped and every value dropped. |
| `CMS.FormSubmission` | `create`, `for_delivery`, `prune_expired` **only** | `create`, `for_delivery`: `:forms` · `prune_expired`: `:form_retention` | `Forms.submit/3` records a visitor's validated submission. `NotificationWorker` and `AutoresponderWorker` read back the one submission their job names through `for_delivery` (#2992), a `get?` read whose own filter is the job's id, so their jobs carry ids instead of the visitor's data; with `authorize_with: :error`, so a lost grant fails the job instead of reading as "deleted" and dropping the mail. Visitor data stays admin eyes only otherwise: the system cannot list submissions (`read`, `recent_for_form`, `for_export`), re-mark one, delete one or count them (`count_with_key`, admin-only). The spam prune is the AshOban trigger's own bypass, unchanged. Retention (#2265) is a separate subsystem, `:form_retention`, admitted to `prune_expired` alone: a generic action that reads the form and the site default itself and deletes only that form's entries past its retention, so the prune can never name a cutoff, list an entry or delete one by id. `erase_by_email` stays admin-only. |
| `CMS.FormFile` | `due`, `register`, `mark_stored`, `attach`, `release`, `claim`, `start_delete`, `remove` **only** | `register`, `mark_stored`, `attach`, `release`: `:forms` · `due`, `claim`, `start_delete`, `remove`: `:form_file_sweep` | Files attached to form entries (#2263). `Forms.Files` writes the row before it stores the file and links it to its entry. `release` gives up a stored file whose entry was then refused: it marks an unlinked, unclaimed row as due now instead of in an hour, and deletes nothing itself. `Forms.FileSweepWorker` lists the rows with no entry, claims one, deletes its file and then the row; it can't list or claim a row whose entry is there. The two are separate subsystems, so the code that takes a visitor's upload can't name a file to delete. Neither can read a row that has an entry (`read`, `for_download`): that is for site admins. No person, platform admin included, can write one. |
| `CMS.SiteEmbedSettings` | `read` **only** | `read`: `:forms` | The embed route resolves a site's framing default on a visitor's request (`Forms.EmbedPolicy.org_default/1`). The read runs with `authorize_with: :error`, and a failure resolves to `[]` (same-origin only) — never to "no row", which would inherit the deployment's `EMBED_ORIGINS`, wider than a site default of `[]` it may be hiding. Saving the default stays an admin act. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.SiteFormRedirects` | `read` **only** | `read`: `:forms` | Form saves and submissions read this site's allowed redirect origins as `Forms.system/0`, with `authorize_with: :error`. If the list can't be read, a save that needs it is refused. After an entry is saved, Kiln shows the normal success message instead of redirecting. Changing the list stays an admin act. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.FormRetentionSettings` | `read` **only** | `read`: `:form_retention` | How long a site keeps form entries by default (#2265). The retention prune reads it as its own subsystem, `:form_retention`, never as `Forms.system/0`: the actor that records visitors' submissions is not the one that decides when they are deleted. Changing the default stays an admin act. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.SiteIndexNow` | `read`, `record_submission` | `read`, `record_submission`: `:index_now` | IndexNow (#2257). `KilnCMS.IndexNow` reads the site's row on each content event to see whether the site submits (with `authorize_with: :error`, so a refused read is an error, never "off"), `KilnCMSWeb.IndexNowController` reads it to serve the key at `/indexnow.txt` (the row is admin-only because it also holds the last submission's status, which an anonymous visitor must not see), and `IndexNow.FlushWorker` records each submission's outcome through `record_submission`, which writes only the status columns. Turning IndexNow on, and `regenerate_key`, stay admin acts. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.IndexNowPending` | all (`read`, `enqueue`, `destroy`, `orgs_with_pending`) | `read`, `enqueue`, `destroy`, `orgs_with_pending`: `:index_now` | The per-URL IndexNow queue (#2257), derived from published documents. `KilnCMS.IndexNow.handle_event/4` is its only writer (`enqueue`, an upsert per site and URL), `IndexNow.FlushWorker` reads and deletes what it sent, and `IndexNow.SweepWorker` lists the sites with rows waiting through `orgs_with_pending`, a `multitenancy :bypass` read admitted to the system actor alone. A site's admins may `read` (the settings page shows how many URLs wait); nobody else reads, and no person writes. |
| `Accounts.ThrottleCounter` | `prune` **only** | `prune`: `:operator` | The shared auth budgets' counter table (#1619). The scheduled prune deletes closed windows; the actor is admitted so an operator or a test can run it by hand. The budgets are charged by `Accounts.ThrottleStore` in raw SQL before anyone is authenticated, so no action serves that path. `read` is forbidden to everyone, admin included: a count per key is an oracle nobody needs, even though the key is stored only as an HMAC under a key derived from `SECRET_KEY_BASE` (#3501, `Keys.ClientDigest`). |
| `Accounts.Organization` | `read` **only** | `read`: `:accounts` | The tenant registry (#1659). `Accounts.list_org_ids/0` is the tenant list behind every all-orgs sweep (AshOban's per-tenant scheduler scans, GDPR erasure, audit verification, the digests), and `Accounts.default_org/0` is the default-org fallback. Both read with `authorize_with: :error`, so a lost grant raises (or answers `:error`) instead of filtering to `[]`, which every sweep would have read as "no orgs, nothing to do". Narrowed inside the member-read policy with `forbid_unless action(:read)`: `by_slug` and `by_custom_domain`, the request path's tenant resolution, are not admitted, and creating or editing an org stays platform-admin. |
| `CMS.ExternalLink` | `read`, `observe`, `record_check`, `destroy` | `destroy`, `read`, `observe`, `record_check`: `:links` | The outbound link checker's bookkeeping (#474, #1659), as `Links.system/0`. `Links.Sweep` upserts each occurrence it finds in published content, prunes the rows it no longer sees and reads which URLs are due; `Links.CheckWorker` reads a URL's failure count and writes the verdict to every row sharing it. Every existing action is named, inside the editor read policy and the admin write policy, so one added later is not admitted by default. The reads that back a decision fail closed: the failure-count read and the due-URL stream run with `authorize_with: :error` (a refused read would filter to "pruned" or "nothing due"), and a refused `observe` aborts the sweep before its prune, which would otherwise delete every row and its failure count. The report page reads as the viewing editor, not as the system. |
| `CMS.SiteLinkCheck` | `read`, `record_sweep` **only** | `read`, `record_sweep`: `:links` | The sweep and the check worker read whether outbound checking is on (re-read immediately before each request), and the sweep stamps `last_swept_at`. The read runs with `authorize_with: :error` and any error resolves to "disabled", the closed direction for a switch that authorizes egress. The settings form's `save` is not admitted: turning checking on stays an admin act. Granted through `OrgSettings`' `system_actions:` option. |
| `Automation.Rule` | reads (`read`, `matching`) **only** | `read`, `matching`: `:automation` | `KilnCMS.Automation.RuleWorker` re-reads the rule it was enqueued for, and `Automation.dispatch/3` matches an event against the site's rules; that match fails closed (`authorize_with: :error`), so a refused read fails the dispatch job rather than dropping every rule. Authoring a rule is still admin-only — the grant is narrowed to reads inside the existing `policy always()` with `forbid_unless action_type(:read)`. |
| `Social.Account` | `read`, `enabled_for_provider`, `record_post` **only** | `read`, `record_post`: `:social` · `enabled_for_provider`: `:automation` | The announcer lists a provider's enabled accounts for a publish, `Social.configured?/1` asks whether any is enabled, and the announcer stamps "last posted" (`record_post`, which accepts no attributes) on the account it posted as (#1659). Minting, editing or deleting the credentials for a site's public voice stays an admin act, narrowed the same way. |
| `Social.Post` | `claim`, `succeed`, `fail`, `unresolved`, `skip` **only** | `claim`, `succeed`, `fail`, `unresolved`, `skip`: `:social` | The announce ledger (`Social.system/0`, #1659). The claim is written before the provider is called and its unique index is the "announce once" guarantee; a refused claim is a Forbidden that posts nothing, never "already announced". No read and no `destroy`: a deleted claim would free the dedupe key for a second post. |
| `CMS.WebhookEndpoint` | `read`, `record_delivery_success`, `record_delivery_failure` **only** | `read`, `record_delivery_success`, `record_delivery_failure`: `:webhooks` | The dispatch scan and the delivery worker read endpoints (`Webhooks.system/0`, #1659), and the worker keeps the health counters behind auto-disable. Creating, editing or deleting an endpoint stays an admin act. Both reads pass `authorize_with: :error`: a refused scan would read as "no endpoint subscribed" and a refused lookup as "endpoint deleted", so a lost grant is logged (and, in the worker, retried) instead. |
| `CMS.Propagation` | `read`, `completed_since`, `open_since`, `open`, `settle_cdn`, `complete` **only** | `read`, `settle_cdn`: `:webhooks`, `:cdn` · `completed_since`, `open_since`, `open`, `complete`: `:webhooks` | Propagation records (#1927): the fan-out opens one per publish or withdrawal, the delivery worker settles it, and the CDN purge worker records the purge half. Settling stays with `:webhooks` because it counts the record's deliveries, and a count under an actor the ledger refuses reads zero. Reads pass `authorize_with: :error`. `destroy` is not admitted; the prune trigger runs under its own `AshObanInteraction` bypass. |
| `CMS.ReadbackTarget` | `read` **only** | `read`: `:webhooks` | The admin's approval of one page address per endpoint and content type (#3951). `KilnCMS.Readback` reads it to open a check and again right before each look at the page, as `Webhooks.system/0` with `authorize_with: :error`. Approving, re-pointing or switching one on stays an admin act. |
| `CMS.ReadbackCheck` | `read`, `open`, `acknowledge`, `record_look`, `supersede`, `mark_not_delivered`, `requeue`, `expire` **only** | `read`, `open`, `acknowledge`, `record_look`, `supersede`, `mark_not_delivered`, `requeue`, `expire`: `:webhooks` | What a consumer's page showed (#3951): the fan-out opens a check, the delivery worker records the acknowledgement, the check worker records each look, and the sweep queues a lost one again or settles one too old to matter. The only writer: no person may write a result, a site admin included. `destroy` is not admitted; the prune trigger runs under its own `AshObanInteraction` bypass. |
| `CMS.WebhookDelivery` | `read`, `create`, `record_attempt`, `mark_recovered` **only** | `read`, `create`, `record_attempt`, `mark_recovered`: `:webhooks` | The delivery ledger: dispatch writes the row, the worker re-reads it (failing closed: a refused read is retried, not taken for "pruned"), records each attempt, and stamps a lost retraction recovered once a later one reaches the endpoint (#1926). `destroy` is not admitted; the prune trigger runs under its own `AshObanInteraction` bypass. |
| `Mail.Settings` | `read`, `init` **only** | `read`, `init`: `:mail` | The DKIM signer and DNS checks read the singleton with no actor of their own, and `ensure_settings!/0` inserts the empty row (`Mail.system/0`, #1659). The read fails closed: `nil` would read as "no DKIM key" and send unsigned. Changing the key or the server IP stays platform-admin. |
| `Mail.SuppressedRecipient`, `Mail.SiteSuppressedRecipient` | `read`, `suppress` **only** | `read`, `suppress`: `:mail` | The pipeline looks every recipient up before queuing and records a hard bounce on the list of the relay that reported it (`Mail.system/0`, #1659). The lookup passes `authorize_with: :error`: a refused read would otherwise be "not suppressed" and resume mail to dead addresses, so `enqueue!/2` drops the recipient and logs, and the workers that build their own mail and ask when they run let the raise retry the job: the newsletter worker through `Mail.suppressed?/2`, and through `Mail.check_suppression/2` `Notifications.WorkflowMailWorker` and `Notifications.TaskMailWorker` (#3036), `Forms.NotificationWorker`, `Forms.AutoresponderWorker` and `Automation.RuleWorker`'s email reactions (#3051). Clearing a suppression (`destroy`) stays an admin act. Erasure's `forget_erased` (#3036) is not admitted: it is actor-less only, and the system actor is refused it like everyone else (see the two suppression sections below). |
| `CMS.Comment` | `add`, every read | `read`, `for_content`, `unresolved_for_content`, `for_document`, `unresolved`, `for_block`: `:automation`, `:notifications` · `add`: `:automation` | An editorial-intelligence reaction posts its findings as a document-level comment (#946) on a thread it must be able to read. No `author_id` is stamped — the actor has no `:id` — so `created_by_rule_id` carries the provenance. `update` is **not** admitted: automation posts, it does not edit what anyone said. The workflow mail worker (`Notifications.WorkflowMailWorker`, as `Notifications.system/0`, #3019) reads the one comment its job names, by id, to quote it when the mail is sent, with `authorize_with: :error`, so a refused read fails the job (which retries) instead of reading as "comment deleted" and sending nothing. For a comment notice it then reads that comment's thread, the same way, to check the recipient is still on it (`Notifications.comment_audience_ids/2`, #3037). The system actor reads every content type's threads, so the people are filtered instead: the mention roster, a thread's recipients and every comment mail at send time keep only those who can open the comment's type (`CMS.EditorialReadScope`), and a send-time miss skips the mail as `:cannot_read_thread`. |
| `CMS.Task` | `assign`, every read, and of the updates `complete` and `mark_overdue_notified` **only** | `read`, `open_for_content_kind`, `for_content`, `for_block`, `open_for_content`, `for_assignee`, `open_due_between`, `due_within`, `newly_overdue`: `:automation`, `:cms_bookkeeping`, `:notifications` · `assign`: `:automation` · `complete`: `:cms_bookkeeping` · `mark_overdue_notified`: `:notifications` | The same reaction assigns findings as a task, and the lifecycle sweep probes for an open review before opening another. `AssigneeIsEditor` and `AssigneeReadsContentType` still vet the assignee (validations run whatever the actor is), and `RuleWorker` asks the same two questions before it picks a lifecycle task's assignee, passing over an author who can't open the type for the rule's own assignee; and `creator_id` stays unstamped. A publish completes the record's open tasks (`Changes.AutoCompleteTasks`, as `CMS.Bookkeeping.system/0`, #1659) — a scheduled publish has no person to do it as — reading them with `authorize_with: :error`, so a refused read fails the publish instead of leaving them open. The task digest (`Notifications.TaskDigestWorker`, as `Notifications.system/0`, #1659) reads due and newly overdue tasks with `authorize_with: :error`, since a refused read would read as "nothing due" and the digest would stop without a word, and it writes the "`task.overdue` already fired" stamp in the same transaction as the event's dispatch, as an atomic claim that refuses a row another run already stamped. Both updates are named inside the `action_type(:update)` policy with `forbid_unless`: assigning, editing or reopening a task stays an editor's. The notifier also reads a comment thread's participants from `CMS.Comment`'s existing `read` grant, with `authorize_with: :error`. The task mail worker (`Notifications.TaskMailWorker`, as `Notifications.system/0`, #3019) reads the one task its job names, by id, when the assignment mail is sent, for its note and due date and to skip a task completed, deleted or reassigned since, with `authorize_with: :error`, so a refused read fails the job instead of reading as "task deleted". For a digest it reads the assignee's open tasks once (`for_assignee`, #3037), with `authorize_with: :error`, and keeps only the lines whose task is among them, so a refused read fails the job rather than reading as "nothing left to send". Because these reads see every content type, both mails also ask whether the assignee can open the task's type now (`CMS.EditorialReadScope.reader?/3`): an assignment mail is skipped as `:cannot_read_task`, and a digest drops the line (the digest worker filters the same way when it queues). Each update goes to its own caller only (#1747): automation, which opens tasks, cannot complete one — the refusal #1659 had to relax while the check matched any system actor. |
| `Accounts.PushSubscription` | `read`, `for_users`, `for_user`, `touch_delivered`, `destroy`, `forget_on_takeover` **only** | `destroy`, `read`, `for_users`, `touch_delivered`: `:push` · `for_user`, `forget_on_takeover`: `:account_takeover` | Web Push delivery (#628, #1659) as `Push.system/0`: the sender's lookup (`for_users`), the worker's reload by id (`read`), the "last delivered" stamp, and pruning a device its push service reported gone. The two reads fail closed with `authorize_with: :error`, because a refused read would filter to "no devices" and drop every push without a word; the sender logs the refusal and the worker returns an error for Oban to retry. `for_user` (the settings list) and `bound_to_key` (the site-key rotation sweep) are not admitted for `:push`. Accepting an invitation over an unconfirmed account (#2453, `Changes.ForgetPriorCredentials`) lists that account's devices with `for_user` and removes each with `forget_on_takeover`, as `:account_takeover`, and so does a password reset finished on one (#2594); `forget_on_takeover` is declared above the platform-admin bypass too, so no person may call it. `subscribe` is authorized against the device's own user (`relating_to_actor(:user)`) rather than bypassed, so no actor other than a platform admin (the resource's top-of-stack bypass) can register a device for somebody else. The key-rotation sweep (`CMS.Changes.DropVapidSubscriptions`) deletes the rotated key's rows through the same `destroy` grant. |
| `CMS.ContentLink` | every read (`read`, `backlinks`, `references_from`, `references_to`), `create`, `destroy`, `set_position` | `read`, `backlinks`, `references_from`, `references_to`: `:cms_bookkeeping` · `create`, `destroy`, `set_position`: `:cms_bookkeeping` | Reference edges (#1594). Every content write whose live `custom_fields` moved reconciles the record's `kind: :reference` edges with what its `:reference` fields store (`Changes.SyncReferenceLinks` → `ContentLinks.reconcile/1`, as `CMS.Bookkeeping.system/0`): it reads the record's own edges through `references_from` with `authorize_with: :error` (a refused read would look like "no edges" and duplicate them) and creates and deletes the difference. The write may be a scheduled publish of a working copy or an unpublish folding one, with no person behind it. The same write reads the edges pointing at each target it adds through `references_to`, to hold a field's `max_sources` (R1b), and a purge reads the edges pointing at the purged record to apply each field's `on_target_delete` (R5) — both with `authorize_with: :error`, since a refused read would pass the cap or skip the rule. The nightly purge's `:purgeable` read (`Preparations.SkipRestrictedTargets`) reads the `:restrict` fields' edges the same way, through `read`, to leave out the records it would only be refused. Curated links stay an editor's to write. Their order is the one exception (#2025): after a content write that set the related list as a whole, `Changes.OrderRelatedLinks` → `ContentLinks.order_related/2` reads the record's `kind: :related` links through `read` and writes each moved one's `position` through `set_position`, which accepts nothing else — the write may again be a scheduled publish of a working copy. The general `update` is not admitted. |
| `CMS.RelatedLink` | `read`, `create`, `destroy` | `read`, `create`, `destroy`: `:localization` | Curated related content (#2025) stays an editor's to write, with one exception: field-level localization's copy of a **shared** related list (#1859, `I18n.Changes.ApplySharedFields`, inside `:sync_shared_fields`). The copy lists the translation's own `kind: :related` rows with `authorize_with: :error` (a refused read would look like "no links" and duplicate every one), destroys the ones the shared list no longer names and creates the missing ones, each target already resolved to its variant in the translation's locale. It writes the rows directly rather than through `manage_relationship`, which would look the targets up as the actor, and the system actor reads content only as an anonymous visitor would. Their order is then written as `:cms_bookkeeping` (`ContentLinks.order_related/2`, the `CMS.ContentLink` row above). |
| `CMS.Tagging` | `create`, `destroy` | `create`, `destroy`: `:localization` | Linking and unlinking a tag is an editing action, with one exception: field-level localization's copy of a **shared** tag set (#1859). `:sync_shared_fields` relates the source variant's tag ids to the translation through the `tags` `manage_relationship` (`I18n.Changes.ApplySharedFields`), which creates and destroys `Tagging` rows as the `:localization` system actor. It never updates one. Reading taggings and tags is open to everyone already. |
| `CMS.Redirect` | `create`, `destroy` | `destroy`, `create`: `:cms_bookkeeping` | A rename of a published record's address leaves a 301 behind and retires any redirect squatting on the new one (`Changes.RecordSlugRedirect`, as `CMS.Bookkeeping.system/0`, #1659). The rename is an editor's; writing a redirect by hand stays an admin act. A refused create fails the rename, so a published URL is never vacated without its 301. `read` is world-readable already. |
| `CMS.ReleaseItem` | `mark_cancelled` **only** | `mark_cancelled`: `:cms_bookkeeping` | Archiving a release that never shipped frees its pending items (`Changes.CancelPendingReleaseItems`, as `CMS.Bookkeeping.system/0`, #1659). The archiving editor may not reach a `mark_*` write — they rewrite what rollback restores from — so the pending items are read as the editor, with `authorize_with: :error` (a refusal must not archive the release with its items still reserving their content), and marked cancelled as the system. The same grant serves the stranded release item sweep (`CMS.StrandedReleaseItemSweep`, #3072), which cancels items left `pending` on a published, rolled-back or archived release. `mark_cancelled` is a compare-and-swap on `status == :pending`, so neither caller rewrites an item that was applied or freed since it was read; both take that miss as "already free". The other `mark_*` writes stay the release worker's. |
| `CMS.FormSpamSettings` | `read` **only** | `read`: `:cms_bookkeeping` | The submission scorer (`Changes.ScoreFormSubmission`, as `CMS.Bookkeeping.system/0`, #1659) reads the site's disallowed keywords for an anonymous visitor. With `authorize_with: :error`, and a read error no longer answers `[]`: either raises, so a submission is refused rather than stored unscored. Saving the list stays an admin act. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.ContentRelease` | `read`, `abandon`, `mark_published`, `mark_failed`, `mark_rolled_back`, `mark_rollback_failed` **only** | `read`, `mark_published`, `mark_failed`, `abandon`, `mark_rolled_back`, `mark_rollback_failed`: `:releases` | The release go-live and rollback worker (`CMS.Releases`, `CMS.Workers.ReleaseWorker`, #1659) re-reads the release it was enqueued for, records the outcome, and abandons its own claim when a run crashes. The four `mark_*` writes carry no other policy, so no person, admin included, may stamp a release `:published` that never published. `read` is narrowed to the plain action (not `editable`, `by_state`, `in_window`), and `abandon` sits inside the admin policy with `forbid_unless action(:abandon)`: scheduling, starting and shipping a release stay an admin's decision. |
| `CMS.ReleaseItem` | `for_release_with_status`, `mark_applied`, `mark_skipped`, `mark_rolled_back` **only** | `mark_applied`, `mark_skipped`, `mark_rolled_back`, `for_release_with_status`: `:releases` | The same worker lists a release's pending (or applied) items and records what it did to each, including the `prior_state` / `prior_version_id` rollback restores from; no person may write those. The item read fails closed (`authorize_with: :error`): a refused read would otherwise be an empty release, marked `:published` having published nothing. The stranded release item sweep (`CMS.StrandedReleaseItemSweep`, #3072) lists each closed release's pending items under the same `:releases` grant, also with `authorize_with: :error`, so a refused read is a failure rather than "nothing to cancel"; it cancels them under `:cms_bookkeeping` (row above). Composing a release (`add`, `set_action`, `cancel`) stays editor work. The *content* steps of a claimed release still run `authorize?: false`, since the system actor holds no content grant. |
| `CMS.SiteEditorialSettings` | `read` **only** | `read`: `:cms_settings` | `Checks.EditorMayPublish` asks whether editors may publish from inside the publish (whose caller may be the scheduler), and `TaskSettings.site_default/1` asks whether publishing completes tasks from a release's go-live. Both fail closed: a refusal answers "editors may not publish", and raises rather than applying the shipped task default. `save` is not admitted. Granted through `OrgSettings`' `system_actions:` option. |
| `CMS.SiteSafetyFields` | `read` **only** | `read`: `:cms_settings` | `Changes.RecordChangeSeverity` reads which fields of a content type are safety-relevant on every live edit, publish and restore, whose caller may be the scheduler, an API key or an importer. With `authorize_with: :error`; a failed or refused read lists every field (a severity recorded that was not strictly needed), never none. `save` is not admitted: what counts as safety-relevant stays an admin act. Editors read it. Granted through `OrgSettings`' `system_actions:` option. |
| `Billing.Settings` | `read`, `init` **only** | `read`, `init`: `:billing` | The checkout path and the webhook receiver resolve provider credentials with no actor of their own, and `ensure_settings!/0` inserts the empty singleton on first use. Narrowed inside the existing platform-admin policy; the write path to payment credentials stays platform-admin, and every secret column is vault-encrypted and `sensitive?`. |
| `Billing.Membership` | every read, `apply_provider_state`, `record_reconcile_check`, `anonymize` | `read`, `for_user`, `entitling_for_user`, `all_for_user`, `by_subscription`, `by_customer`, `stale`: `:accounts`, `:billing`, `:newsletter` · `apply_provider_state`, `record_reconcile_check`, `anonymize`: `:billing` | A paid membership is what grants an audience and a newsletter tier segment, so the tier sync must see the ones it is syncing. The three writes are `forbid_if always()` for every person — this resource has no admin bypass — and are taken only by the verified webhook worker, the reconcile sweep and GDPR erasure (with its backfill for accounts already erased). Erasure reads the memberships to end with `all_for_user` as `:billing`, with `authorize_with: :error` (#3991), and a refused read or `anonymize` raises, so a lost grant rolls the erasure back instead of reporting success with the memberships left as they were. `record_reconcile_check` (#3878) is the sweep's bookkeeping: when it last asked the provider about a row and what the answer was, never the membership's state. `apply_provider_state` and `uncomp` first lock the account's row (`Billing.Changes.SettleErasedAccount`, #2774), and for an erased account succeed without changing anything, so a provider event for an erased member settles instead of reviving the canceled membership. |
| `Billing.WebhookEvent` | `read` (by id), `purgeable`, `claim`, `mark_processed`, `mark_ignored`, `mark_failed`, `purge` **only** | `read`, `purgeable`, `claim`, `mark_processed`, `mark_ignored`, `mark_failed`, `purge`: `:billing` | The webhook worker re-reads its recorded event, claims it and settles it (#1659). The retention purge (#3303, `Billing.purge_webhook_events/1`) selects settled events past the period (`purgeable`) and deletes them (`purge`, whose own filter matches only `processed` and `ignored` rows); both fail closed (`authorize_with: :error`, `authorize_query_with`/`authorize_changeset_with: :error`), so a lost grant raises instead of purging nothing. Every write is closed to every person. `receive` stays the receiver's `authorize?: false` (a webhook has no actor; the provider's HMAC is the grant), and `destroy`, `recent` and `by_event_id` are not admitted: a system actor cannot insert or list payment events, nor delete an unsettled one. The worker's read fails closed, since `nil` would mean "event gone" and cancel the job. The sweeper's `redrive` and `give_up` (#3159) are not admitted either: only its AshOban triggers reach them, under the `AshObanInteraction` bypass, so no person and no system actor, the billing one included, can re-enqueue an event or mark one given up. |
| `Billing.MembershipEvent` | every read, `append`, `anonymize_actor` | `read`, `for_membership`, `recent`: `:billing`, `:governance` · `append`, `anonymize_actor`: `:billing` | The append-only entitlement trail. No person may write one and there is no `destroy` action at all; the billing pipeline appends and GDPR erasure redacts the acting admin. The governance dashboard reads it as `Governance.system/0` (#1659), with `authorize_with: :error` so a lost grant raises rather than showing an empty trail. |
| `Backups.Run` | `read`, `running`, `by_stamp`, `interrupted_imports`, `start`, `skip`, `record_progress`, `finish`, `fail`, `record_interrupted`, `resume`, `note_resume_refused`, `begin_resend`, `record_resend`, `import`, `register_found`, `rescan`, `mark_pruned`, `reevaluate_interrupted` **only** | `read`, `running`, `by_stamp`, `interrupted_imports`, `start`, `skip`, `record_progress`, `finish`, `fail`, `record_interrupted`, `resume`, `note_resume_refused`, `begin_resend`, `record_resend`, `import`, `register_found`, `rescan`, `mark_pruned`, `reevaluate_interrupted`: `:backups` | The backup history (#2217). The backup's step chain (`Backups.Steps`, #2218) opens a run before any file lands, updates it as the dump, media archive and off-site copy complete and settles it (or records a refused attempt as `skip`), and re-opens a failed or interrupted run as `resume` (#2218: back to `running`, outcome cleared, guarded to a failed in-app run or a `running` one that has gone quiet; the stamp and `started_at` stay the original attempt's), and says on the row why a requested resume could not run as `note_resume_refused` (#2539: notes a refused resume on a failed or canceled in-app run, which keeps its status, or fails a stale running one; never touches a live or imported run); `Backups.Importer` turns cron-made backups into rows (`import`, an upsert on the stamp that never touches an existing run) after checking which stamps exist (`read`); `Backups.reconcile_stale_runs/0` fails `running` runs quiet for longer than a step's timeout, measured from the later of `started_at` and `updated_at`, skipping the run the backup lock holds (`running`). All as `Backups.system/0`. The platform admin's "Resume" button writes nothing itself: it requests a backup (`Backups.request(resume: stamp)` as the admin, `platform_admin?` re-checked in the handler) and the chain's start step, as the system actor, does the `resume`. The pipeline's writes are closed to every person, platform admin included: their policy names them and admits only the system actor, so there is no `authorize_if PlatformAdmin` ahead of it. `history` (the page) stays the platform admin's, and there is no `destroy` action (#2225). Downloading a run's local file (part of #2225) is two generic actions that write no run, `check_download` (the History page's click, writes nothing) and `download` (the download request, which records `backup_downloaded` in the instance security log before the file is sent), the platform admin's alone: the system actor, org admins, editors and viewers are refused, and both refuse while the console shares an origin with several organizations' sites. Reads that must not read as "nothing stale" or "no runs yet" use `authorize_with: :error`. Retention marks another, finished run's deleted files `pruned` through `mark_pruned` (#2218), which has no status filter and (#2846) locks the row and computes the marks from it as locked (`names`/`key`/`at` arguments), so a stale caller can't overwrite a newer write. The importer re-reads its own Interrupted rows (`interrupted_imports`, the system actor only, platform admin refused) and rewrites one once through `reevaluate_interrupted` (which also moves an imported row between succeeded and failed when its checksum sidecar is found empty or repaired, #4099; #2846: locked the same way, refused unless the row is still an imported Interrupted one with no `pruned` mark), when its stamp has no partials and an ok manifest or a complete set with sidecars for every component; `record_progress`, `finish` and `fail` land only on a `running` run of the writer's own chain. A backup interrupted from outside its step (#3078) is failed from its row at once; the record that runs later on the node with its `state.json` adds the accumulator's components, artifacts, log and destinations through `record_interrupted`, only on a `failed` run of the writer's own chain whose `updated_at` is still the one the fail left (`failed_at` argument), so a later note is never replaced; never the status or the error. A re-send of a partly off-site run (#2949) moves the run to its chain (`begin_resend`, guarded to a succeeded, partly off-site in-app run and pinned to the run as the re-send read it) and writes what it sent (`record_resend`: the destination entries, per-file outcomes, log and `offsite_status`, only on a `succeeded` run of its own chain; #3448: the row is locked and the per-file outcomes are merged into its artifacts as locked, the newer outcome per file and destination winning and a `pruned` mark giving way only to a copy whose upload began after it, so a mark retention made during the re-send is kept), never the status; the platform admin's "Re-send" button writes neither, it requests one through `Backups.Lock`'s `request_resend`. The writes a person makes are `cancel` (#2218), `cancel_resume` (#2816: a resume of the run that holds the lock but hasn't re-opened the run yet) and `cancel_resend` (#2949: a running re-send of the run), the platform admin's alone (system actor refused): each has its own policy, and any other write matches no policy and is forbidden. |
| `Backups.Lock` | `read`, `ensure`, `hold`, `hold_resend`, `move`, `mark_executing`, `finishing`, `clear`, `queue_waiting`, `fold`, `request`, `request_resend`, `request_scheduled`, `reclaim_stale` | `read`, `ensure`, `hold`, `hold_resend`, `move`, `mark_executing`, `finishing`, `clear`, `queue_waiting`, `fold`, `request`, `request_resend`, `request_scheduled`, `reclaim_stale`: `:backups` | The cluster-wide backup lock (#2218), one row. The step chain takes, moves and releases it inside one transaction under an advisory lock, together with the Oban insert or cancel it decides on; every row write is `Backups.system/0`'s, so no person (platform admin included) holds, moves or clears it. `request` is every entry point that starts a backup (the Backups page as the platform admin, the legacy worker and console as the system actor); its implementation writes the row as the system actor. `request_scheduled` (part of #2219) is the scheduler's entry point: one backup for every due schedule window, the windows claimed in the lock transaction; it is the system actor's alone (no person, platform admin included), so nothing but the scheduler asks for a backup carrying `scheduled`/`schedule_ids`. `reclaim_stale` is the heartbeat's sweep. `request_resend` (#2949) re-sends a partly off-site run to the destinations it missed: the Backups page's "Re-send" as the platform admin, or the console as the system actor (O8); its implementation takes the free lock with `hold_resend` as the system actor, which no person may call. A platform admin also reads the row (the in-flight strip). |
| `Backups.Schedule` | `read`, `claim_window`, `refuse_window`, `note_deferred`, `record_ping` **only** | `read`, `claim_window`, `refuse_window`, `note_deferred`, `record_ping`: `:backups` | In-app backup schedules (part of #2219). `Backups.Scheduler` reads the enabled schedules every minute and `Backups.request_scheduled/3` claims each due window inside the backup lock transaction (`claim_window`, a guarded update that matches zero rows when the window is already taken, so a window fires once however many nodes tick), refuses a window that can't run on this deployment (`refuse_window`: only `BACKUP_ENABLED=false`, or a media-only schedule on a node with no media directory; the window is claimed so nothing asks again) or notes one that stays due (`note_deferred`: it waits behind a queued Resume, #2540, or this node can't run backups, with no `pg_dump`, `pg_restore` or database URL, so another node may take it); `Backups.status/0` reads them for the staleness thresholds and the next run. `Backups.PingWorker` claims a schedule's dead-man's-switch check for its run just before the request and records what the ping did after it (`record_ping`, #2229), both guarded by the run's `finished_at` (`last_ping_run_finished_at`), so a late job neither sends nor records over a newer run's ping; no person, platform admin included, may call it. All as `Backups.system/0`, with `authorize_with: :error` on the reads. The system actor never creates, updates or destroys a schedule: those are the platform admin's alone, and the window writes are closed to every person, platform admin included. |
| `Backups.DestinationConfig` | `read`, `enabled`, `record_test_result`, `record_host_key_refused` **only** | `read`, `enabled`, `record_test_result`, `record_host_key_refused`: `:backups` | In-app backup destinations (#2220). The step chain reads the enabled destinations at a backup's start (`Backups.Destination.active/0`, `enabled`) and re-reads each one just before its upload (`read`), both with `authorize_with: :error`, so a refused or failed read fails the attempt instead of reading as "no destinations" (a backup would otherwise report a complete off-site copy that reached fewer places than asked). Retention on a destination (ADR 0064) re-reads the row for its `prune` setting and reads every row to re-check overlaps, the same way, and deletes nothing when either read fails. A destination's save reads the other rows the same way to enforce the cap of eight enabled and refuse a place that overlaps another. `Backups.test_destination/2` reads the row as the platform admin first, then records the Test's outcome (`record_test_result`) as the system actor, with the admin as the audit event's actor; no person can mark a destination tested. An SFTP contact refused for offering another host key than the trusted one stamps `host_key_refused_at` (`record_host_key_refused`, #3427) as the system actor, only while the row still trusts the key that contact expected; retention reads it to stop treating two nested SFTP destinations as proven distinct, and no person can set or clear it. Beyond those two result stamps, the system actor never creates, updates or destroys a destination. The read grant is narrowed inside the platform-admin read policy with `forbid_unless action([:read, :enabled])`. |
| `Backups.NodeBeat` | `read`, `live`, `beat`, `prune` | `read`, `live`, `beat`, `prune`: `:backups` | Each node's backup heartbeat (#2218), stamped with the database's clock. The heartbeat upserts its row and prunes rows a day old; the lock's reclaim sweep reads the holder's node beat; the marker sync reads the live beats (`live`, judged on the database's clock, #2789) to route one sync to each backup directory, and a resume's start reads them (#2817) to see whether a live node still reports the run's backup directory (`dir_id` or `last_dir_id`) before it resumes from a copy. System-only: no person reads or writes a beat. |
| `Backups.Notice` | `read`, `report`, `clear` | `read`, `report`, `clear`: `:backups` | Backup problems an operator must hear about (#2487, #2931), one row per kind and place: retention that was skipped or stopped part-way, locally or on a destination, and a held backup deleted outside the app. The step chain's prune and off-site steps report a skip or stop (`report`, an upsert) and clear it after a clean pass (`clear`); retention's hold sync reports a held backup deleted outside the app, reading the row first (`read`) to merge a second detection into it. `Backups.status/0` reads the rows for the Backups page and Home, both platform-admin only. All as `Backups.system/0`, the reads with `authorize_with: :error`. System-only: no person reads or writes a notice, platform admin included. |
| `Backups.Upload` | `read`, `open`, `open_for`, `owed`, `claim`, `save_checkpoint`, `note_error`, `complete`, `abandon`, `mark_aborted`, `purge` | `read`, `open`, `open_for`, `owed`, `claim`, `save_checkpoint`, `note_error`, `complete`, `abandon`, `mark_aborted`, `purge`: `:backups` | Resumable uploads of backup files to stored destinations (#2223). The off-site step records an upload on its first checkpoint (`open`), takes it over on a retry or reclaim (`claim`, only for a step at least as new as its owner), records progress and its outcome (`save_checkpoint`, `note_error`, `complete`, `abandon`, `mark_aborted`, each only for the owner), and finds what it may resume (`open_for`). After a destination is reached, the sweep reads what is owed an abort there (`owed`), aborts it and deletes old closed rows (`purge`). All as `Backups.system/0`. System-only: no person reads or writes an upload, platform admin included. |
| `Backups.OperationHold` | `held_stamps`, `for_stamp`, `open_holds`, `by_id`, `by_operation`, `open`, `adopt_chain`, `resolve`, `fail_backup`, `record_keep`, `start_operation`, `succeed`, `fail_operation`, `abandon`, `refuse` **only** | `held_stamps`, `for_stamp`, `open_holds`, `by_id`, `by_operation`, `open`, `adopt_chain`, `resolve`, `fail_backup`, `record_keep`, `start_operation`, `succeed`, `fail_operation`, `abandon`, `refuse`: `:backups` | A backup taken before an editor operation (Empty trash, deleting a form with submissions), held out of retention until the operation succeeds, the hold is abandoned (nothing claimed it), or a platform admin releases it (#2228, [ADR 0099](decisions/0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md)). `KilnCMS.Backups.Before` opens the hold and asks for the backup, follows its chain to a verified run (`adopt_chain`, `resolve`, or `fail_backup` when the chain settles without one), saves the token of the hold's `.keep` and when the claim began, or why the claim failed (`record_keep`; the file itself is made separately, on the node that has the set), claims the hold for the operation (`start_operation`, from `ready` only) and settles it (`succeed`, `fail_operation`); `Backups.Before.OperationWorker`, the job of Empty trash or of deleting a form with submissions (#2228 part 3), counts its operation's holds (`by_operation`, by `operation_ref`) and refuses a `ready` hold it won't claim (`refuse`, to `abandoned` with `refused:<kind>`, queuing its `.keep`'s removal); `Backups.OperationHoldSweepWorker` reads the open holds (`open_holds`), follows the waiting ones' backups as above (`adopt_chain`, `resolve`, `fail_backup`), and moves the ones nothing else will: it fails one that waited too long (`fail_backup`), abandons one that was never claimed (`abandon`), and fails one whose claim didn't finish (`swept:claim`, from `ready`) or whose operation is stuck (`swept:stuck`, from `running`), both with `fail_operation`. Retention reads what holds (`held_stamps`, and `for_stamp` right before each delete) with `authorize_with: :error`, so a refused read deletes nothing. Every transition locks the row and checks its status as locked. All as `Backups.system/0`. The platform admin is refused every transition and these reads; the system actor is refused `read` (the Backups page's) and `release` (a platform admin's alone, so a person is on every `backup_hold_released` event). |
| `Newsletter.Segment` | `read`, `for_tier`, `sync_managed` **only** | `read`: `:automation`, `:newsletter` · `for_tier`, `sync_managed`: `:newsletter` | The tier-backed lifecycle is driven by billing, not by a human: both write actions are `forbid_if always()` for everyone including admins. Managing a segment by hand stays an admin act, so the grant is narrowed inside the blanket admin policy as well — Ash ANDs policies, so both halves are needed. The "send as newsletter" automation reads the segment its rule names as the sender (`Newsletter.send_as_newsletter/2`, #1659), `read` only. |
| `Newsletter.Subscriber` | `read`, `confirmed`, `link_member`, `forget_member` **only** | `read`, `confirmed`, `link_member`, `forget_member`: `:newsletter` | `link_member` is the one write that may set `user_id`, and it is `forbid_if always()` for everyone. `forget_member` (#2991) is erasure's delete of the rows linked to an erased account (`Newsletter.forget_member/1`, from `AnonymizeUser` and `Accounts.ErasureBackfill`): also `forbid_if always()` for everyone, admins included, and wider than a consent change, which is why only the account's erasure reaches it. `for_user`, the member's cross-site lookup, is the member's own read only: it ignores the tenant (`multitenancy :bypass`), so admins and the system actor are refused it (#2991). The send pipeline (`Newsletter.system/0`, #1659) reads a campaign's recipients (`confirmed`) and re-reads each one before delivery (`read`), both with `authorize_with: :error`: a refused list would read as "no subscribers" and mark the campaign sent having mailed nobody, and a refused re-read would cancel the recipient's unique job for good, so both log and retry. Narrowed the same way, so admin-only list management and every consent change are untouched. |
| `Newsletter.NewsletterSend` | `create`, `read`, `mark_sending`, `mark_sent`, `mark_segment_gone`, `record_sent`, `record_failed`, `record_skipped` **only** | `create`: `:automation` · `read`, `mark_sending`, `mark_sent`, `mark_segment_gone`, `record_sent`, `record_failed`, `record_skipped`: `:newsletter` | The "on publish → send the newsletter" automation (`Automation.RuleWorker`) records the campaign it queues (#1655), and only that: it never reads or rewrites the ledger (dedupe is the unique index, not a read). The send pipeline (`SendWorker`, `MailWorker`, as `Newsletter.system/0`, #1659) re-reads the campaign it was enqueued for, failing closed (a refusal retries rather than cancelling as "not found"), and keeps the fan-out and per-recipient counters (`record_skipped`, #3366, counts a recipient who unsubscribed, was erased or was suppressed between fan-out and delivery), but cannot open a campaign. `mark_segment_gone` (#3586) fails a `:pending` or `:sending` campaign whose segment was deleted before fan-out, and only those: it is a compare-and-swap on the status, so it cannot rewrite a campaign that went out. A counter write that fails after delivery is logged, not retried, so nobody is mailed twice. `mark_failed` and `destroy` stay admin acts: the row is the record of what went out and the automation's dedupe key. Narrowed inside the blanket admin policy, with `action:` splitting the two callers. |
| `Newsletter.SegmentMembership` | all | `destroy`, `read`, `create`: `:newsletter` | The join row between a subscriber and a tier segment. The sync genuinely reads, creates and destroys them as entitlements change, and the row carries nothing beyond the two ids. |
| `Federation.Follower` | all (`read`, `deliverable`, `at_inbox`, `follow`, `record_failure`, `record_success`, `destroy`) | `destroy`, `follow`, `record_failure`, `record_success`: `:federation` · `read`, `deliverable`, `at_inbox`: `:federation`, `:operator` | The follower list is kept by the system, not by a person (#1659): the inbox records a signed remote `Follow` (no Kiln user is behind it) and removes it on `Undo`, the fan-out reads who to deliver to (`deliverable`), the delivery worker keeps the failure count and drops a dead follower (a delivery to a shared inbox resolves the followers behind it with `at_inbox`, the inverse of `Follower.delivery_inbox/1`, #2753), and a block removes the followers it covers. The tenant filter still applies. |
| `Federation.Delivery` | `read`, `create`, `settle` **only** | `read`, `create`, `settle`: `:federation` | The fan-out writes one ledger row per distinct inbox (#2753) and the inbox's `Accept` one row for its follower; the delivery worker re-reads and settles it. `destroy` is **not** admitted — the ledger is pruned by its AshOban trigger, under the `AshObanInteraction` bypass (#4057), and a system actor cannot erase the record of whether a POST went out. |
| `Federation.Block` | `read` **only** | `read`: `:federation` | The inbox asks whether an actor or its instance is blocked before it records a `Follow`. Deciding what to block stays an admin act. |
| `Federation.SiteFederation` | `read`, `record_delivery`, `enable`, `disable`, `rekey` **only** | `read`: `:federation`, `:operator` · `enable`, `rekey`, `disable`: `:operator` · `record_delivery`: `:federation` | Every federation path starts from the site's settings (`Federation.active_settings/2`); the delivery worker stamps "last federated"; and `mix kiln.federation` (`enable`, `disable`, `rekey`) is an operator at a shell on the host, the deployment's own authority. The settings form's `save` and `destroy` are not admitted — editing the site's public identity stays an admin act. Granted through `OrgSettings`' `system_actions:` option, which narrows inside the macro's read and write policies. |
| `Federation.FederatedObject` | all (`read`, `for_documents`, `tombstone`, `mint`) | `read`, `for_documents`, `tombstone`, `mint`: `:federation` | Which object id a withdrawn document federates under next (#3712). `AnnounceWorker` records a tombstone when a `Delete` passes its gates and mints a new suffix on the next `Create`, so a re-published document reaches Mastodon, which refuses a `Create` of a URI it tombstoned; the outbox and the object route read the current suffix. Writes are the system actor's alone — no admin grant: a row records what remote servers were told. Nothing destroys a row (never pruned). |
| `Federation.SeenSignature` | `record`, `expired`, `destroy` **only** | `record`, `destroy`, `expired`: `:federation` | The inbound replay-nonce store: `HttpSignature` records a verified signature, `SeenSignatureSweeper` counts and deletes expired rows. The plain `read` is refused to everyone, the system actor included — nothing needs to list nonces. No person has any path to this table. |
| `Experiments.Experiment` | `read`, `running`, `create`, `start`, `conclude` **only** | `read`, `running`: `:experiments`, `:operator` · `create`, `start`, `conclude`: `:operator` | Delivery reads the running set (`Experiments.system/0`, #1659) to decide which arm a page serves and whether a form submission or a later page view converts; the variant-write and `:start` guards read the parent and the running set. `mix kiln.experiment` is an operator at a shell on the host and creates, starts and concludes. `update`, `archive` and `destroy` are not admitted — narrowed inside the admin write policy with `forbid_unless action(...)`. Every read that backs an assignment, a start guard or a result passes `authorize_with: :error` (and `has_many :variants` sets `authorize_read_with :error`, since the option does not reach a relationship load), so a lost grant errors instead of answering "nothing is running". |
| `Experiments.Variant` | `read`, `create` **only** | `read`: `:experiments`, `:operator` · `create`: `:operator` | The arms delivery assigns between (loaded with the running set) and the `:start` guard counts; `mix kiln.experiment variant` adds one. Re-weighting or removing an arm stays an admin act. |
| `Experiments.VariantDay` | `read`, `record_impression`, `record_conversion` **only** | `read`: `:operator` · `record_impression`, `record_conversion`: `:experiments` | The per-variant daily counters. Delivery and the form-submission path write the two counters; `mix kiln.experiment show` reads them, failing closed (the results panel reads them as the viewing editor). `destroy` is not admitted — a system caller cannot erase a result. |
| `CMS.HistoryAnchor` | `create`, `for_content` **only** | `create`, `for_content`: `:governance` | The tamper-evidence chain (#1659): the publish pipeline mints a document's next anchor and `Governance.Chain` reads that document's anchors back to verify or extend them. The plain `read` is not admitted: no Ash read lists anchors across documents. Checkpoint minting does read every document's head, through raw SQL (`Checkpoint.current_heads/1`, `standing_at_witnessed_positions/2`) that no policy governs and that cannot be refused, by design: the head set a checkpoint signs must never be silently shortened. There is still no `update` or `destroy` action. The read's code interface defaults to `authorize_with: :error`: a refused read would filter to `[]`, which reads as "never anchored", so a lost grant raises instead. Version rows themselves stay `authorize?: false` with a written reason: they are the editorial history, and a standing system read over them is the `PointInTime` case #1402 refused. |
| `CMS.ChainCheckpoint` | `recent`, `unwitnessed`, `create`, `record_publication` **only** | `create`, `record_publication`, `recent`, `unwitnessed`: `:governance` | The org-wide witness (#666): `Governance.CheckpointWorker` mints a checkpoint, publishes it and records the receipt, and verification loads the checkpoint an entry names (`get_chain_checkpoint`, a `get_by` on `recent`, so the plain `read` is not admitted). Named action by action inside `policy always()` so a `destroy` added later is not admitted by default. Reads fail closed (their code interfaces default to `authorize_with: :error`): an empty `unwitnessed` would show an outage as healthy, and an empty `recent` would restart the chain at sequence 1. |
| `CMS.IpBlockRule` | `list`, `destroy`, `create` **only** | `list`: `:ip_block`, `:operator` · `destroy`: `:operator` · `create`: `:scanner_guard` | The per-org IP block list (#2242). The edge check (`Security.IpBlocklist`, on every request and socket connect) reads a site's rules as the `:ip_block` actor and caches them; `:operator` is `KilnCMS.Release.ip_blocks/1`, the way back in when an admin has blocked their own network (lists and removes, with a cache bust). `create` stays an admin act, except that the scanner guard (#2253, `Security.ScannerGuard`) adds a temporary rule for an address that racks up delivery 404s or probes bait paths: `:scanner_guard` may `create` and nothing else (it cannot list or remove), and `:operator` is admitted to `list` and `destroy` only. The guard counts its own automatic rules through the `:ip_block` read. A rule's `source` (`admin` or `scanner_guard`, #2810) is set on `create` from the actor by `Changes.SetIpBlockSource`, never from input, so a person cannot make a rule of their own silent; only the `:scanner_guard` actor's rules read `scanner_guard`, and their refusals raise no `blocked_ip` alert. The read passes `authorize_with: :error`: a refused read would otherwise come back as `[]`, be cached as "no rules", and read as healthy. A failed read fails open and is never cached. |
| `CMS.ChainCheckpointEntry` | `create`, `for_content`, `for_checkpoint` **only** | `create`, `for_content`, `for_checkpoint`: `:governance` | The per-document entries each checkpoint commits to, and verification's read of a document's strongest witnessed head. A refused `for_content` would read as "never witnessed", which is exactly what a truncation wants to look like, so it raises instead and the verdict floors to `:unverifiable`. |
| `CMS.Page`, `CMS.Post`, `CMS.Entry` (content) | `clear_reference_target`, `convert_custom_field`, `refresh_computed`, `reindex_search_text`, `resnapshot_media`, `set_embedding`, `set_published_version_id` and `sync_shared_fields` **only**, named inside the `action_type([:create, :update])` policy | `set_embedding`: `:search` · `set_published_version_id`: `:cms_bookkeeping` · `reindex_search_text`: `:firing` · `sync_shared_fields`: `:localization` · `refresh_computed`: `:computed_fields` · `resnapshot_media`: `:media` · `convert_custom_field`: `:field_conversion` · `clear_reference_target`: `:cms_bookkeeping` | `refresh_computed` (`Computed.DailyRefresh`) re-derives a published record's computed fields on the site's new day when a `today()` formula's value moved: no input (the date rides in the changeset context), versioned so the sync API sees it, no webhook, `updated_at` kept, and a compare-and-swap on the `lock_version` it read instead of the optimistic lock, so it never bumps an open editor's lock and loses to their save. Its read of the records is `authorize?: false`, like `Firing.Sweep`'s, for the reason given there. `resnapshot_media` (`mix kiln.media.resnapshot`) is built the same way: it re-takes each stored `:media` custom-field snapshot from the current library item (`Media.Snapshot`), resolving the items as the `:media` pipeline actor. `convert_custom_field` (`mix kiln.fields.convert`, `CMS.FieldConversion`) is the same shape again: it writes rows parsed from a JSON-in-text field into a `:group` field, the rows riding in the changeset context and coerced as an editor's save of the group would be; a pending working copy's held value is converted with it. Three system-only actions on denormalized columns: the fragment-expanded search text (`Firing.Engine.fire/2`), the document-level search vector (`Search.EmbeddingWorker`), and the pointer at the version a publish wrote (`Changes.RecordPublishedVersion` / `ClearPublishedVersion`, as `CMS.Bookkeeping.system/0`, #1659 — the publish may be the scheduler's). None accepts `:blocks` and all are ignored by PaperTrail. The fourth, `sync_shared_fields` (#1327, `I18n.SharedFields`), is a content write: it copies the `:shared` field values a person published on a document's default-locale variant into the other locale variants, so it is versioned and takes the optimistic lock. It accepts no input — the values ride in the changeset context — and nothing routes it. The grant sits inside the policy written for people, narrowed to those two actions by `forbid_unless action(...)` — see above for why that rather than a bypass. `clear_reference_target` (R5, `ContentLinks.TargetDelete`) is the other content write: purging a record takes it out of every referrer whose `:reference` field is set to clear on delete, one write per referrer from inside the purge's transaction, as `CMS.Bookkeeping.system/0` — the purge's consequence, not the purging admin's own edit, and the purge may be the nightly scheduler's. Versioned and locked like `sync_shared_fields`, with the target in the changeset context and nothing routing it. Keep the list short and every member system-only. Nothing else on the content resources admits the system actor: it holds no tier, so `EditableContentType` / `ReadableContentType` / `InAudience` all refuse it, and a system actor reads content only as an anonymous visitor would: published `:public` records through the public branch of the read policy, never a draft or a gated record. The row covers every content type built on `KilnCMS.CMS.Content`, including an overlay's own, since each carries the same grants; `KilnCMS.SystemActorScopeTest` holds them all to it. |
| `History.DocumentEvent` | `for_document`, `by_actor`, `old_snapshots`, `below_seq`, `append`, `anonymize_actor`, `purge`, `prune` **only** | `append`, `for_document`, `by_actor`, `old_snapshots`, `below_seq`, `anonymize_actor`, `purge`, `prune`: `:history` | The block-level event log (#1659). The History API appends an event with the next per-document sequence number, folds one document's events for time-travel, and GDPR erasure redacts one user's events (a bulk update authorizes its query as a read, hence `by_actor`). A save of a document of any content type (a page, a post, a generated type, an entry) appends what it changed in its own transaction (`Changes.RecordBlockEvents`), and a purge deletes the purged document's events in its own (`purge`, `Changes.DeleteBlockEvents`). The daily retention prune (`History.PruneWorker`, `History.prune/1`) reads each org's snapshots older than the window (`old_snapshots`), then one document's events below the newest of them (`below_seq`), and deletes those (`prune`). The plain `read` is not admitted: nothing lists the whole log. The content editor's Changes list (`History.changes/3`, and `replay/3` for its preview) reads one document's events through `for_document` too: for the record the page has already read as the signed-in user, under that user's org, and only for a reader of the type's editorial work (`EditorialReadScope.reader?/3`, the rule the document's version history follows); the document, its type and the org never come from an event. No person, admin included, may append, rewrite or delete an event. Every read fails closed (`authorize_with: :error`, `authorize_query_with: :error` on the erasure): a refused sequence read would hand out a number already taken, a refused fold would render an empty document, and a refused erasure would erase nothing and report success. |
| `Security.Event` | `record`, `by_actor`, `older_than`, `sign_in_from_ip`, `for_alert`, `alert_window`, `form_wrong_host_hold`, `form_check_unusable_since`, `anonymize_actor`, `prune` **only** | `record`, `by_actor`, `older_than`, `form_wrong_host_hold`, `form_check_unusable_since`, `anonymize_actor`, `prune`: `:security` · `sign_in_from_ip`: `:scanner_guard` · `for_alert`, `alert_window`: `:security_alerts` | The security audit log (#2241). The recorder appends an event as `Security.system/0`; GDPR erasure (`Security.anonymize_actor/1`) scrubs the events a user acted in or is the target of (a bulk update authorizes its query as a read, hence `by_actor`); retention (`Security.prune/1`) deletes events past their window in keyset chunks (hence `older_than`). `form_wrong_host_hold` is `KilnCMS.Forms.WrongHostHold`'s once-per-form check (#2503): whether a form already has its `form_entry_held_wrong_host` event. `form_check_unusable_since` is `KilnCMS.Challenge.UnusableSettings`' once-per-save check (#4017): whether a site already has a `form_check_unusable` event since its human-verification settings were last saved. `sign_in_from_ip` is the scanner guard's one read (#2253): it will not auto-block an address a person signed in from recently. `for_alert` and `alert_window` are the security alerts' (#2245, `Security.alerts_system/0`): the one event an alert names, and a closed window's events, re-classified to count its summary; the alert path can read the log but not write it. The plain `read` and `list` are not admitted: nothing system-side lists the log. No person, admin included, may record, rewrite or delete an event. Erasure and prune fail closed (`authorize_query_with: :error`, `authorize_with: :error`): a refused bulk query would match nothing and report success. |
| `Security.InstanceEvent` | `record`, `by_actor`, `older_than`, `anonymize_actor`, `prune` **only** | `record`, `by_actor`, `older_than`, `anonymize_actor`, `prune`: `:security` | The instance security log (#2541): events about the installation rather than a site (a canceled backup). Same grants as `Security.Event` for the recorder, erasure and retention (`Security.prune_instance/1`), with no tenant. The plain `read` and `list` are a platform admin's only (`PlatformAdmin`, the effective role, so a temporary platform grant reads the whole log until it expires); a site admin, the default site's included, is refused. No person, platform admin included, may record, rewrite or delete an event. Erasure and prune fail closed as on `Security.Event`. |
| `Security.PlatformAlertSettings` | `read` **only** | `read`: `:security_alerts` | Which platform alert kinds a platform admin turned off (#2245; today only `api_key_rate_limited` can be). The alert delivery (`Changes.DeliverAlert`, as `Security.alerts_system/0`) reads the one tenant-less row with `authorize_with: :error`; a refused or failed read is logged and treated as every kind on, the direction that still alerts. Narrowed inside the read policy with `forbid_unless action(:read)`. `save` stays a platform admin's (`PlatformAdmin`); a site admin, the default site's included, can neither read nor write it. |
| `Security.AlertDispatch` | `prune`, `undelivered_platform_notices`, `deliver_alert` **only** | `prune`, `undelivered_platform_notices`, `deliver_alert`: `:operator` | One security alert to deliver (#2245). `Security.AlertGate` claims a row in raw SQL inside the audit event's transaction, and the resource's AshOban triggers deliver it (`deliver_alert`, `deliver_summary`, `mark_failed` on exhausted attempts) under the AshOban interaction bypass. The scheduled prune deletes rows a day past their window; the actor is admitted so an operator or a test can run it by hand. The pre-rollback drain (#3509, `Security.PlatformNoticeDrain`, `KilnCMS.Release.drain_platform_notices/1`) reads `undelivered_platform_notices` with `authorize_with: :error` and runs `deliver_alert` on a row only while it is a `platform_notice`, not marked failed and less than a day old (the alert trigger's window): v1.13.0 cannot load such a row, so one left pending at a rollback is never sent. The delivery is the trigger's own action, locked and stamp-checked, so it never sends twice. No create action exists; the plain `read`, `deliver_summary`, `mark_failed` and `deliver_alert` on any other row are forbidden to everyone, admin included. |
| `Security.CrawlerSighting` | `prune` **only** | `prune`: `:operator` | When the 404 guard first saw a crawler claim from a client outside the engine's published list (#2852), one row per client and engine for the instance, the client stored only as an HMAC under a key derived from `SECRET_KEY_BASE` (#3501, `Keys.ClientDigest`). `Security.CrawlerSightingStore` records and reads a sighting in raw SQL on the request path of an anonymous client, so no action serves that path. The scheduled prune deletes lapsed sightings; the actor is admitted so an operator or a test can run it by hand. `read` is forbidden to everyone, admin included. |
| `Security.UpgradeRequest` | `slot_for_update`, `for_update`, `timed_out`, `expire`, `release`, `close` **only** | `slot_for_update`, `for_update`, `timed_out`, `expire`, `release`, `close`: `:upgrades` | One-button upgrades ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)): a platform admin's wish that the installation be upgraded. As `Security.upgrades_system/0`: a new request locks the row holding the one slot (`slot_for_update`) and expires it when its time ran out (`expire`), inside the request's transaction; `Security.UpgradeRequestSweepWorker` reads the rows past their time (`timed_out`) and expires them; a terminal `Security.UpgradeReport` locks the request it names (`for_update`) and closes it (`close`), inside the report's transaction. The first `revoke` of a `Security.UpdaterCredential` locks the slot's holder (`slot_for_update`) and, when that credential claimed it, ends it (`release`), inside the revoke's transaction. Every one of those reads passes `authorize_with: :error`, so a refused read refuses the request, fails the report or sweeps nothing, never "no open request". The actor is refused `read`, `list`, `open`, `request`, `cancel` and `claim`: asking and cancelling stay a platform admin's, so a person is on those events, and claiming stays the updater's. A separate subsystem from `:security`, so the code that moves a request cannot write, rewrite or prune the log. |
| `Security.UpdaterCredential` | `live_by_token_hash`, `live_by_id`, `touch_last_used` **only** | `live_by_token_hash`, `live_by_id`, `touch_last_used`: `:upgrades` | The updater's credential ([ADR 0121](decisions/0121-a-running-kiln-only-asks-for-an-upgrade-and-an-updater-outside-it-verifies-the-signed-release-and-swaps-the-image.md)). `KilnCMS.Security.UpdaterAuth`, called by `KilnCMSWeb.Plugs.UpdaterAuth` on the three `/api/updater` routes, looks a presented token up by its hash (`live_by_token_hash`, which answers only a credential that is neither revoked nor expired on the database's clock, without its hash) and notes that it was used (`touch_last_used`, a filtered atomic update that writes at most once a minute per credential). Both run as `Security.upgrades_system/0`, because the caller has no actor yet: the lookup is what makes one. `Security.UpgradeRequest` `:claim` asks the same judgement by id (`live_by_id`) once it holds the request's lock, also as `Security.upgrades_system/0` and with `authorize_with: :error`: the updater actor may not read credentials, its own included. The lookup passes `authorize_with: :error`, so a refused read raises and the request fails instead of reading as an unknown token. `mint`, `revoke`, `read` and `list` are a signed-in platform admin's. |
| `CMS.FeedSettings` | `read` **only** | `read`: `:feeds` | `KilnCMS.Feeds` resolves a site's syndication policy for anonymous feed readers (#1659). A refused read would be "no row", the operator config, cached for the TTL, which can turn full content on for a site that switched it off, so the read fails closed to `Feeds.unavailable/0`, uncached. Saving the row stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteCompliance` | `read` **only** | `read`: `:compliance` | `Compliance.Settings` resolves a site's claim-checking rules and publish gate for the editor panel and the publish path (#1659). Fails closed to `Settings.unavailable/0`, uncached, for the same reason as `FeedSettings`. Saving the row stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteAdminAllowlist` | `read`, `lapsed_pending`, `lapse_pending`, `operator_override` **only** | `read`: `:admin_allowlist`, `:operator` · `lapsed_pending`, `lapse_pending`: `:admin_allowlist` · `operator_override`: `:operator` | The admin allowlist (#2248). The gates (`Security.AdminAllowlist`, on every console and sign-in request, LiveView join and collab connect) read a site's list as the `:admin_allowlist` actor and cache it; the read passes `authorize_with: :error`, so a refused read is an infrastructure failure that fails closed (503, uncached) rather than reading as "no list". The save's audit change reads the previous list as the same actor, in the transaction, and so does the check whether the save narrows the list and must wait for confirmation (#2494), with the row locked. The lapse sweep (`Security.AdminAllowlistLapseWorker`, #3941) lists every site's pending lists whose 10 minutes are up (`lapsed_pending`, a sanctioned cross-site read) and clears each under its row's lock, recording the lapse (`lapse_pending`, which changes nothing on a list still waiting). `:operator` is `KilnCMS.Release.admin_allowlist/1`, the way back in when a list has locked the admins out: it lists, and runs `operator_override`, which can only add an entry to a list that is on or empty it, and records `admin_allowlist_overridden`. An org admin is refused `operator_override`; saving the list stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteSecondFactorPolicy` | `read`, `operator_override` **only** | `read`: `:accounts`, `:operator` · `operator_override`: `:operator` | The two-step sign-in requirement (#2247). `Accounts.TwoFactorRequirement` reads a site's policy as `:accounts` (cached; `authorize_with: :error`, so a refused read fails open, is logged and is not cached, rather than reading as "no row"), and a save's `Changes.StampSecondFactorRequirement` reads the row as it stood, in the transaction, to keep each tier's "required since" stamp. `:operator` is `KilnCMS.Release.second_factor_requirement_off/1`, the way back in when no administrator can pass the requirement: it reads the row and runs `operator_override`, which can only set the requirement to off, and records `second_factor_policy_changed` with `via: console`. An org admin is refused `operator_override`; saving the policy stays an admin act and needs the admin's own verified second factor. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SitePasswordPolicy` | `read`, `for_orgs`, `all_orgs` **only** | `read`, `for_orgs`, `all_orgs`: `:accounts` | The breached-password check (`Accounts.PasswordPolicy`, #2240) reads the site's off / warn / block stance while a registration, a reset or a first-run setup is under way, none of which has an admin actor. A refused read is `authorize_with: :error`, so it fails open to `warn` and is logged, rather than reading as "no row" and handing the decision to the operator default. `for_orgs` and `all_orgs` (#2408) are `multitenancy :bypass` reads of the rows of the sites an account administers (all sites for a platform admin), so a password is held to the strictest policy across them; a second policy admits them to the `:accounts` system actor alone, so a site admin cannot read another site's row through them. Saving the row stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteRegistration` | `read` **only** | `read`: `:registrations` | Registration approval (#2251). `Changes.QueueRegistration` reads whether a self-registration on this site waits for an admin (`Accounts.RegistrationPolicy`) while the registration is under way, which has no admin actor. `Changes.RefuseClosedRegistration` reads whether the site takes registrations at all (`registration_closed`) the same way, ahead of it in the same action, and `Changes.RefuseClosedConfirmation` reads it for each site an unconfirmed account signed up on while that account confirms, resets its password or follows a magic link; none of them has an actor. `Billing.Validations.RegistrationApproved` and `Billing.Entitlements` read it with the approval switch before a paid membership would give a first membership, and `Changes.RequeueExpiredRegistration` before a registration goes back on the waiting list. `SiteSso.Admission` reads the single sign-on switch and `registration_closed` the same way, and `Changes.RevokeLegacyTier` reads the default site's setting when a membership is removed (ADR 0118), counting a refused read as "requires approval". A refused read is `authorize_with: :error` and fails **closed**: the registration is refused with a retryable error and nothing is created, because "no approval needed" is the direction that lets an unreviewed account in, and "open" the one a closed site meant to prevent; a confirmation refused this way keeps its link. Saving the row stays an admin act, and changing `expire_unconfirmed_after_days` takes a **standing** one (#2515, `CMS.Validations.RegistrationExpiryStandingAdmin`): a temporary site or platform admin is refused a change to it on `save`, `update` and `destroy`, though they may save the other switches with it unchanged. Granted through `OrgSettings`' `system_actions:`. |
| `Accounts.OrgMembership` | `queue_registration`, `register_member`, `keep_removed`, `approve_registration_by_invitation`, `raise_role_by_invitation`, `expire_registration`, `registration_queue`, `requeue_expired_registration` **only** | `queue_registration`, `register_member`, `keep_removed`: `:registrations` · `approve_registration_by_invitation`, `raise_role_by_invitation`: `:invitations` · `expire_registration`, `registration_queue`, `requeue_expired_registration`: `:registration_expiry` | The registration's own write (#2251): `Changes.QueueRegistration` records the `:pending` membership inside the new account's create, and `SiteSso.Admission` for an account with no membership on the site, new or existing, that its own single sign-on admits while the site's `approval_for_site_sso` is on (#2514, ADR 0118); neither has an actor of its own. No person may queue one — the platform-admin bypass forbids this action, so the system-only policy decides it for an admin too. `register_member` (ADR 0118) is the same write from the same two callers on a site where nobody waits: an `:active` `:viewer` row with no audiences, recorded as `member_registered`. It is its own action rather than `create` so that no person can reach it and the log doesn't call a sign-up a grant. `keep_removed` (ADR 0118) is `Changes.RevokeLegacyTier`, inside the removal of an account's last membership while the default site requires approval (or its setting can't be read): it leaves a `:rejected` `:viewer` row on the site the person was removed from, so that the removal doesn't make them an unreviewed viewer on the default site. It runs as the system because the admin's own act is the removal, which is authorized on its own; the platform-admin bypass forbids both actions. `approve_registration_by_invitation` (#2514) is `Invitations.grant_membership/4` honouring an accepted invitation over a waiting or rejected registration on its site; a rejected one only when the invitation was sent after the rejection, or whenever it was sent when the site's expiry made the rejection (#2515). `raise_role_by_invitation` (#2452) is the same accept over an active membership below the invited tier: it raises the standing tier, judged on the locked row, and never lowers it (an equal or higher tier is refused before any write). For an invitation no standing platform admin sent it passes `self_registered_only?`, and the action then refuses a row whose `self_registered` is no longer true: one an admin has decided about (ADR 0118). `expire_registration` (#2515) is `Registrations.ExpiryWorker` turning away a registration still unconfirmed after the site's `expire_unconfirmed_after_days`: it always keeps the account, mails nobody, re-checks under the account's lock that the applicant is still unconfirmed, and records `registration_rejected` with `expired: true`; the platform-admin bypass forbids it, so no person may call it. `registration_queue` is the same worker listing one site's waiting rows. `requeue_expired_registration` puts a row the expiry turned away back to `:pending` when the applicant confirms through the confirmation link (`Changes.AnnouncePendingRegistration`, `:confirm_new_user` only); the applicant may also run it on their own row from `/account`, and the platform-admin bypass forbids it, so no admin re-queues another person's row. It undoes only the expiry's rejection (`expired_at` set), never an admin's. Every other membership write stays a platform admin's, and approving or rejecting under Registrations is a standing admin of the row's own org. |
| `Accounts.Invitation` | `retire` **only** | `retire`: `:invitations` | A membership change superseding a pending invitation (#2452): when a platform admin changes the tier or custom role of the person it names on its site, or removes them, `Changes.RetirePendingInvitation` retires it inside that write's transaction, locked before the membership row, so an older link cannot undo the decision. `Invitations.AddOrInvite` retires the same way the invitation a direct add of the address supersedes (#2575). Recorded as `invitation_revoked` in the site's log, with the admin who made the change as the actor. Declared above the platform-admin bypass as well as in the closing policy, so no person may call it; an admin withdraws an invitation with `revoke`. |
| `Accounts.Passkey` | `for_user`, `forget_on_takeover`, `forget_on_second_factor_reset` **only** | `forget_on_takeover`: `:account_takeover` · `for_user`: `:account_takeover`, `:second_factor_reset` · `forget_on_second_factor_reset`: `:second_factor_reset` | Accepting an invitation over an unconfirmed account (#2453), or finishing a password reset on one (#2594): `Changes.ForgetPriorCredentials` lists the passkeys whoever registered the address first enrolled and removes each, inside that write's transaction, recording `passkey_removed` with no actor. `forget_on_takeover` is declared above the platform-admin bypass, so no person, an admin included, may call it; an owner or an admin removes a passkey with `destroy`. The read fails closed (`authorize_with: :error`): a refused read would leave every passkey in place. A standing platform admin resetting a person's two-step sign-in (#2536, `User` `:reset_second_factor`, `Changes.ResetSecondFactor`) lists that person's passkeys with `for_user` and removes each with `forget_on_second_factor_reset`, as `:second_factor_reset`, inside the reset's transaction; that action is declared above the platform-admin bypass too, records nothing itself and mails nobody (the reset records one `second_factor_reset` and sends one mail). |
| `Accounts.UserIdentity` | `for_user`, `forget_on_takeover` **only** | `for_user`, `forget_on_takeover`: `:account_takeover` | The same takeover (#2453), for identity-provider links. No shipped path links one to an unconfirmed account; the takeover removes any it finds all the same. Every other action stays AshAuthentication's own. |
| `Accounts.ApiKey` | `for_user`, `revoke` **only** | `for_user`, `revoke`: `:account_takeover` | The same takeover (#2453): an admin may have minted a key for the unconfirmed account, so each live one is revoked through `revoke`, which records `api_key_revoked` with no actor. Minting, listing and revoking stay a platform admin's otherwise. |
| `Accounts.User` | `anonymize`, `reset_second_factor_from_server`, `known_device_stamp` **only** | `anonymize`: `:registrations` · `reset_second_factor_from_server`: `:release_second_factor_reset` · `known_device_stamp`: `:known_device` | Erasing an unconfirmed, rejected registration (#2514). When a site's `SiteRegistration.rejected_accounts` is `:erase_unconfirmed` and a standing admin of that site rejects with `erase: true`, `Changes.EraseRejectedAccount` erases the applicant inside the rejection's transaction; the deciding admin may be a site admin, who may not erase accounts, so it runs as `SystemActor.new(:registrations)`. The policy admits the subsystem; `Changes.GuardRegistrationErasure` on the action holds it to the one erasure: the context must name a membership of that account that this transaction has just rejected (`:rejected`, its `decided_at`, `created_account`), the account's row is re-locked `FOR UPDATE`, and `Registrations.Erasure.check/1` must pass (never confirmed, nothing but that application). Anything else is refused and the account is untouched. Every other erasure stays a platform admin's. `reset_second_factor_from_server` (#3844) is `KilnCMS.Release.reset_second_factor/2`, the operator at a shell on the host resetting an account's two-step sign-in, the only way to reset a platform admin's: its policy is the first in the block, above every bypass, and admits that subsystem and no one else, so no person (a platform admin included) can run it, and the subsystem appears in no other policy. The passkeys it removes go through `Passkey`'s grants for `:second_factor_reset`, as the console's reset does. `known_device_stamp` is `KilnCMS.Accounts.KnownDevice` checking a known-device cookie on the sign-in page, before anyone has signed in: it reads one account's id, address, password hash, second-factor enrolment and erasure times. The policy admits that subsystem for any id, in the read policy, the action's own policy and the address's field policy; that it reads only an account whose address the cookie already names is enforced in `KnownDevice`, which makes the read only after an entry matches the address typed. |
| `CMS.SiteSessionPolicy` | `read` **only** | `read`: `:accounts` | The idle timeout (`Accounts.IdleTimeout`, #2246) reads the site's timeouts and its "sign out everyone" watermark on signed-in requests and LiveView mounts, none of which has an admin actor. A refused read is `authorize_with: :error`, so it fails open (no timeout, no watermark), is logged and is not cached, rather than reading as "no row". Saving the row and `sign_out_all` stay admin acts. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteBotBudgets` | `read` **only** | `read`: `:bot_budgets` | The delivery rate limiter (`BotBudgets`, #2243) reads a site's per-class ceilings while answering an anonymous public request, which has no admin actor. A refused read is `authorize_with: :error`, so it is logged and answered with the operator's values (never wider than the operator allowed), reused for 20 seconds, rather than cached for five minutes as "no row". Browser requests never read it. Saving the row stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteChallengeSettings` | `read` **only** | `read`: `:challenge` | A site's own human-verification provider and keys for its public forms (#2505). `Challenge.SiteSettings` reads the row while drawing a form's widget or checking a submission, usually an anonymous visitor's. A refused or failed read is `authorize_with: :error`: it is logged, not cached, and holds the site's form entries for review, rather than reading as "no row" and handing the forms to the operator's keys. Saving the row stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteSecurityLog` | `read` **only** | `read`: `:security` | `Security.PruneWorker` reads each site's security-log retention window (#2241) through `Security.retention_days/1`, with no admin actor. A refused or failed read answers `0` (keep everything) and is logged, so a lost grant never deletes on a window nobody confirmed. `CMS.Changes.RecordSecurityLogRetentionChange` reads the row as it stands, locked, as the same actor inside a save, to compare the old window with the new one; a refused or failed read fails the save. Saving the row stays an admin act, and no actor, an admin included, can save a window below the operator's minimum (`Validations.SecurityLogRetentionFloor`). Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SiteSecurityAlerts` | `read` **only** | `read`: `:security_alerts` | A site's security alert settings (#2245): which site kinds are off, the bell and email, full addresses. `Security.Alerts.settings_for/1` reads them when an alert is delivered, and the failed-sign-in tally reads them (cached) to decide whether to count. Both read with `authorize_with: :error`; a refused or failed read is logged and answered with every kind on (failed sign-ins included), bell and email on and addresses masked (`Alerts.unreadable_settings/0`), and the tally counts. `Validations.SecurityAlertKinds` reads the stored row as the same actor on `:save`, so only kinds a write adds are checked. Saving stays an admin act. Granted through `OrgSettings`' `system_actions:`. |
| `CMS.SearchSynonym` | `read` **only** | `read`: `:search` | `Search.Synonyms` reads a site's synonym rules for every search, usually an anonymous visitor's (A7). Fails closed (`authorize_with: :error`): a refused read raises rather than caching "no synonyms" for the TTL. Writing a rule stays an editor's; deleting one an admin's. |
| `Analytics.SearchQuery` | `record` **only** | `record`: `:search` | `Search.record_query/3` counts a search, usually an anonymous visitor's (#1659). No person may record one (an admin still can, through the admin bypass above the policy), and the system may not read or purge the counters; the nightly purge is the AshOban trigger's own. |

Legend: ✅ allowed · ❌ forbidden · 🔎 allowed but row-filtered (reads return only the rows the policy permits, never an error) · ⚙️ system-only (`authorize?: false`).

## Content — `Page`, `Post`, `Entry` (`KilnCMS.CMS.Content` macro)

`Entry` is the dynamic-content-type resource; it is generated from the same
macro and so carries an identical policy stack. Everything below applies to all
three, and to any content type a downstream project defines.

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `search`, `by_slug`, …) | ✅ all | ✅ all | 🔎 published + audience | 🔎 published + `:public` |
| `create`, `update` | ✅ | ✅ | ❌ | ❌ |
| `submit_for_review` | ✅ | ✅ | ❌ | ❌ |
| `unarchive` | ✅ | ✅ | ❌ | ❌ |
| `restore_version` | ✅ | ✅ | ❌ | ❌ |
| `publish`, `publish_scheduled` | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| `unpublish`, `unpublish_scheduled` | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| `archive` (from any state), `archive_scheduled` | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| any action changing `scheduled_at` | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| an update changing `unpublish_at` on a record that is published or has `scheduled_at` set | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| an update changing `expiry_action` on a record that is published or has `scheduled_at` set | ✅ | ⚙️ when the site lets editors publish | ❌ | ❌ |
| `return_to_draft` | ✅ | ❌ | ❌ | ❌ |
| `reindex_search_text`, `set_embedding`, `set_next_occurrence` | ✅ | ❌ | ❌ | ❌ |
| `destroy` (soft-delete), `purge` (hard) | ✅ | ❌ | ❌ | ❌ |
| `sweep_untitled` (soft-delete), `purge_expired` (hard) | ✅ | ❌ | ❌ | ❌ |
| `trashed` (read), `restore` (untrash) | ✅ | ❌ | ❌ | ❌ |

The three derived-column writes are the system's own (search text, embedding,
next occurrence); an admin passes only through the admin bypass. They take their
one argument and no content field. The three `*_scheduled` actions take no
content field either.

`publish_scheduled`, `unpublish_scheduled` and `archive_scheduled` are run by
the **system** AshOban scheduler, allowed via
`bypass AshOban.Checks.AshObanInteraction`; no person is checked when they
fire. Each writes only while the record still matches its trigger's condition
(#2746), so a person who acts on the record as the job fires is not
overwritten. A direct call, which the policy rows above admit, gets the same
check: on a record that isn't due yet it fails with a `StaleRecord` and
changes nothing; see
[Content lifecycles](content-lifecycles.md#expiry-one-timestamp-three-outcomes).

`purge_expired` and `sweep_untitled` are the nightly trash purge's and the
untitled-draft sweep's own actions (#3132), run by the same scheduler under the
same bypass and with the same check. No API key may run them, an admin's
`:read_write` key included.

⚙️ **Editors can publish, per site.** `SiteEditorialSettings.editors_can_publish`
(`Checks.EditorMayPublish`) lets an org's editors publish directly. `/setup`
asks a new site, and admins change it under **Team → Publishing**. It defaults
to off, so an upgraded site keeps admin approval until an admin turns it on. A
read failure also answers "off" (`KilnCMS.CMS.EditorialSettings`). The
content-type scope still applies: an editor limited to some types can publish
only those.

Setting, moving or clearing `scheduled_at` takes the same permission as
`publish`, because the scheduler publishes that date through its bypass with
nobody checked at go-live.

Taking content down takes the same permission as putting it up (#2134).
`unpublish` and `archive` sit in the `publish` policy; `archive` is gated from
every state, so an editor on a site where only admins publish cannot archive
their own draft. `unarchive` lands on draft and stays editor-level, as does
`publish_changes` ([The working copy](working-copy.md)). The content list's bulk
**Publish changes** is narrower than the action it runs: it is offered to, and
checked again for, only those who may `publish` on the site
(`KilnCMS.CMS.BulkPublishChanges.may_publish?/2`), and each record then goes
through its own `publish_changes` policy as that person. `unpublish_at` and
`expiry_action` are gated the same way, but only on an update of a record that
is published or has `scheduled_at` set, as the row was read before the update
(`Checks.LiveOrScheduled`): on such a record they are a takedown the scheduler
runs through its bypass. The update also writes only a row still in the
`state` and at the `lock_version` it was read with
(`Changes.StateUnchangedSinceRead` and the optimistic lock), so the rule can't
be judged on a record that has since gone live or been scheduled: that update
fails with a `StaleRecord` and changes nothing, whoever sends it. On an unscheduled draft, or a create, they do nothing
until someone with publish rights publishes or schedules the record, so an
editor may write them there. Sending the value a record already has is not a
change and is allowed. The two fields have a policy each, because
`changing_attributes([a, b])` matches only when both change. The reasoning is
in [ADR 0051](decisions/0051-taking-content-down-needs-the-same-approval-as-putting-it-up.md),
and the steps for each route are in [Take content down](take-content-down.md).

**Placing a document reads trashed ancestors without authorization** (#3378).
The `trashed` row above stays admin-only, but a trashed document still counts
toward the content tree's depth cap, so `KilnCMS.CMS.Validations.ContentPlacement`
(on `move`, and on any write that changes `parent_id`) makes one exception to
reading as the caller: an ancestor *above the direct parent* that the caller's
read does not return is looked up through `trashed`, unauthorized, in the
writer's own org, for its `id` and `parent_id` only; the walk then carries on
from its parent as the caller. The subtree height counts trashed children the
same way. A live ancestor the caller cannot read still raises `Forbidden`, and
a trashed direct parent is still refused. The editor's parent picker
(`KilnCMS.CMS.ContentTree.candidate_parents/3`) and the structure page read the
type's trashed `id`/`parent_id` the same way, to offer exactly those placements;
they show no trashed row's title. One more walk reads a trashed ancestor the
same way and also reads its `slug`: `KilnCMS.CMS.Slugs` derives a document's
`[ancestors]` path through it, so the path keeps the trashed segment, as
`ContentTree.chain/3` already does for its descendants.

A dynamic entry can only be placed under an entry of the **same type** (#3891). All
types share the `entries` table, so the walk is filtered to the entry's own
`type_definition_id` as well as its org: an entry of another type is refused as
"is not a <type> in this site", whether or not the caller can read it. An
unreadable parent of the same type is still `Forbidden`. The check runs on a
placement. A change of type is refused while the entry has a parent or children
(#4028, `KilnCMS.CMS.Changes.HoldEntryType`), live or in the trash. That check
reads without authorization, in the entry's own org, whether such a row exists. It
runs after the write is authorized, and its message says neither how many there
are nor what they are called.

**Over MCP, `update` refuses a published record** (#3347). This is a
validation on `update`, not a policy row: `KilnCMS.CMS.Validations.McpDraftOnly`
refuses the write when the request came through `/mcp` (the
`kiln_surface: :mcp` context `KilnCMSWeb.Plugs.McpSurface` sets) and the row
read is `:published`, whoever the actor is, admins included. The same
validation, on `create` and `update`, refuses an `/mcp` write that sets,
moves or clears `scheduled_at`, and refuses an `/mcp` `update` of a row that
has a `scheduled_at` or is pending in a content release that is `:scheduled`
or `:publishing`, or in a state this release of Kiln does not know
(`KilnCMS.CMS.Checks.LiveOrScheduled.live_scheduled_or_released?/2`;
a `:failed` release does not count). Being a validation, the `OrgAdmin` rule
does not skip it. The MCP tools
`save_page_working_copy`, `save_post_working_copy` and
`save_entry_working_copy` run `save_working_copy` instead, which holds the
edit in the record's working copy until a person publishes it, and refuse a
record that is not published
(`KilnCMS.CMS.Validations.McpWorkingCopyPublished`, #4070); it is an update,
so the `create`, `update` row above decides who may call it. JSON:API `PATCH`,
GraphQL and in-context editing still `update` a published record directly. See
[MCP](mcp.md) and [The working copy](working-copy.md).

## Version history — `Page.Version`, `Post.Version`, `Entry.Version` (`KilnCMS.CMS.VersionPolicies`)

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `history`) | ✅ | ✅ (types in read scope) | own drafts, `draft_write` key only | ❌ |
| `create`, `update`, `destroy` | ✅* | ❌ | ❌ | ❌ |

\* `forbid_if always()` blocks manual create/update/destroy for every non-admin
role; the admin `bypass` technically permits it, but in practice versions are
written only by AshPaperTrail as a side effect of content actions
(`authorize?: false`).

`history` is one document's versions, newest first, and is what the `/mcp`
`read_*_versions` tools read ([MCP](mcp.md#version-history)). Both read actions
share the `action_type(:read)` policy and `MaskVersionFields`. Below editor
(the `draft_write` key on its own drafts), that preparation keeps only the
public custom fields in `changes`, under the names they had when the version was
written, removes unreadable reference snapshots, and blanks `user_id` unless it
is the key owner's own. A version of an entry that has changed type is judged by
the type it had then, for a field-restricted editor too.

## Editorial discussions and tasks

`Comment` and `Task` (`KilnCMS.CMS.Comment`, `KilnCMS.CMS.Task`). Neither is
exposed through JSON:API, GraphQL or MCP; the content editor,
`/editor/tasks`, the calendar, the overview and the notifiers are their
callers.

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| `Comment` read (every read action) | ✅ | 🔎 types in read scope | ❌ | ❌ |
| `Comment` `add`, `resolve`, `unresolve` | ✅ | 🔎 types in read scope | ❌ | ❌ |
| `Task` read (every read action) | ✅ | 🔎 types in read scope | ❌ | ❌ |
| `Task` `assign`, `update`, `complete`, `reopen`, `mark_overdue_notified` | ✅ | 🔎 types in read scope | ❌ | ❌ |

🔎 **Types in read scope** is the editorial read scope applied to the row's
own `content_type` (`Checks.EditorialAnchorReadable`, deciding through
`KilnCMS.CMS.EditorialReadScope`): every type when the editor's effective
`readable_types` is empty, otherwise the types in it plus every type an
explicit `editable_types` entry names. A built-in type is its own group; an
admin-defined type, archived or not, is in the `entry` group; a name the site
doesn't know passes only an unrestricted scope. It is decided by type, not by
document state, so a published page's discussion is refused to an editor
scoped to posts even though the page itself is readable. On reads and updates
it is a row filter (`content_type in ^names`); on a create it is decided from
the changeset's `content_type`, so `CMS.can_add_comment?/3` and
`CMS.can_assign_task?/3` answer the same as the write.

The assignee is vetted too, whoever writes: `Validations.AssigneeIsEditor`
(an editor or admin on the site) and `Validations.AssigneeReadsContentType`
(their read scope covers the task's type; on `assign`, and on `update` only
when `assignee_id` changes, so a narrowed scope doesn't block a due-date
change). The refusal is a field error on `assignee_id`, "can't open tasks on
this content type".

## Taxonomy — `Category`, `Tag`, `TagGroup`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `by_slug`) | ✅ | ✅ | ✅ | ✅ |
| `create` | ✅ | ✅ | ❌ | ❌ |
| `update` | ✅† | ✅† | ❌ | ❌ |
| `destroy` | ✅ | ❌ | ❌ | ❌ |

† Over `/mcp`, only with a read + write API key minted with
[Live writes](mcp.md#live-writes): `forbid_if
KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites`, placed above the `OrgAdmin`
rule, so it holds for a key on an admin account too. It also keeps
`update_tag` and `update_category` out of `tools/list` for any other key.
JSON:API, GraphQL, the console and signed-in sessions are not affected.

A create or update made with any API key records `api_key_live_write` in the
security log, in the write's transaction
([security-events.md](security-events.md#api-key-live-writes)).

Taxonomy is world-readable because published content references it on the public
/ headless frontends.

Destroying a `TagGroup` does not destroy its tags — `tags.tag_group_id` is
nilified, so they fall back to "Ungrouped" in the editor's picker.

## Join tables — `Tagging`, `ContentLink`, `RelatedLink`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| `Tagging` read | ✅ | ✅ | ✅ | ✅ |
| `ContentLink` read (`read`, `backlinks`, `references_from`) | ✅ | ✅ | both ends readable | both ends readable |
| `RelatedLink` read | ✅ | ✅ | both ends readable | both ends readable |
| `ContentLink` `create_link`, `update_link` | ✅† | ✅† | ❌ | ❌ |
| other `create`, `update`, `destroy` | ✅ | ✅ | ❌ | ❌ |

† Over `/mcp`, only with a read + write API key minted with
[Live writes](mcp.md#live-writes): `forbid_if
KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites` on `create_link` and
`update_link`, above the `OrgAdmin` rule, so a key on an admin account is
held to it too, and `create_content_link` / `update_content_link` are not
listed for any other key. Elsewhere the payload-link route's own rules
decide. `create_link`, `update_link` and `destroy_link` made with any API key
record `api_key_live_write` in the write's transaction.

`Tagging` read is open so published content can load its tags; linking and
unlinking is an editing action. `Tagging` has no domain code interface (it is
managed through `manage_relationship` on the content resources).

A `ContentLink` names two documents, so since 1.1 (#1594) a reader below
editor sees one only when they may read **both** its source and its target
(`Checks.LinkEndsReadable`, which re-reads the ends under the reader's own
authorization, the way `Checks.DocumentReadable` does for artifacts). It used
to be world-readable, which let a published page's `incoming_links` name the
drafts linking to it.

`RelatedLink` (#2025) is not a table of its own: it is `content_links`'
curated `kind: :related` rows, read through a base filter, as the join of
every `related_<type>s` relationship and of its write side `curated_<type>s`.
Its policies are `ContentLink`'s for people. The join read Ash runs behind
those relationships is admitted as such (`Checks.ThroughRelatedJoin`): it
never returns a row, and the related records are filtered by their own
policy. The one system actor it admits is field-level localization's copy
of a shared related list (#1859), in "The system actor" above; the same
copy links a shared tag set through `Tagging`.

## Media — `MediaItem`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read | ✅ | ✅ | ✅ | ✅ |
| `create`, `update` | ✅ | ✅ | ❌ | ❌ |
| `destroy` (soft), `purge` (hard, trashed items only) | ✅ | ❌ | ❌ | ❌ |
| `trashed` (read), `restore` (untrash, trashed items only) | ✅ | ❌ | ❌ | ❌ |
| `purge_quarantined` (the pipeline's hard delete) | ❌ | ❌ | ❌ | ❌ |
| `request_derivation`, `complete_derivation`, `record_poster`, `record_derivation_attempt`, `abandon_derivation`, `derivation_due`, `derivation_given_up` (the pipeline's outstanding derivation) | ❌ | ❌ | ❌ | ❌ |
| `record_strip_attempt`, `count_strip_attempt`, `excuse_strip_attempt`, `strip_due` (a held upload's strip attempts) | ❌ | ❌ | ❌ | ❌ |
| `note_public_copies` (the pipeline's note of a restricted file's earlier public copies) | ❌ | ❌ | ❌ | ❌ |

Media is world-readable because published content embeds it (featured images,
inline assets).

The alt-text publish gate (`Validations.MediaAltText`) reads the `decorative`
flag as the **system actor**, through the plain `read` only (#1659); see
[The system actor](#the-system-actor).

The pipeline's own actions — `record_processing`, `release_quarantine`,
`adopt_into_image_backend`, the cross-site `quarantine_expired` scan,
`purge_quarantined`, the outstanding-derivation actions (#3295) and a held
upload's strip attempts (#3990) — are not
an editor's. The first three are admin (bypass) or system actor only.
`quarantine_expired`, `purge_quarantined`, the outstanding-derivation actions
and the strip attempts are the system actor's alone, refused to admins too by policies above
the admin bypass. `purge_quarantined` (#2610) is how the A/V strip and the
quarantine reaper hard-delete an upload that was never trashed, and it takes only a row
that is still quarantined. An admin deletes through the trash: `purge` takes
only a trashed item, quarantined or not, and the system actor may not run it.
See "The system actor" above.

The routes that serve a media item's **bytes** — `/media/:id/download`,
`/media/:id/stream` and the on-the-fly transforms at `/media/:id/t/:ops` — all
read the row through this policy under the request's session actor
(`MediaDownloadController.readable_item/2`), so a gated item is a 404 on every
one of them to anyone without its audience, and a quarantined item is a 404 to
everyone. The transform route additionally refuses out-of-bounds parameters
(an off-allowlist size or a bad signature) before it reads anything.

## Webhooks — `WebhookEndpoint`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read, `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ |

Endpoint configuration is admin-only. The delivery pipeline reads endpoints and
keeps their health counters as the **system actor** (see
[The system actor](#the-system-actor)); it cannot create, edit or delete one.

When an endpoint's first delivery in a row exhausts its retries, and again
when it is auto-disabled, `KilnCMS.Webhooks.HealthNotice` tells the site's
admins (a standing platform admin, or an active admin membership on the site,
not erased). It reads the site as `Accounts.system/0` with
`authorize_with: :error` and writes each admin a bell notice; nothing about it
is a person's write. The email that goes with the notice is muted by
`User.notify_on_webhook_failure` (default `true`), which sits in `User`'s
field policy beside the other `notify_on_*` flags (read by the account holder
or a platform admin) and is written through `:update_notification_prefs`.
Unlike the security alert mute, a platform admin may change it on another
account. **Your settings** offers the switch only to an account that
administers a site.

## Mail settings — `Mail.Settings`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read, `init`, `generate_dkim`, `rotate_dkim`, `configure_key_source`, `set_server_ip`, `record_verification` | ✅ | ❌ | ❌ | ❌ |
| `trust_dkim` | ❌ (a shell on the server only) | ❌ | ❌ | ❌ |

Instance-wide mail/DKIM configuration (`/editor/mail`) is admin-only. The
delivery pipeline resolves the DKIM key as the **system actor**
(`KilnCMS.Mail.dkim_config/0`), as does the lazy singleton creation
(`ensure_settings!/0`); both are admitted for `read` and `init` only. `trust_dkim`
accepts a key Kiln can't confirm, named by its id. It admits only the
`:release_provenance_keys` system actor (`KilnCMS.Release.trust_dkim_key/1`).

## Provenance settings — `Provenance.Settings`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read, `generate` | ✅ | ❌ | ❌ | ❌ |
| `trust` | ❌ (a shell on the server only) | ❌ | ❌ | ❌ |

The instance's generated content-signing key (#1929) is platform-admin-only,
for the same reason as `Mail.Settings`: the row is tenant-less. `/setup`
generates it as the admin it has just created, and the overview's "served
unsigned" strip offers the same action to a platform admin. There is no destroy,
and no action replaces the key: one that signed manifests stays in place. The one
update, `trust`, accepts a stored key Kiln refuses, named by its id. It admits only the
`:release_provenance_keys` system actor
(`KilnCMS.Release.trust_provenance_rsa_key/1`), so an administrator's account alone
can't have a key accepted. Signing
reads the row as the system (`authorize?: false` via
`KilnCMS.Provenance.stored_key/0`), as the billing checkout reads its
credentials.

## Provenance signing keys — `Provenance.SigningKey`

| Action | platform admin | site admin (not platform admin) | editor | viewer | anonymous |
|--------|:-----:|:-----:|:------:|:------:|:---------:|
| read, `generate` | ✅ | ❌ | ❌ | ❌ | ❌ |
| `rotate`, `forget` | ✅ (never with an API key) | ❌ | ❌ | ❌ | ❌ |

The stored ML-DSA-65 content-signing keys (#3829) are platform-admin-only, for
the same reason as `Provenance.Settings`: the rows are tenant-less. `/setup` and
the console overview's button run `generate` as the admin at the screen. The
background job `KilnCMS.Provenance.GenerateMlDsaKeyWorker` runs it as the system
(`authorize?: false`), because a job has no actor. It takes no input, and it fails
while another key of the same algorithm is active, so it never replaces an active
key. Signing and verification read the rows as the system (`authorize?: false` via
`KilnCMS.Provenance.MlDsaKey` and `KilnCMS.Provenance.StoredKeys`).

`rotate` is a create: it makes a new key, retires the active one whose row
`replaced_id` names and erases that one's private half, in one transaction. `forget`
is the only destroy: it deletes a retired row whose public half opens with none of the
configured secrets, and refuses any other. A platform admin runs both from **Content
signing** (`/editor/content-signing`), and an operator from a shell on the server, as
the `:release_provenance_keys` system actor
([The system actor](#the-system-actor)). Both write their event to the instance
security log in the same transaction
([security-events.md](security-events.md#provenance-signing-keys)). There is no
`update`, and no action that only retires a key, because that would leave nothing
signing. No API reaches any of these actions. While the console shares an origin with
several organizations' sites, a platform admin may only read, and the shell still works
([code-injection.md](code-injection.md)).

## Billing settings — `Billing.Settings`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read, `init`, `store_secret`, `configure_key_source`, `record_verification`, `clear_credentials` | ✅ | ❌ | ❌ | ❌ |

Instance-wide payment-provider credentials (`/editor/billing`) are
platform-admin-only — deliberately **not** per-org, for the same reason as
`Mail.Settings`: the row is tenant-less, so an org-admin check would resolve
against the default org. The checkout path and webhook receiver read the row as
the **system** (`authorize?: false` via `KilnCMS.Billing.get_settings/0`), as
does the lazy singleton creation (`ensure_settings!/0`, reached from the admin
page and from `verify_credentials/1`, which pre-checks its actor against this
policy before doing anything).

## Billing webhook events — `Billing.WebhookEvent`

| Action | platform admin | site admin (not platform admin) | editor | viewer | anonymous | System actor |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ❌ | `:billing` |
| `recent`, `by_event_id`, `purgeable` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `receive` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ (the receiver, `authorize?: false`) |
| `claim`, `mark_processed`, `mark_ignored`, `mark_failed` | ❌ | ❌ | ❌ | ❌ | ❌ | `:billing` |
| `redrive`, `give_up` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ (⚙️ AshOban triggers) |
| `destroy` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |

One row per verified provider event. Tenant-less, so reads gate on the global
role (`Accounts.Checks.PlatformAdmin`), never `OrgAdmin`. Every write is closed
to every person, platform admin included. The receiver records an event with
no actor (a webhook has none; the provider's signature is the grant), the
webhook worker claims and settles it as `Billing.system/0`, and the sweeper's
`redrive` and `give_up` (#3159) run only from their AshOban triggers, under the
`AshObanInteraction` bypass, so nobody can re-enqueue an event or mark one
given up by hand ([memberships.md](memberships.md#the-webhook-sweeper)). Not exposed
through GraphQL, JSON:API or MCP.

## Backup history — `Backups.Run`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read`, `history`, `running`, `by_stamp` | ✅ | ❌ | ❌ | ❌ | ❌ | `read`, `running`, `by_stamp` only |
| `interrupted_imports` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `start`, `skip`, `record_progress`, `finish`, `fail`, `record_interrupted`, `resume`, `note_resume_refused`, `begin_resend`, `record_resend`, `import`, `register_found`, `rescan`, `mark_pruned`, `reevaluate_interrupted` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `cancel` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `cancel_resume` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `cancel_resend` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `check_download`, `download` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `rescan` (also the `:backups` system actor) | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

One row per backup attempt (`/editor/backups`, "History"). Instance-wide and
tenant-less, so the gate is the global role (`Accounts.Checks.PlatformAdmin`),
**never** `OrgAdmin`, which would resolve a tenant-less subject to the default
org. People can only read, except that a platform admin may `cancel` a
running backup (#2218), `cancel_resume` a resume of it that is waiting to
start (#2816) or `cancel_resend` a running re-send (#2949), all audited as
`backup_canceled`; every other write is the backup pipeline's
(`Backups.system/0`), named action by action. A platform admin may also
download a run's local files (part of #2225): `check_download` and `download`
are generic actions that write no run, and `download` records
`backup_downloaded` in the instance log before any byte is sent. `rescan`
(#3838) looks for sets that aren't in history, for a platform admin or the
server's command line; it records `backup_rescanned`, is refused while the
console shares an origin, and the rows it finds are written as the system
actor, through `import` and `register_found`. There is no
`destroy` action until history deletion lands (#2225). Not exposed through GraphQL,
JSON:API or MCP. The reasoning is in [ADR 0033](decisions/0033-backup-history-is-rows-only-the-backup-pipeline-writes-and-the-files-stay-the-truth.md).

**Backup reports (#2229).** No action is added. `Run.last_failed_at` (when
the run last ended `failed`) is in no action's `accept` list: only
`Run.Changes.AfterOutcome` sets it, with `force_change_attribute`, on a
write that leaves the run `failed`, and that change runs on the pipeline's
and the platform admin's terminal writes above. The same change inserts the
report job (`Backups.ReportWorker`) in the write's own transaction
([ADR 0094](decisions/0094-a-backup-report-is-enqueued-in-the-runs-terminal-write.md)).
The workers read the run back as `Backups.system/0` through the existing
`read` grant, with `authorize_with: :error`, so a refused read fails the job
and is never taken for a deleted run. Recipients are
`Accounts.Scoping.platform_admins/0`, and the mail job re-checks each one
when it sends (`Accounts.Scoping.platform_admin?/1`, which reads
`RoleGrant.effective_role/1` on the account as read now). Who is emailed is
`User.notify_on_backup`, which sits in `User`'s field policy beside the
other `notify_on_*` flags (read by the account holder or a platform admin)
and is written through `:update_notification_prefs`; like the security
alert mute, `Validations.OwnSecurityAlertMute` (`fields:
[:notify_on_security_alert, :notify_on_backup]`) refuses a change to it by
anyone but the account holder, platform admin included. The bell rows are
written and refreshed through `Notification`'s actor-less `notify` and
`refresh` (see "In-app notifications" below).

## Backup lock — `Backups.Lock`, `Backups.NodeBeat`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `Lock` `read`, `request` | ✅ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `Lock` `ensure`, `hold`, `move`, `mark_executing`, `finishing`, `clear`, `queue_waiting`, `fold`, `request_scheduled`, `reclaim_stale` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `NodeBeat` `read`, `live`, `beat`, `prune` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |

The step chain's lock and the nodes' heartbeats (#2218). Instance-wide and
tenant-less, gated on the global role. A platform admin asks for a backup
(`request`, which writes the row as the system actor) and sees what is in
flight; the row itself is written only by the pipeline. The reasoning is in
[ADR 0038](decisions/0038-a-backup-asked-for-while-one-runs-queues-and-only-like-folds-into-like.md) (one lock that
queues), [ADR 0039](decisions/0039-a-backup-steps-node-is-judged-by-a-heartbeat-on-the-database-clock-and-a-superseded-step-is-fenced.md) (the
heartbeats) and [ADR 0045](decisions/0045-a-backup-run-write-never-shares-the-lock-transaction-except-cancel.md)
(why History writes stay out of the lock's transaction).

## Backup notices — `Backups.Notice`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read`, `report`, `clear` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |

Backup problems an operator must hear about (#2487, #2931), one row per kind
and place: retention skipped or stopped part-way (shown on the Backups page
and Home), and a held backup deleted outside the app (shown on the Backups
page and the Schedule tab). Instance-wide and tenant-less. System-only, like
`NodeBeat`: the backup pipeline writes the rows (`KilnCMS.Backups.Notices`)
and `Backups.status/0` reads them, both as `Backups.system/0`, the reads with
`authorize_with: :error`. A platform admin sees them only through the pages
that call `status/0`, which check `platform_admin?` first; every person,
platform admin included, is refused the resource itself. Not exposed through
GraphQL, JSON:API or MCP. Why a row of its own:
[ADR 0066](decisions/0066-an-operator-facing-backup-problem-is-a-notice-row-not-a-run-log-line-or-a-security-event.md).

## Backup schedules — `Backups.Schedule`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read` | ✅ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `claim_window`, `refuse_window`, `note_deferred` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `record_ping` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |

In-app backup schedules (part of #2219). Instance-wide and tenant-less, gated
on the global role (`Accounts.Checks.PlatformAdmin`), never `OrgAdmin`, so
`create`, `update` and `destroy` are refused while the console shares an
origin ([above](#platform-admin-power-while-the-console-shares-an-origin)). A
platform admin manages schedules, each change audited in the instance security
log (`backup_schedule_created`, `backup_schedule_changed`,
`backup_schedule_deleted`); `create` and `update` accept the keep fields
(`keep_count`, `keep_days`, #2219) and the ping URL (`ping_url`, #2229,
whose change is audited by name only), but none of the window fields, the
last-ping fields or `baseline_at`. Retention reads every schedule, paused ones included, as the
`:backups` system actor with `authorize_with: :error`, so a refused read
deletes nothing. The window writes are the
scheduler's (`Backups.system/0`), so no person can mark a window claimed,
refused or waiting. `record_ping` is `Backups.PingWorker`'s, as the same
system actor, so no person can mark a check as pinged. Not exposed through GraphQL, JSON:API or MCP. Why a
claimed window is never asked for again is argued in
[ADR 0044](decisions/0044-a-schedule-sets-the-alarm-threshold-only-while-it-can-run-and-a-claimed-window-is-never-retried.md).

## Backup destinations — `Backups.DestinationConfig`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read`, `enabled` | ✅ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `create`, `update`, `reorder`, `destroy`, `adopt_directories` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `record_test_result`, `record_host_key_refused` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `trust_host_key` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

Where in-app backups copy their files besides `BACKUP_DIR` and
`BACKUP_RCLONE_REMOTE` (#2220). Instance-wide and tenant-less, gated on the
global role (`Accounts.Checks.PlatformAdmin`), never `OrgAdmin`: a destination
receives every site's data. A platform admin manages destinations, each write
audited in the instance security log (`backup_destination_created`,
`backup_destination_changed`, `backup_destination_deleted`,
`backup_destination_adoptions_changed`), with no setting's value or secret in
the metadata. `adopt_directories` changes only which other backup
directories' backups retention on the destination may delete. The credentials are vault-encrypted
(`secrets_encrypted`, `sensitive?`, never writable or read back). The **Test**
button (`Backups.test_destination/2`) reads the row as the admin, so anyone
else is refused before any file or network I/O, and records the outcome as
the `:backups` system actor (`backup_destination_tested`, the admin as its
actor). An SFTP destination's trusted host key (`host_key`, #2222) is set
only by `trust_host_key`, a platform admin's alone and never the `:backups`
system actor's, so nothing automatic can decide which server a backup
trusts; it is audited as `backup_destination_host_key_trusted` with the key
it replaced, and refused as stale when the stored key changed since the
admin's check. **Check host key** (`Backups.scan_destination_host_key/2`)
reads the row as the admin and asks `can_trust_backup_destination_host_key?`
before any network I/O, and sends the server no credential. A contact
refused for another key stamps `host_key_refused_at` through
`record_host_key_refused`, the `:backups` system actor's alone (with the
time of the refusal, never earlier than one already stored), which
changes no trust and sends nothing anywhere
([ADR 0079](decisions/0079-an-sftp-destinations-host-key-is-trusted-once-by-a-platform-admin-and-a-changed-key-fails-the-destination.md)).
Not exposed through GraphQL, JSON:API or MCP.

## Backup holds — `Backups.OperationHold`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `held_stamps`, `for_stamp`, `open_holds`, `by_id`, `by_operation` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `org_holds` | as an admin of the site | ❌ | ✅ (that site only) | ❌ | ❌ | ❌ |
| `open`, `adopt_chain`, `resolve`, `fail_backup`, `record_keep`, `start_operation`, `succeed`, `fail_operation`, `abandon`, `refuse` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `release` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

A backup taken before a risky editor operation, held out of retention until
the operation succeeds, the hold is abandoned (nothing claimed it, or its
job refused it before the operation started: `refuse`, from `ready` only), or
a platform admin releases it (#2228). Instance-wide and tenant-less, gated on the
global role (`Accounts.Checks.PlatformAdmin`), never `OrgAdmin`. A platform
admin reads the holds (the Backups page) and releases a failed operation's
hold (`release`, from `operation_failed`
only), audited as `backup_hold_released` in the instance log in the same
transaction, so a release that can't be recorded is rolled back. Every
other write is the backup pipeline's (`Backups.system/0`), action by action.
`org_holds` is the editor's own read: an admin of the organization the
`organization_id` argument names (`Accounts.Checks.AdminOfMembershipOrg`, the
effective tier, never the request's tenant) sees that site's holds, the
id, status, stamp and operation only. There is no `destroy`. Not exposed through
GraphQL, JSON:API or MCP. The reasoning is in
[ADR 0099](decisions/0099-a-pre-operation-backup-is-held-by-a-row-and-a-token-owned-keep.md).

<a id="backup-uploads"></a>

## Resumable backup uploads — `Backups.Upload`

| Action | platform admin | editor | org admin (not platform admin) | viewer | anonymous | `:backups` system actor |
|--------|:-----:|:------:|:-----:|:------:|:---------:|:-----:|
| `read`, `open_for`, `owed` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `open`, `claim`, `save_checkpoint`, `note_error`, `complete`, `abandon`, `mark_aborted`, `purge` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |

The uploads a resumable destination adapter has under way (part of #2223),
one open row per file and destination. Instance-wide and tenant-less.
System-only, like `Notice`: `KilnCMS.Backups.Uploads` reads and writes every
row as `Backups.system/0`, the reads with `authorize_with: :error`, and
every person is refused the resource, platform admin included. No page
shows it. A row's `checkpoint` is the adapter's own state (an upload id, the
parts it has sent), never a secret, and not a public attribute.

The policy is only half the guard. The write actions also filter on the
row's owner, so the system actor can't use them to move ownership backward:
`claim` takes a row only for a step at least as new as its owner (a later
Oban job, or the same job at an attempt no smaller); `save_checkpoint`,
`note_error` and `complete` write only for the owner while the row is
`open`; `abandon` and `mark_aborted` write only from the status and owner
the caller read. A write that matches no row fails as stale, which the
pipeline reads as "superseded", so a step that lost its lease can't
overwrite the progress of the step that took over. `purge` deletes closed
rows, and a deleted destination's rows, older than the cutoff it is given.
Not exposed through GraphQL, JSON:API or MCP. The reasoning is in
[ADR 0068](decisions/0068-a-resumable-backup-upload-is-recorded-by-the-installation-that-started-it-and-only-it-aborts-it.md).

## Bounce suppression — `Mail.SuppressedRecipient`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read, `suppress`, `destroy` | ✅ | ❌ | ❌ | ❌ |
| `forget_erased` (erasure: delete the erased account's address, #3036) | ❌ | ❌ | ❌ | ⚙️ actor-less only |

Managed from `/editor/mail` (admin-only). The delivery pipeline writes
suppressions on a hard bounce and consults them before queuing as the
**system actor** (`read` and `suppress` only; a refused lookup fails closed and
the recipient is not mailed). The newsletter, workflow and task mail workers
consult them the same way when they send (#3036); a refused lookup fails the
job, which retries. As with reads elsewhere, a non-admin read is
filtered to nothing rather than erroring, so the list never leaks.

`forget_erased` is erasure's step (`KilnCMS.Mail.forget_suppressions/2`, run
inside `User.:anonymize`). It takes the address as a required `email`
argument and filters on it in the action, so it deletes that address's rows
and no others, whatever query it is given. It is gated `forbid_if
actor_present()` + `authorize_if always()`, like `Notification.notify`: the
platform admin and the mail system actor are refused it too, and an admin
removes one row with `destroy`. The other policy names its actions (`read`,
`suppress`, `destroy`) rather than `always()`, so `forget_erased` answers to
its own policy alone and an action added later matches no policy and is
refused. Why erasure drops the rows:
[ADR 0091](decisions/0091-erasure-drops-the-erased-address-from-the-suppression-lists.md).

## Custom fields — `FieldDefinition`

| Action | admin | editor | viewer | anonymous | system |
|--------|:-----:|:------:|:------:|:---------:|:------:|
| read (`read`, `for_type`, `for_definition`) | ✅ | ✅ | ❌ | ❌ | ✅ |
| `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |

Defining the schema (fields per content type) is admin-only; editors read
definitions so the content editor can render the inputs. Firing reads them to
turn `custom_fields` values into JSON-LD, as `%KilnCMS.SystemActor{}` (#1402 —
`KilnCMS.Firing.CustomFields`); the `ApplyCustomFields` write change still
reads them with `authorize?: false`.

`FieldSection` (`lib/kiln_cms/cms/field_section.ex`, #2280), how each section
of a type's custom fields is laid out in the content editor:

| Action | admin | editor | viewer | anonymous | system |
|--------|:-----:|:------:|:------:|:---------:|:------:|
| read (`read`, `for_type`, `for_definition`) | ✅ | ✅ | ❌ | ❌ | ✅ `:schema_export` |
| `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |

It follows `FieldDefinition`: laying out a type's fields is admin-only (the
**Sections of** panel at `/editor/fields`, the field sync import), and editors
read the layout as themselves so the content editor can render tabs and
fieldsets. The schema export reads it as the system actor, `:schema_export`
only, to report `x-kiln-section-display`. Scoped by `org_id` like a field
definition; there is no JSON:API, GraphQL or MCP route. The create refuses a
section no top-level field of the type is in (#3061), after the policy, so an
editor still gets `Forbidden`. The boot sweep that deletes layouts older
releases left without a field (`KilnCMS.CMS.SectionLayoutSweep`, #3060) runs
with `authorize?: false`: an operator job with no actor, scoped to one owner
and site per read and delete.

## Analytics — `ContentView`, `ContentViewDay`, `SearchQuery`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`top`, `in_window`, `zero_result`) | ✅ | ✅ | ❌ | ❌ |
| `record` | ⚙️ | ⚙️ | ⚙️ | ⚙️ |

`record` is `forbid_if always()` for every role — view/search counts are written
only by the **system** delivery path (`authorize?: false`). Reading aggregates is
editor/admin only (privacy-first: no per-user data is stored anyway).
`SearchQuery`'s `record` is written as a system actor instead (#1659), admitted
by name; see [The system actor](#the-system-actor).

## Accounts — `User`, `Token`

`User` (`lib/kiln_cms/accounts/user.ex`):

| Action | admin | editor / viewer (self) | editor / viewer (other) | anonymous |
|--------|:-----:|:----------------------:|:-----------------------:|:---------:|
| read | ✅ all | 🔎 own record | 🔎 filtered out | ❌ |
| `change_password` | ✅ | ✅ (own) | ❌ | ❌ |
| `manage_access`, `grant_temporary_role`, `send_password_reset` | ✅ | ❌ | ❌ | ❌ |
| `approve_restore_hold` | ✅ standing admin only; refuses an erased account | ❌ | ❌ | ❌ |
| `lift_sign_in_pause` | ✅ standing admin only; refuses an erased account and one that is not a member of the site in the action context | ❌ | ❌ | ❌ |
| `reset_second_factor` | ✅ standing admin only, with their own second factor; refuses their own account, an erased one, a platform admin's (standing or temporary, #3844), one that is not a member of the site in the action context, and one with nothing to reset | ❌ | ❌ | ❌ |
| `reset_second_factor_from_server` | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:release_second_factor_reset`; `KilnCMS.Release.reset_second_factor/2`) |
| `restore_held_accounts` (read) | ✅ (admin bypass only) | ❌ | ❌ | ❌ |
| `known_device_stamp` (read) | ✅ (admin bypass only) | ❌ | ❌ | ❌ (⚙️ system actor, `:known_device`; `KilnCMS.Accounts.KnownDevice`, on the sign-in page) |
| `anonymize` | ✅ | ❌ | ❌ | ❌ (⚙️ system actor, `:registrations`, guarded) |
| `expire_role_grant` | ✅ | ❌ | ❌ | ❌ (⚙️ AshOban sweep) |
| auth flows (sign-in, register, reset) | ✅ | ✅ | ✅ | ✅ (AshAuthentication bypass) |

Auth flows refuse an account held after a database restore
(`KilnCMS.Accounts.RestoreHold`) at every door: each sign-in read, the stored
session token, SSO, a site's single sign-on, reset and magic-link mail, an
invitation's accept, and every update that could set a password. Its token
loads fail too, because `:get_by_subject` filters held accounts out.

`:approve_restore_hold` carries `Validations.StandingAdminOnly`, like
`:manage_access`. It confers access, so it is deliberately **not** in
`ConsoleOrigin.power_reducing/0`, and it is refused while the console shares
an origin. `:restore_held_accounts` is `forbid_if always()` for everyone, so
only the admin bypass admits it, the same as `:legacy_audience_accounts`.

`:lift_sign_in_pause` (#2511) is in the same `PlatformAdmin` policy. It is a
generic action, which has no validation hook, so its run
(`KilnCMS.Accounts.AdminSignInUnlock`) refuses a temporary admin itself, with
the same reason: it takes the per-account bound on password guessing off an
account. It also refuses an erased account and an account that is not a
member of the site in the action context, so its `sign_in_pause_lifted`
event lands in the log of a site the account belongs to. Like
`:approve_restore_hold`, it is refused while the console shares an origin.

`:reset_second_factor` (#2536) is in the same `PlatformAdmin` policy and
carries `Validations.StandingAdminOnly`: it strips an account's second
factor, so a temporary grant must not be able to. The admin proves their own
second factor (`CMS.Changes.SaverVerifiedSecondFactor`, as removing a
passkey does), and `Changes.ResetSecondFactor` refuses, on the locked row,
the admin's own account (Settings is the way, where turning the app off asks
for a code), an erased account, an account that is not a member of the site
in the action context, and one with no factor. It opens the account to
whoever next proves its password, so it is **not** in
`ConsoleOrigin.power_reducing/0` and is refused while the console shares an
origin.

Since #3844 it also refuses, on the same locked row, a **platform admin's**
account: a standing admin, or one with a live temporary platform grant
(`Errors.PlatformAdminTarget`). One admin session, stolen or left open, must
not open another admin account to whoever knows its password. That reset is
`:reset_second_factor_from_server`, run by `KilnCMS.Release.reset_second_factor/2`
through `bin/kiln_cms rpc` as the `:release_second_factor_reset` system actor:
shell access to the host is the gate. Its policy is the first in the block,
above every bypass, so no person reaches it. It records `second_factor_reset`
with `via: release` in the log of every site the account belongs to and in
the instance log, mails the owner, and writes a platform notice that every
platform admin gets by email and in the bell; a notice that cannot be written
rolls the reset back.

"admin" throughout this section is `KilnCMS.Accounts.Checks.PlatformAdmin`: the
**effective** platform role, which counts a temporary admin grant only until it
expires — re-checked at authorization, so a long-lived LiveView or GraphQL
socket's actor stops authorizing the moment its grant runs out.
`:manage_access` and `:grant_temporary_role` additionally carry
`Validations.StandingAdminOnly`: a *temporary* admin passes the policy but cannot
confer or extend a tier. Both also refuse an **erased** account with
`Errors.AccountErased` (#3010), granting or revoking alike, so a platform admin
passes the policy and is still refused. `Changes.LockAccount` takes the
account's row `FOR KEY SHARE`; it is declared resource-wide so it runs after
`Changes.GuardLastAdmin` on `:manage_access`, which keeps a demotion of an
admin to the order erasing an admin takes: bootstrap lock, then users row. The `:legacy_audience_accounts` read leaves erased accounts
out.

Field policy: the `role` field is visible only to **admins or the user
themselves**; other readers see the record without `role`. `granted_role` and
`granted_role_expires_at` are `public? false` and so reach no API surface at all —
field policies cover only public fields, which is why they are not listed beside
`role` there. Nothing copies a grant into `role` on read, so the `role` a reader
is allowed to see is always the standing one.

The three admin levers above are the account console's
([`account-administration.md`](account-administration.md)). Six are refused for
everyone, admins included:

| Action | Why nobody may call it |
|---|---|
| `:sign_in_with_passkey` | Mints a session token; only the verified WebAuthn ceremony reaches it (`authorize?: false`), and the preparation refuses any actor-carrying call — so not even an admin can mint a token for another account |
| `:sync_billing_audiences` | Entitlements are recomputed by `KilnCMS.Billing.Entitlements` alone; the change module refuses an actor-carrying call, so no authorized path grants an audience by hand |
| `:register_with_invitation`, `:accept_invitation_with_password` | Accepting a site invitation (#2135): the first creates a confirmed account, the second sets a new password over an unconfirmed one, revokes its tokens, and forgets every other credential it held (#2453): its two-step verification and recovery codes, passkeys, identity-provider links, push devices and API keys, as the account-takeover system actor. The emailed token is the credential, so only `KilnCMSWeb.InviteLive` calls them (`authorize?: false`), and `Changes.AcceptInvitation` refuses any actor-carrying call, since the admin bypass would pass `forbid_if always()`. Neither checks `:registration_enabled`, nor a site's `registration_closed`: an invite-only or closed site is where invitations are how accounts arrive |
| `:take_over_by_magic_link` | A magic-link sign-in to an unconfirmed account (#2594): confirms it, replaces its password with a random one, clears its display name, revokes every token but the link, and forgets every other credential it held, as an invitation's takeover does. Only `Preparations.ClaimUnconfirmedAccount` on `:sign_in_with_magic_link` calls it (`authorize?: false`), and `Changes.ClaimUnconfirmedAccount` refuses any actor-carrying call, since the admin bypass would pass `forbid_if always()`. `Changes.RefuseClosedConfirmation` refuses it while a site the account signed up on has closed registration, and the sign-in fails with it |
| `:request_sign_in_unlock`, `:redeem_sign_in_unlock` | The emailed link that lifts a sign-in pause (#2250): the first mails a link to a paused account, if there is one, and the second clears the account's sign-in counter. An anonymous request and the emailed token are the only ways in, so only `KilnCMSWeb.SignInUnlockController` calls them, and `KilnCMS.Accounts.RecoveryRequest` (`POST /api/auth/recovery`, #2511) calls the request (`authorize?: false`, the request host's site in `context:`), and `SignInUnlockAction` refuses any actor-carrying call, since the admin bypass would pass `forbid_if always()`. No signed-in person, an operator included, can mint or spend a link. See [Lift a sign-in pause by email](account-administration.md#lift-a-sign-in-pause-by-email) |

A site that closed registration (`SiteRegistration.registration_closed`)
narrows four anonymous `User` actions by a change rather than a policy: none
of them has an actor for a policy to judge, and the refusal has to carry a
reason (`Errors.RegistrationRefused`, `:closed`, or `:settings_unavailable`
when the setting could not be read).

| Action | Refused when | By |
|---|---|---|
| `:register_with_password` | the site the sign-up is made on (its tenant; the default site when there is none) is closed | `Changes.RefuseClosedRegistration` |
| `:confirm_new_user` | the account is unconfirmed and a site it signed up on is closed | `Changes.RefuseClosedConfirmation` |
| `:reset_password_with_token` | the same; a confirmed account's reset is never refused | `Changes.RefuseClosedConfirmation` |
| `:take_over_by_magic_link` (so `:sign_in_with_magic_link` to an unconfirmed account) | the same | `Changes.RefuseClosedConfirmation` |

"A site it signed up on" is one where the account holds a membership its own
sign-up wrote and no admin has let in since: a `self_registered` row, or a
`created_account` row whose status is not `:active`. A row an admin wrote,
approved or changed does not count, and an account with memberships but no
such row is not refused. An account with no memberships at all is the
default site's to decide. The request's host decides nothing.
`OrgMembership` `:requeue_expired_registration` is refused the same way while
the row's site is closed, and a paid membership `:start` for an account with
no tier there (`Billing.Validations.RegistrationApproved`).
`:register_with_invitation`, `:accept_invitation_with_password`,
`:register_with_sso` and `:take_over_by_sso` do not check the switch. See
[Close registration on a site](account-administration.md#close-registration-on-a-site).

`NotLastAdmin` sits on `:manage_access` and `:anonymize` as a **validation**, not
a policy: admins bypass `User`'s policies wholesale, so a `forbid_if` would never
fire, and the refusal has to carry a sentence. It requires one other standing
admin who can sign in: not erased and not held after a restore.

**Demo mode** (`KILN_DEMO_RESET=confirm`) narrows the self-service column:
`change_password` and the TOTP actions (`setup_totp`, `confirm_totp`,
`disable_totp`, `regenerate_totp_recovery_codes`) refuse every non-admin actor
with `DemoAccountLocked`, as do `Passkey.register` and `Passkey.destroy` below.
Every visitor to a demo is the same shared account. See
[`demo-mode.md`](demo-mode.md#7-credentials-for-the-shared-account).

`Token` — every AshAuthentication action is gated to the AshAuthentication
interaction bypass, and the nightly expunge trigger to the AshOban one. There are
no caller-facing token actions.

That includes the revocation a password change or reset runs (#734):
`KilnCMS.Accounts.Changes.RevokeAllTokens` reaches `User.log_out_everywhere` →
`Token.revoke_all_stored_for_subject` through `AshAuthentication.Strategy.action/4`,
which marks the call as AshAuthentication's own, so both resources' interaction
bypasses admit it — no `authorize?: false`, and no system-actor grant. That
matters for the anonymous half: `:reset_password_with_token` has no actor at
all, only the emailed reset token its validation checks.

Three actions are ours rather than AshAuthentication's, and all three are
`forbid_if always()` — no actor may reach any of them:

| Action | What it is for |
|---|---|
| `:spend_jti` | Records a redeemed headless two-factor blob (#743) |
| `:hold_for_second_factor` | Parks a first-factor token while a code is owed (#742) |
| `:release_second_factor_hold` | Returns it to use once the code lands (#742) |

`KilnCMS.Accounts.PendingSignIn` calls all three with `authorize?: false`,
because the whole point of both steps is that the caller has **not** finished
signing in — there is no actor to authorize. **The headless single-use guarantee
and the #742 hold both depend on that flag**, so a change that tightens
`authorize?` handling has to keep these calls working.

The domain names them (`spend_pending_sign_in`, `hold_first_factor_token`,
`release_first_factor_token`) plus `get_stored_token_by_jti`, a by-jti `:read`. A
name is not an opening here: no policy matches `:read` either, so every one of
them is refused without the `authorize?: false` only that module passes.

**Your own sessions (#1823).** The settings page's session list adds three
self-service actions, all scoped by `KilnCMS.Accounts.Checks.OwnsToken` — a
filter check matching rows whose `subject` is the actor's own. A row of another
account is filtered out rather than refused, so a jti naming someone else's
session lists nothing and revokes nothing. There is no admin bypass: an admin
signs another account out with *Sign out everywhere* on the Accounts page.

| Action | Who | What it is for |
|---|---|---|
| `:own_sessions` | the token's owner | The account's usable `"user"` rows — the list |
| `:own_tokens` | the token's owner | Every row it owns; the read the revocation's bulk update runs through |
| `:revoke_own_session` | the token's owner | Flips a `"user"`, `"remember_me"` or held row to `"revocation"` |

Two more are bookkeeping and `forbid_if always()`, like the three above:
`:record_sign_in` (the browser a session signed in from and its remember-me
cookie's jti, by `KilnCMSWeb.Plugs.SessionTracking`) and `:record_session_use`
(`last_used_at`, at most every five minutes, from a signed-in mount).
`KilnCMS.Accounts.Sessions` calls both with `authorize?: false`, keyed by the jti
in the signed session.

**Idle timeout and "sign out everyone" (#2246, #2491).** Eight more, all
`forbid_if always()` in the same policy as the two above, so no actor reaches
any of them, an admin included. Each is called with `authorize?: false` only by
the module named, after the action that calls it authorized its caller:

| Action | Called by | What it is for |
|---|---|---|
| `:session_activity` | `Accounts.IdleTimeout` | A by-jti read of one row, with its idle time by the database clock |
| `:bind_session_to_site` | `Accounts.Sessions` | Stamps `org_id` on a session or remember-me row of the named account. Never moves a row bound to another site, and never binds one older than the site's last "sign out everyone" |
| `:expire_idle_session` | `Accounts.IdleTimeout` | Revokes an idle session and its remember-me row (`revoked_reason: "idle"`); the idle test is repeated in the UPDATE |
| `:revoke_stale_session` | `Accounts.IdleTimeout` | Revokes a row bound to no site that predates the site's watermark, when it is next used there (`revoked_reason: "admin_sign_out_all"`) |
| `:lock_org_sessions` (read) | `Accounts.Sessions.revoke_org/2`, from `SiteSessionPolicy` `:sign_out_all` | Locks `FOR UPDATE`, in jti order, the rows `:revoke_org_session` is about to revoke (same filter), and says which were sessions |
| `:revoke_org_session` | `Accounts.Sessions.revoke_org/2`, from `SiteSessionPolicy` `:sign_out_all` | Revokes every session, remember-me and two-factor hold row bound to one site, minus the kept jtis |
| `:lock_all_sessions` (read) | `Accounts.Sessions.revoke_everywhere/1`, from `Accounts.InstanceSessions` `:sign_out_everyone` | Locks `FOR UPDATE`, in jti order, the rows `:revoke_all_sessions` is about to revoke (same filter), and says which were sessions |
| `:revoke_all_sessions` | `Accounts.Sessions.revoke_everywhere/1`, from `Accounts.InstanceSessions` `:sign_out_everyone` | Revokes every unexpired session (browser or headless app token), remember-me and two-factor hold row on every site and on none, minus the kept jtis (`revoked_reason: "instance_sign_out_all"`) |

Every write is keyed by a jti read from the signed session cookie (or a
remember-me cookie whose signature was verified first) and also filtered on the
account's `subject`, so a jti naming another account's row changes nothing.
`:record_sign_in` and `:record_session_use` now take the site too, and the
second also bumps the remember-me row and never touches a row bound to another
site.

## Platform accounts — `Organization`, `OrgMembership`, `Role`, `ApiKey`, `Passkey`, `UserIdentity`

These five resources gate on the **platform** role
(`actor_attribute_equals(:role, :admin)`), not on `OrgAdmin` — they are the
tenant registry and the credentials that sit above any one tenant, so "admin"
here means platform admin.

`Organization` — no `destroy` action exists; organizations are deliberately not
deletable.

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `by_slug`, `by_custom_domain`) | ✅ all | 🔎 own memberships | 🔎 own memberships | ❌ |
| `create`, `update` | ✅ | ❌ | ❌ | ❌ |

The system actor may use the plain `read` only (#1659, see
[The system actor](#the-system-actor)).

`OrgMembership`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_user`, `for_org`) | ✅ all | 🔎 own rows | 🔎 own rows | ❌ |
| `create`, `update`, `destroy`, `grant_temporary_role` | ✅ | ❌ | ❌ | ❌ |
| `expire_role_grant` | ✅ | ❌ | ❌ | ❌ (⚙️ AshOban sweep) |
| `change_audiences` | ✅ (standing platform admin) | ❌ | ❌ | ❌ |
| `registration_queue` | ✅ (platform, or an admin of the row's org) | ❌ | ❌ | ❌ (⚙️ system actor, `:registration_expiry`) |
| `approve_registration`, `reject_registration` | ✅ (a standing platform admin, or a standing admin of the row's org; not by a temporary grant, #2515) | ❌ | ❌ | ❌ |
| `queue_registration`, `register_member`, `keep_removed` | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:registrations`) |
| `expire_registration` | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:registration_expiry`) |
| `requeue_expired_registration` (#2515) | 🔎 own row only (the bypass forbids it) | 🔎 own row | 🔎 own row | ❌ (⚙️ system actor, `:registration_expiry`) |
| `approve_registration_by_invitation` | ✅ (platform, a direct add) | ❌ | ❌ | ❌ (⚙️ system actor, `:invitations`) |
| `raise_role_by_invitation` | ✅ (platform) | ❌ | ❌ | ❌ (⚙️ system actor, `:invitations`) |
| `erase` | ❌ | ❌ | ❌ | ❌ (⚙️ erasure, `authorize?: false`) |

`erase` (#2774) is erasure's own write: it drops the row's tier to `:viewer`
and clears its temporary tier and audiences, leaving the row, its status, its
scopes and its custom role. It is forbidden inside the platform-admin bypass
and by the write policy, so no actor, a platform admin included, may call it;
only `Changes.AnonymizeUser` and `Accounts.ErasureBackfill` do, with
`authorize?: false`. It records no role-change event.

`change_audiences` (#3394) is the console audiences panel's save: it adds and
removes the audiences named in its `add` and `remove` arguments on the row as
it stands, re-read under its `FOR UPDATE` lock after the account's row, so a
write committed since the page rendered is kept. Like every membership write it
is a platform admin's alone: the write policy forbids it to everyone else,
site admins and system actors included, and `Validations.StandingAdminOnly`
refuses a temporary platform admin. The session eviction it causes is sent
after the commit. Billing's recompute (`KilnCMS.Billing.Entitlements`) still
writes with `update`, `authorize?: false`, but reads the account's memberships
`FOR UPDATE` first, so it and this action take turns on a row rather than
writing over each other.

`self_registered` (ADR 0118) is a private column no action accepts.
`register_member` sets it, and `update` clears it when it changes the tier,
custom role, type scopes or field grants (not the audiences alone, which
billing writes too); so do `grant_temporary_role` and
`raise_role_by_invitation`. While it is set, an invitation from anyone may
raise the row; afterwards only one from a standing platform admin.

**An erased account's membership is closed to every grant** (#2774).
`Changes.LockAccount` runs first on `update`, `change_audiences` and `grant_temporary_role`, as it
already did on every create: it takes the account's row `FOR KEY SHARE` and
refuses the write with `Errors.AccountErased` when the account is erased, so a
platform admin passes the policy and is still refused. `destroy` is not
refused: removing an erased member's row works as for anyone. Independently of
the rows, `Scoping` gives an erased account no tier and no audiences on any
org and leaves it off every roster (`users_with_tier/2`), so a row an earlier
release left granting still decides nothing.

Registration approval (#2251): `for_org` returns `:active` rows only, so a
registration awaiting approval is on no roster. The three registration actions
are decided by `Checks.AdminOfMembershipOrg` — an admin of the org the **row**
names (the `organization_id` argument, for the queue read), never the request's
host — so another site's admin is refused whichever host they ask from. Each
policy names its actions rather than an `action_type`, so neither the self-only
read nor the blanket write refusal applies to them. A temporary platform admin
passes the bypass and is refused by `StandingAdminOnly`, as on every other
membership write.

Deciding takes a **standing** admin (#2515): `approve_registration` and
`reject_registration` use the check with `standing?: true`, which counts an
`:active` membership whose own `role` is `:admin`
(`Scoping.standing_membership_tier/2`) or a standing platform admin, never a
live temporary grant on either. A temporary site admin may still read the
queue. On these two actions `StandingAdminOnly` takes `site_admin_passes?:
true`: a temporary platform admin who is also a standing admin of the row's
site is admitted, since the grant adds nothing they don't hold there.

`reject_registration` takes `erase` (#2514). It changes nothing about who may
reject: it asks to erase the applicant's account as well, which happens only
on a site whose `rejected_accounts` is `:erase_unconfirmed`, for a **standing**
admin of the row's site, and for an account `Registrations.Erasure.check/1`
passes. The erasure runs as the `:registrations` system actor (see
[The system actor](#the-system-actor)), so a site admin, who is refused
`User` `anonymize`, erases nothing else through it.

The AshOban grant is an **unconditional** `bypass AshOban.Checks.AshObanInteraction`
at the top of the policies, not one scoped to `expire_role_grant`: the scheduler
reads the rows to sweep through the primary read first, and a write-scoped grant
leaves that read filtered to nothing. Every create/update also carries
`Validations.StandingAdminOnly`, so a temporary platform admin cannot confer a
site tier that would outlast its own grant.

The read grants above are why both resources scope their deny to write actions
only: Ash AND-combines every applicable policy, so a bare `policy always()`
would hard-forbid the self-read rather than filter it.

`Role` (per-org role definitions):

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_org`), `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ |

Scoping resolution itself reads roles as the **system** (`authorize?: false`).
So does a person's own data export (`Accounts.export_user_data/2`, #3033), for
one thing: the names of the roles their own memberships hold. The person still
can't read `Role`.

`ApiKey`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_user`), `create`, `revoke`, `destroy` | ✅ | ❌ | ❌ | ❌ |

`for_user` and `revoke` also admit the invitations system actor, for an
invitation taking over an unconfirmed account (#2453).

`touch_last_used` (#2523) is bookkeeping and `forbid_if always()`, admins
included: `KilnCMS.Accounts.ApiKeyUse` calls it with `authorize?: false` once a
key has authenticated a request, and it sets `last_used_at`, at most once an
hour per key and never on a revoked key.

`create` accepts `live_writes` (default `false`), and refuses it as `true` on
any `access` but `:read_write` (`Validations.LiveWritesKey`: "only a read +
write key can make live writes"). No update action accepts it, so it is fixed
at mint like `access`.

`create` also accepts `allowed_cidrs` (#2494, default `[]`), on any `access`:
the networks the key may be used from, fixed at mint and copied by `rotate`.
It is not a policy: `KilnCMS.Security.ApiKeyNetwork` refuses the request where
the key authenticates, before there is an actor for a policy to judge.

Minting returns the plaintext key exactly once; only the SHA-256 hash is stored.
Sign-in looks the key up through the AshAuthentication interaction bypass.

`Passkey`:

| Action | admin | editor / viewer (own) | editor / viewer (other) | anonymous |
|--------|:-----:|:---------------------:|:-----------------------:|:---------:|
| read (`read`, `for_user`) | ✅ all | 🔎 own credentials | 🔎 filtered out | ❌ |
| `destroy` | ✅ | ✅ (own) | ❌ | ❌ |
| `register`, `bump_usage` | ⚙️ | ⚙️ | ⚙️ | ⚙️ |
| `forget_on_takeover` | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:account_takeover`) |
| `forget_on_second_factor_reset` | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:second_factor_reset`) |
| `erase` | ❌ | ❌ | ❌ | ❌ (⚙️ erasure, `authorize?: false`) |

`register` and `bump_usage` are `forbid_if always()` — the WebAuthn ceremony
code writes them as the system. `forget_on_takeover` (#2453) is the
invitations system actor's alone, declared above the platform-admin bypass;
`for_user` admits that actor too, for the same takeover.
`forget_on_second_factor_reset` (#2536) is the same shape for an admin's
second-factor reset, the `:second_factor_reset` system actor's alone, and
`for_user` admits that actor too. `erase` is
`forbid_if always()`, also above the bypass, so no actor can use it to skip
`destroy`'s checks; only account erasure (`Changes.AnonymizeUser`) calls it.

Beyond the policy, `destroy` asks the remover, owner or platform admin, for
a fresh second factor of their own (`Changes.SaverVerifiedSecondFactor`: a
session that verified one in the last 15 minutes, or a `code` argument), and
refuses an owner's last factor while a site requires one
(`Validations.KeepsRequiredSecondFactor`). `register` refuses a 21st passkey
and more than 5 an hour (`Validations.PasskeyCap`,
`Changes.ThrottlePasskeyRegistration`) and, past a site's deadline, an
enrollment from a password-only session that has not confirmed the emailed
code (`Changes.RequireEnrolmentProof`).

`Invitation` (#2135, `lib/kiln_cms/accounts/invitation.ex`) — a pending
invitation to a site by email. Global like `OrgMembership`: the Team and
Registrations pages read one org's rows by `organization_id`.

| Action | platform admin | site admin (standing) | editor | viewer | anonymous |
|--------|:-----:|:-----:|:------:|:------:|:---------:|
| `read` | ✅ | ❌ | ❌ | ❌ | ❌ |
| `for_org` | ✅ | ✅ own site, on its host | ❌ | ❌ | ❌ |
| `invite`, `resend`, `revoke` | ✅ | ✅ own site, on its host, editor/viewer tier, no custom role | ❌ | ❌ | ❌ |
| `add_or_invite` | ✅ | ✅ as above, and it only invites | ❌ | ❌ | ❌ |
| `by_token`, `live_for_address`, `consume`, `accept_existing` | ⚙️ | ⚙️ | ⚙️ | ⚙️ | ⚙️ |
| `retire` | ❌ | ❌ | ❌ | ❌ | ❌ (⚙️ system actor, `:invitations`) |
| `prune_expired` | ✅ | ❌ | ❌ | ❌ | ❌ (⚙️ AshOban sweep) |

"platform admin" is `KilnCMS.Accounts.Checks.PlatformAdmin`, as for
memberships. `:invite` and `:resend` also carry `Validations.StandingAdminOnly`,
so a temporary platform admin is refused there (an accepted invitation would
outlast the grant), even one who is a standing admin of the site; `:revoke` and
the reads are open to them. A platform admin's `:add_or_invite` runs every read
and write as the calling actor, so `User`'s, `OrgMembership`'s and
`Invitation`'s own policies decide.

"site admin" is `KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg` (#2451),
below the platform-admin bypass, and it matches only these five actions. The
actor holds an `:active` membership on the org whose **standing** `role` is
`:admin`: a live temporary grant to site admin does not count, for the reason
`StandingAdminOnly` gives. The org is the row's (`resend`, `revoke`), the
`organization_id` attribute's (`invite`) or argument's (`for_org`,
`add_or_invite`), and it must also be the request's tenant (the org the host
resolved, passed as `tenant:`): a site admin of B is refused A's invitations
whichever host they ask from, and a site admin of A asking from B's host is
refused too, so a script on B's pages cannot act on A through a visiting
admin's session. The tier is `:editor` or `:viewer` and `role_id` is nil; for
`resend` both the row and the values it would write are checked, so a site
admin can neither resend an admin or custom-role invitation nor resend one up
to either. The row is checked again as stored, locked inside the transaction
(`Changes.LockInvitationWithinCap`), so a stale struct cannot carry a site
admin past the cap. A refusal is `Forbidden`. A resend re-stamps
`invited_by` with the actor: a site admin's resend of a platform admin's
invitation makes it the site admin's, so from then on it no longer raises an
existing member an admin has decided about, and the operator's provider no longer admits on it. A site admin's `:add_or_invite`
(`Invitations.AddOrInvite`) never looks up an account or membership: it never
adds or approves anyone, and answers alike whether or not the address has an
account here. At accept, their invitation raises an existing member only while
the row is an untouched self-registration (`self_registered`, ADR 0118); any
other row is raised only by an invitation whose sender is still a standing
platform admin (`Invitations.grant_membership/4`). The check is not gated by the shared
console origin (ADR 0093), which withholds platform power only: a platform
admin who is also a standing admin of the request's site passes it there. A
suppressed address is refused to anyone who is not acting as a platform admin as
`:undeliverable`, without the reason (`Changes.SendInvitation`). Their
per-address mail budget is their site's own share of the address, refused as
`:mail_budget`, then a total across all sites, refused as `:undeliverable`
(`AccountThrottle.allow_site_invitation?/2`); a platform admin's is the
operator's share (`allow_mail?(:invitation, address)`). Every person's sends
also draw on a per-sender budget
(`AccountThrottle.allow_invitation_from?/1`).

The four system-only actions are `forbid_if always()` declared **above** the
platform-admin bypass, because a passing bypass skips every policy below it.
They are reached only with `authorize?: false`, by `KilnCMS.Accounts.Invitations`,
`Invitations.AcceptExisting`, `Invitations.AddOrInvite` (retiring an invitation a
direct add superseded) and `Changes.AcceptInvitation`, once the token is in hand.
`:live_for_address` (#2450), an address's live invitations on one site or on
every site, is read the same way by single sign-on once the provider has
verified the address: `SiteSso.Admission` for the site's own invitation, and
`Changes.RegisterWithSso` for those a standing platform admin sent; each locks
the rows `:for_update` inside the transaction that honours them. The two reads
are also named in a `forbid_if always()` policy below the bypass. `:by_token`'s
and `:live_for_address`'s preparations and `:accept_existing`'s implementation
also refuse any actor-carrying call. The AshOban bypass is unconditional and first, as on
`OrgMembership`, because the scheduler reads before its worker destroys.

`UserIdentity` — every action is forbidden to every role; only
AshAuthentication's own OAuth machinery passes, via its interaction bypass,
and the invitations system actor, to `for_user` and `forget_on_takeover`
only, for an invitation taking over an unconfirmed account (#2453).

## Forms — `Form`, `FormField`, `FormSubmission`, `FormFile`

`Form`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| `active_by_slug` (read) | ✅ | ✅ | ✅ | ✅ |
| read (`read`) | ✅ | ✅ | ❌ | ❌ |
| `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ |

`active_by_slug` is the public render path — it is what lets an anonymous
visitor load a form. Building forms is an admin concern, like webhooks and field
definitions.

`FormField`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_form`) — parent form `active` | ✅ | ✅ | ✅ | ✅ |
| read (`read`, `for_form`) — parent form inactive | ✅ | ✅ | ❌ | ❌ |
| `create`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ |

Anonymous reads stay open because fields render on public forms, but they now
mirror the parent's visibility rather than being unconditional: the read policy
filters on `form.active == true`, so the fields of an inactive form are no
longer readable directly (#565 — previously the `active` flag was enforced only
*where forms are fetched*, not on this resource).

One policy covers every read action deliberately. The public render path is
`Forms.get_active/2`, which loads `[:fields]` as an anonymous but **authorized**
read — and a relationship load runs the resource's primary `:read`, not
`:for_form`. A narrower per-action grant would leave that load matching an
editors-only policy and render the form with no fields at all, silently: a load
filters rather than raises.

`FormSubmission`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `recent_for_form`, `for_export`, `for_delivery`), `create`, `destroy` | ✅ | ❌ | ❌ | ❌ |
| `count_with_key` (generic action) | ✅ | ❌ | ❌ | ❌ |
| `prune_expired`, `erase_by_email` (generic actions) | ✅ | ❌ | ❌ | ❌ |

Submission contents are visitor-provided data, frequently PII — admin eyes only.
The public submit path validates and then writes as the **system**
(`Forms.system/0`), and the form mail workers read the one submission their job
names back by id through `for_delivery` (#2992); the system is admitted to those
two actions alone and cannot list, re-mark, delete or count submissions (see
"The system actor").

`count_with_key` answers how many of one form's submissions carry a given key
in their data: the form builder's notice after a field rename (#2345). It is a
generic action rather than a count over a filtered read, so a refused caller
gets `{:error, %Ash.Error.Forbidden{}}` instead of a read that silently counts
0. `OrgAdmin` is the only check that admits it: an editor, a viewer, an
anonymous caller and the `:forms` system actor are all refused. The count runs
with the caller's actor and tenant: an admin of another org counts 0 for this
org's form in their own tenant and is refused in this org's, and under strict
tenancy a call without a tenant fails rather than counting.

`prune_expired` and `erase_by_email` (#2265) delete entries. `prune_expired`
deletes one form's entries past that form's retention, working the cutoff out
itself; the retention prune runs it as the `:form_retention` system actor,
which is admitted to it and nothing else here (the `:forms` actor is refused
it). `erase_by_email` deletes the site's entries that hold one address, for an
erasure request: `OrgAdmin` alone admits it. Both refuse a call with no tenant
and record a `form_entries_deleted` security event. `erase_by_email` records it
in the delete's transaction; `prune_expired` deletes in batches of 1,000, each
its own transaction, and records one event per form per run, after the last
batch (#3813).

`FormFile` (#2263), a file attached to a submission:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_download`, `due`) | ✅ | ❌ | ❌ | ❌ |
| `register`, `mark_stored`, `attach`, `release`, `claim`, `start_delete`, `remove` | ❌ | ❌ | ❌ | ❌ |

No person may write a row, an admin included: it names a file in private storage,
to serve and to delete. The form pipeline and the sweep do (see "The system
actor"). The download (`GET /editor/forms/:id/entries/:entry_id/files/:file_id`)
answers 404 to everyone but an admin of the site.

## Redirects & branding — `Redirect`, `SiteBranding`, `SiteSecurityTxt`, `SiteRobots`

| Resource | read | writes |
|---|---|---|
| `Redirect` (`read`) | ✅ everyone incl. anonymous | `create`: admin only; over an API key, only a `:read_write` key · `destroy`: admin, **or** whoever may write the target record; never with an API key · both also the slug-change hook's system actor (see "The system actor") |
| `SiteBranding` (`read`) | ✅ everyone incl. anonymous | admin only (`save`, `update`, `destroy`) |
| `SiteSecurityTxt` (`read`) | ✅ everyone incl. anonymous | admin only (`save`, `update`, `destroy`) |
| `SiteRobots` (`read`) | ✅ everyone incl. anonymous | admin only (`save`, `update`, `destroy`) |

All four are public information by design — delivery serves the same redirect map to
anyone who hits an old URL, branding tokens render on every public page, and a
site's `security.txt` row is the file `/.well-known/security.txt` serves (#1873),
and a site's `SiteRobots` row is the rules `/robots.txt` serves (#2469).
The reads are tenant-scoped, so a request sees only its own site's rows. The
slug-change hook that writes redirects runs as the **system**. The nightly
`reverify_app_icon` AshOban trigger on `SiteBranding`, which re-measures each
site's app icon, runs under the `AshObanInteraction` bypass. `OrgSettings` puts
that bypass above the shared policies of any settings resource with a trigger
(#4058); no other settings resource has one.

The `destroy` widening is for the content editor, which lists the redirects
standing under the record being edited with a Delete on each:
`Checks.WritesRedirectTarget` matches only a `destroy` on a loaded row, and
decides it by re-asking the target's own `:update` policy as the actor — so a
type-scoped editor cannot prune a redirect at a type they may not author, and a
row whose target is gone or unregistered matches nobody (pruning dead rows stays
an admin job on `/editor/redirects`).

The same actions are on JSON:API (`GET`, `POST` and `DELETE /api/json/redirects`,
`GET /api/json/redirects/:id`) and GraphQL (`redirects`, `redirect`,
`createRedirect`, `destroyRedirect`) (#3671), under two more policies that sit
above the role ones (Ash ANDs them):

- **No key writes without write access.** `create` refuses an API key whose
  scope is `:read` (`Accounts.Checks.ApiKeyWithoutWriteAccess`); a
  `:read_write` key on an admin's account may create.
- **No key deletes.** `destroy` refuses every API key
  (`AshAuthentication.Checks.UsingApiKey`), whatever its scope, as on
  taxonomy: hard deletes stay forbidden to keys. A signed-in admin's bearer
  token is not a key and may delete over the API. An editor's may not: both
  APIs delete in bulk, authorized before any row is loaded, so
  `Checks.WritesRedirectTarget` (which needs the row) never matches there.
  That grant stays the content editor's.

Every writer, the API included, goes through `Changes.CheckRedirect`, which
normalizes the path and checks the target.

## Code injection — `SiteCodeInjection` (#490)

| Resource | read | writes |
|---|---|---|
| `SiteCodeInjection` (`read`) | ✅ everyone incl. anonymous | admin only (`save`, `update`, `destroy`) |
| `SiteCodeInjection.Version` (`read`) | admin only | ❌ nobody (system-written, never destroyed) |

The row's contents are served verbatim to anonymous visitors, so the read policy
says they are public rather than pretending otherwise. The **history** is not:
"what the site serves now" and "who put it there, and what it said last week"
are different questions with different audiences, so the version twin is
org-admin only and has no writable action at all.

Writes are the tightest surface in this table for their size — this is stored
XSS by design, so an org admin writing it is the whole authorization model. The
second half of that model is not a policy: `KilnCMSWeb.Plugs.CodeInjection` runs
only in the `:delivery` pipeline, so the snippet can never render in the editor
console. See [code-injection.md](code-injection.md).

## Object storage — `SiteStorage`, `StorageProfile` (#1559)

| Resource | read | writes |
|---|---|---|
| `SiteStorage` (`read`) | admin only | admin only (`save`, `update`, `destroy`) |
| `StorageProfile` (`read`) | admin only | admin only (`create`, `update_credentials`); no destroy |

A site's own S3-compatible bucket, at `/editor/site-storage`. Org-admin on both
sides, like every per-site integration; the rows name the site's storage
provider and account. Profiles are written only through `SiteStorage`'s saves,
and uploads, downloads and media jobs read them as the system
(`KilnCMS.Storage.SiteProfiles`), tenant-scoped to the item's own site — a
media row can name only a profile of its own site.

There is no destroy on `StorageProfile` on purpose: media rows record the
profile their file is in, and deleting one would strand every file in it.
Moving the site to another bucket makes a new profile and leaves the old one.

As for the mail relay below, the stricter parts are not policies: the secret
is encrypted, write-only and database-only; the endpoint must be `https://` and
is refused if it resolves to a private, loopback, link-local or metadata
address, at save and on every connection; and a request to it carries nothing
from the operator's ExAws config.

## Outgoing mail — `SiteMailRelay` (#1322)

| Resource | read | writes |
|---|---|---|
| `SiteMailRelay` (`read`) | admin only | admin only (`save`, `update`, `destroy`) |

A site's own SMTP relay and From address, at `/editor/site-mail`. It is
org-admin on both sides, like every per-site settings row. Nothing here is shown
to a visitor, and the row names the site's mail provider and account. The
delivery jobs read it as the system (`KilnCMS.Mail.SiteRelay`).

Org admin is the right tier, but on a hosted deployment an org admin is a
tenant. That is why this row is stricter than the operator's `Mail.Settings`,
and none of it is a policy. The password is encrypted and never read back into
the form. It can't be pointed at an environment variable or a file, as the
operator's keys can. The relay host is refused if it resolves to a private,
loopback, link-local or metadata address, checked when it is saved and again on
every connection. A site relay's hard rejects cancel the message but don't add
the address to the instance-wide suppression list, because a relay the site
chose could otherwise block any address for every site. They go on the site's
own list instead (next section).

## Site bounce suppression — `Mail.SiteSuppressedRecipient` (#1562)

| Action | admin | editor | viewer | anonymous | system |
|--------|:-----:|:------:|:------:|:---------:|:------:|
| read | ✅ | ❌ | ❌ | ❌ | ✅ |
| `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |
| `suppress` | ❌ | ❌ | ❌ | ❌ | ✅ |
| `forget_erased` (erasure, #3036) | ❌ | ❌ | ❌ | ⚙️ actor-less only | ❌ |

The addresses one site's own relay rejected as dead, per site
(`org_id`, `email`). Org admin reads and clears it from `/editor/site-mail`; a
non-admin read filters to nothing. Only the delivery pipeline writes it, as
the **system actor**, on a reject naming the recipient that
came through that site's relay. Not even the site's admin can add a row: that
would stop the site's mail to an address without a bounce ever happening.

It is consulted only for mail sent for that site (`KilnCMS.Mail.suppressed?/2`
with `org_id:`), workflow and task mail included (#3036). Account mail carries no site and never reads it, and no site
reads another's, so a hostile relay can stop only its own site's mail.

Erasure deletes the erased account's address from every site's list through
`forget_erased`, one site at a time, on the same terms as the instance
list's (*Bounce suppression* above): actor-less only, bounded by its required
`email` argument, refused to the site's admin, the platform admin and the
mail system actor. The read and `destroy` policy names those two actions
rather than `action_type([:read, :destroy])`, so `forget_erased` answers to
its own policy alone.

## Push notification key — `SiteVapidKey` (#1560)

| Resource | read | writes |
|---|---|---|
| `SiteVapidKey` (`read`) | admin only | admin only (`save`, `update`, `rotate`, `destroy`) |

A site's own Web Push (VAPID) key pair, at `/editor/site-push`. Org-admin on
both sides, like every per-site settings row. No action accepts a key: `save`
mints the pair on first use and `rotate` replaces it, so a site admin can
never set a key, only generate one. The private half is encrypted and never
rendered. `rotate` and `destroy` delete the site's push subscriptions made
against the old key as a system write, since those rows belong to the
reviewers and not to the admin. `KilnCMS.Push.Keys` reads the row as the
system, for the push worker (which has no actor) and for a reviewer
subscribing on `/editor/settings`, who is not the site's admin.

## Search instance — `SiteMeilisearch` (#1558)

| Resource | read | writes |
|---|---|---|
| `SiteMeilisearch` (`read`) | admin only | admin only (`save`, `update`, `destroy`) |

A site's own Meilisearch instance — URL, API key and index — at
`/editor/site-search`. Org-admin on both sides, like every per-site settings
row; a read by anyone else is filtered to nothing. The indexing jobs and
`Meilisearch.search/2` read it as the system
(`KilnCMS.Search.Meilisearch.SiteInstance`), tenant-scoped to the one site.

As with the site relay, the stricter parts are not policies: the key is
encrypted, never read back into the form, and has no env-var or file source;
the URL must be HTTPS and is refused if it resolves to a private, loopback,
link-local or metadata address, at save and on every request (through
`KilnCMS.SafeFetch`). "Reindex now" re-asks the update policy before
enqueueing (#1166).

## Search synonyms — `SearchSynonym`, `ContentSearch` (A7)

| Resource | read | writes |
|---|---|---|
| `SearchSynonym` (`read`) | editor/admin of the site; the `:search` system actor | `create`, `update`: editor/admin (no read-only API key) · `destroy`: admin only (no API key) |
| `ContentSearch` (`search`, generic) | ✅ any caller | — |

A site's search synonyms and aliases, at `/editor/search-synonyms`. Search
config rather than content: nothing is rendered to a visitor, so reads are the
site's editors' and the search legs', which read as the `:search` system actor
(see "The system actor"). An editor writes rules and turns them off; a hard
delete is an admin's, like everything else here.

`ContentSearch.search` is the `/mcp` `search_content` tool. It has no data of
its own: it runs `Search.global/2` as the caller, so the content read policies
decide every hit it returns — the action's own policy admits the call and
widens nothing.

## AI provider — `SiteAiProvider` (#1557)

| Resource | read | writes |
|---|---|---|
| `SiteAiProvider` (`read`) | admin only | admin only (`save`, `update`, `destroy`) |

A site's own AI provider, API key and model per feature (SEO suggestions, block
assist, `/api/ask` answers), at `/editor/site-ai`. Org-admin on both sides, like
`SiteMailRelay`: the row names the site's AI vendor and account. The features
read it as the system (`KilnCMS.LLM.SiteProvider`) — `/api/ask` has no actor at
all — tenant-scoped to the one site the request is for.

The same tenant rules as the mail relay, none of them a policy: the key is
encrypted, never read back into the form, and has no env-var or file source;
an OpenAI-compatible endpoint must be `https://` and is refused if it resolves
to a private, loopback, link-local or metadata address, at save and on every
request. Changing the provider or endpoint drops the stored key, so a co-admin
cannot send a key they were never shown to a host of their choosing.

## Human verification on forms — `SiteChallengeSettings` (#2505)

| Resource | read | writes |
|---|---|---|
| `SiteChallengeSettings` (`read`) | admin only; the `:challenge` system actor | admin only (`save`, `update`, `destroy`) |

Whether a site's public forms may ask for a human-verification check, and the
site's own provider and keys for it, at `/editor/human-verification`. Org-admin
on both sides, like `SiteAiProvider`. Public pages and form submissions have no
admin actor, so `KilnCMS.Challenge.SiteSettings` reads it as the `:challenge`
system actor (see "The system actor"), tenant-scoped to the form's site.
Sign-in and registration never read it.

As with the other per-site accounts, the stricter parts are not policies: the
secret key is encrypted, never read back into the form, and has no env-var or
file source; the provider is a closed list, so there is no URL to vet; changing
the provider drops the stored secret; and while the operator has forms off
(`CHALLENGE_FORMS=false`, or the kill switch) keys can't be set or changed, only
switched off or removed. "Test the saved keys" re-asks the update policy before
sending anything (#1166).

## Single sign-on — `SiteSsoProvider`, `SiteSsoDomain` (#1561)

| Resource | read | writes |
|---|---|---|
| `SiteSsoProvider` (`read`) | admin only | admin only (`save`, `update`, `destroy`) |
| `SiteSsoDomain` (`read`) | admin only | admin only (`add`, `verify`, `remove`) |

A site's own OpenID Connect provider and the email domains it may vouch for, at
`/editor/site-sso`. Org-admin on both sides; the sign-in path reads them as the
system (`KilnCMS.Accounts.SiteSso`). `verified_at` is not writable: only
`:verify`, after a DNS lookup that found the record, sets it.

The two `User` actions the sign-in uses — `:sign_in_with_site_sso` (mints the
session token) and `:register_with_site_sso` (provisions a new account) — are
`forbid_if always()` to every authorized caller. The platform-admin bypass would
still pass that, so both also refuse any actor-carrying call in their own
preparation/change: only `SiteSso.Admission`, with `authorize?: false`, reaches
them, after the ID token, the verified domain and the cross-site rule have all
passed.

## Sessions — `SiteSessionPolicy` (#2246)

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | `:accounts` system actor |
|---|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ✅ |
| `save`, `update` | ✅ | ❌ | ❌ | ❌ | ❌ |
| `sign_out_all` (generic action) | ✅ (admin of the tenant) | ❌ | ❌ | ❌ | ❌ |
| `record_sessions_revoked` | ❌ | ❌ | ❌ | ❌ | ❌ (⚙️ only from `sign_out_all`) |
| `destroy` | ❌ | ❌ | ❌ | ❌ | ❌ |

A site's idle timeouts and the watermark of its last "sign out everyone", at
`/editor/sessions`. `sign_out_all` is a generic action, which the macro's
create/update/destroy policy does not cover, so it has its own
`authorize_if Checks.OrgAdmin`; without a tenant it is refused, a platform
admin included. Its implementation (`Accounts.SignOutAll`) writes the watermark
through `record_sessions_revoked` with `authorize?: false`; that action is
`forbid_if always()` to every direct caller. `destroy` is refused to everyone
because the row carries the watermark, and deleting it would let every session
the watermark still catches back in; "Never" on the page saves empty timeouts
instead. `except_session_jti` must be one of the caller's own sessions on the
site, or nothing is revoked.

The instance-wide "Sign out everyone on every site" (#2491) is not this
resource's: it reaches every site, so it is `Accounts.InstanceSessions`
`:sign_out_everyone`, platform admins only (next section).

## Instance sessions — `Accounts.InstanceSessions` (#2491)

| Action | platform admin (standing or live grant) | org admin | editor | viewer | anonymous | API-key actor | System actor |
|---|:---:|:---:|:---:|:---:|:---:|:---:|:---:|
| `sign_out_everyone` (generic action) | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |

"Sign out everyone on every site" at `/editor/sessions`. One policy:
`forbid_if AshAuthentication.Checks.UsingApiKey` (a key's owner may be a
platform admin, and this is on no API), then `authorize_if
Accounts.Checks.PlatformAdmin`, by **effective** role, so a temporary platform
admin grant counts until it expires. There is no system-actor grant and no
tenant. Like `Security.PostureReport`, the resource has no data layer and
stores nothing; the console section's visibility
(`Accounts.can_sign_out_everyone_on_every_site?/2`) is not the control. The
implementation (`Accounts.SignOutEveryone`) compares the typed `confirmation`
with the instance host only after the policy passed, checks that
`except_session_jti` is one of the caller's own live sessions, and then calls
`Token` `:lock_all_sessions` and `:revoke_all_sessions` with `authorize?:
false` (table above). Not on JSON:API, GraphQL or MCP.

## Password policy — `SitePasswordPolicy` (#2240)

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | `:accounts` system actor |
|---|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ✅ |
| `for_orgs`, `all_orgs` | ❌ | ❌ | ❌ | ❌ | ✅ |
| `save`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |

A site's breached-password stance (off, warn or block for administrators) and
whether it also checks administrators at sign-in (`check_on_sign_in`, #2407),
at `/editor/password-policy`
([guide](account-administration.md#breached-passwords)). The `OrgSettings`
macro's read and write policies, both `Checks.OrgAdmin`. `destroy` is the
page's **Use the default**: it drops the row, so the operator's
`BREACHED_PASSWORD_POLICY` applies again. The `:accounts` system actor may only
read, for a registration, reset, first-run setup or sign-in that has no admin
actor. `for_orgs` and `all_orgs` (#2408) are `multitenancy :bypass` reads of
the rows of every site an account administers, so a password is held to the
strictest of them; they are the system actor's alone, because a site admin
admitted to a tenant-less read would see every site's row.

## Registrations — `SiteRegistration` (#2251)

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | `:registrations` system actor |
|---|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ✅ |
| `save`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |

Whether the site takes registrations at all (`registration_closed`,
[guide](account-administration.md#close-registration-on-a-site)), whether
password sign-ups, and accounts the site's own single sign-on brings
in, wait for approval, and what rejecting does to an unconfirmed account, at
`/editor/registrations` ([guide](account-administration.md#approving-registrations)).
The same `OrgSettings` shape as Password policy. The `:registrations` system
actor reads it during a sign-up, and during a confirmation, a reset or a
magic-link sign-in by an unconfirmed account, none of which has an admin
actor. `registration_closed` is saved like the approval switches: by any
admin of the site, a temporary one included. The decisions
themselves are `OrgMembership` actions (`approve_registration`,
`reject_registration`), admitted for an admin of the membership's site and
for a platform admin; see the `OrgMembership` table under Platform accounts
above.

`expire_unconfirmed_after_days` (#2515), after how many days
`Registrations.ExpiryWorker` turns away an unconfirmed registration, is
narrower than the table: on `save`, `update` and `destroy`,
`CMS.Validations.RegistrationExpiryStandingAdmin` refuses an admin who holds
the tier only by a temporary grant (on the platform or on the site's
membership) whenever the value would change, so only a **standing** admin
sets it. The worker reads the value through the `:registrations` system
actor's `read`, and rejects as the `:registration_expiry` system actor
(`OrgMembership` `expire_registration`).

## Admin allowlist — `SiteAdminAllowlist` (#2248)

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | `:admin_allowlist` system actor | `:operator` system actor |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ✅ | ✅ |
| `save`, `update` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `confirm_pending`, `discard_pending` (#2494) | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `lapsed_pending`, `lapse_pending` (#3941) | ❌ | ❌ | ❌ | ❌ | ✅ | ❌ |
| `operator_override` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `destroy` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |

The networks a site's console and sign-in may be reached from, at
`/editor/admin-allowlist` ([guide](admin-allowlist.md)). Saving is an org-admin
act through the `OrgSettings` write policy, and the save's own
`RefuseAdminLockout` change then refuses a list that does not admit the
address of the admin saving it. A save that narrows the list is stored as
pending (`DeferNarrowingAdminAllowlist`) and the gates keep reading the old
one until `confirm_pending`, which any org admin may run and which refuses an
address the pending list does not admit, a list that has lapsed (10 minutes)
and one that is not the list the confirmer was shown. `discard_pending` drops
it. `confirm_pending` also refuses without the address of the confirmer's live
connection, and when the active list is not the one the pending list was judged
against (#3941). `lapsed_pending` and `lapse_pending` carry a second policy that
admits only the `:admin_allowlist` system actor. `operator_override` carries a second policy
that admits only the `:operator` system actor; policies are ANDed, so an org
admin (who passes the write policy) is still refused. It can add one entry to a
list that is on, or empty the list, and nothing else. `destroy` is
`forbid_if always()` to everyone: off is `save` with an empty list, so turning
it off has one path and one audit trail. The resource is not on JSON:API,
GraphQL or MCP.

## Two-step sign-in requirement — `SiteSecondFactorPolicy` (#2247)

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | `:accounts` system actor | `:operator` system actor |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ✅ | ✅ |
| `save`, `update` | ✅ (with a fresh second factor) | ❌ | ❌ | ❌ | ❌ | ❌ |
| `operator_override` | ❌ | ❌ | ❌ | ❌ | ❌ | ✅ |
| `destroy` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |

Whether the site requires a second factor of its administrators, its editors
and administrators, or everyone, and the grace period, at `/editor/two-factor`
([guide](two-factor-auth.md#requiring-two-step-sign-in-on-a-site)). The
`OrgSettings` read and write policies are both `Checks.OrgAdmin`. On top of
the policy, `Changes.SaverVerifiedSecondFactor` runs on every person's `save`
and `update`: the writer must hold a second factor and prove it, by a session
that verified one in the last 15 minutes or a `code` argument charged to the
shared second-factor budget. `operator_override` carries a second policy that admits
only the `:operator` system actor (`KilnCMS.Release.second_factor_requirement_off/1`),
so an org admin, who passes the write policy, is still refused; it can only
set the requirement to off. `destroy` is `forbid_if always()`: off is a `save`
of `required_for: :off`. The resource is not on JSON:API, GraphQL or MCP.

## Content types — `TypeDefinition`

| Action | admin | editor | viewer | anonymous | system |
|--------|:-----:|:------:|:------:|:---------:|:------:|
| read (`read`, `by_name`, `archived`) | ✅ | ✅ | ❌ | ❌ | ✅ |
| `create`, `update`, `destroy` (soft), `restore` | ✅ | ❌ | ❌ | ❌ | ❌ |

Admins own the schema; editors read definitions so the editor UI can list
dynamic types. Mirrors `FieldDefinition`. Firing and delivery read them as
`%KilnCMS.SystemActor{}` (#1402), to resolve a dynamic document's public type
name, its URL segment and its schema.org `@type`.

The same reads are routed read-only over JSON:API (`/api/json/type-definitions`,
`/by-name/:name`, `/:id`, with `include=field_definitions`) and MCP
(`read_type_definitions`), so an API key reads as its owner's tier on the
host's org: editor+ lists, a viewer's key or no key gets an empty list. No
write route exists on either surface.

## Compliance — `Consent`, `HistoryAnchor`, `DocumentEvent`

`Consent`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_content`), `record` | ✅ | ✅ | ❌ | ❌ |
| `destroy` | ✅ | ❌ | ❌ | ❌ |

There is no `update` action — consent records are corrected by recording a new
one, not by editing history.

The publish gate (`Validations.RequiredConsent`) reads a document's consents as
the **system actor**, through `for_content` only (#1659); see
[The system actor](#the-system-actor).

`HistoryAnchor` — every action (`read`, `for_content`, `create`) is admin-only;
there is deliberately no destroy. The publish pipeline writes anchors, and the
chain reads them back, as `Governance.system/0`, admitted for `create` and
`for_content` only (see [The system actor](#the-system-actor)).
`ChainCheckpoint` and `ChainCheckpointEntry` are admin-only for people in the
same way, and admit the system actor to their own lists of actions:
`recent`, `unwitnessed`, `create` and `record_publication` on a checkpoint,
and `create`, `for_content` and `for_checkpoint` on an entry. None of the
three admits the plain `read`.

`History.DocumentEvent`:

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `for_document`, `by_actor`, `old_snapshots`, `below_seq`) | ✅ | ❌ | ❌ | ❌ |
| `append`, `anonymize_actor`, `purge`, `prune` | ❌ | ❌ | ❌ | ❌ |

Reads are the organization's admins' alone. An event's payload is block
content, drafts included, and the log is not divided by content type, so an
editor, whose reach can stop at some types (`ReadableContentType`), reads none
of it.
The content editor's Changes list is not a read of the resource by the
editor: the page asks the History API for the saves of the one document it has
open, and only for someone whose editorial read scope covers that document's
type.

Writes are refused to every role, admin included — the event log is
append-only through the History API, which writes as `History.system/0` (see
[The system actor](#the-system-actor)). Its two destroy actions are the
system actor's too: `purge` deletes the events of a document that is being
hard-deleted, in the purge's own transaction, and `prune` deletes the events a
document's newest snapshot older than the retention window has superseded.

## Security audit log — `Security.Event`

| Action | admin | editor | viewer | anonymous | System actor |
|--------|:-----:|:------:|:------:|:---------:|:------------:|
| `read`, `list` | ✅ (own org) | ❌ | ❌ | ❌ | ❌ |
| `by_actor`, `older_than`, `form_wrong_host_hold`, `form_check_unusable_since` | ✅ (own org) | ❌ | ❌ | ❌ | `:security` |
| `sign_in_from_ip` | ✅ (own org) | ❌ | ❌ | ❌ | `:scanner_guard` |
| `for_alert`, `alert_window` | ✅ (own org) | ❌ | ❌ | ❌ | `:security_alerts` |
| `record`, `anonymize_actor`, `prune` | ❌ | ❌ | ❌ | ❌ | `:security` |

Append-only for people: the log is written, scrubbed and pruned only as
`Security.system/0` (see [The system actor](#the-system-actor)), and has no
create, update or destroy a person can reach. Reads are org-admin only and
tenant-scoped, so another org's admin sees nothing. Not exposed over JSON:API,
GraphQL or MCP.

## Instance security log — `Security.InstanceEvent` (#2541)

| Action | platform admin | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|--------|:--------------:|:---------------------------------------:|:------:|:------:|:---------:|:------------:|
| `read`, `list` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `by_actor`, `older_than` | ✅ | ❌ | ❌ | ❌ | ❌ | `:security` |
| `record`, `anonymize_actor`, `prune` | ❌ | ❌ | ❌ | ❌ | ❌ | `:security` |

Events about the installation rather than a site (a canceled backup). No
tenant, gated on the effective platform role (`Accounts.Checks.PlatformAdmin`,
never `OrgAdmin`), so a site admin, the default site's included, reads nothing.
A temporary platform admin grant reads the whole log, older events included,
until it expires. Append-only for people, as `Security.Event` is. The page
(`/editor/instance-security-log`) and its CSV re-check `platform_admin?`
themselves. Not exposed over JSON:API, GraphQL or MCP.

## One-button upgrades — `Security.UpgradeRequest`, `Security.UpgradeReport`, `Security.UpdaterCredential` (ADR 0121)

`Security.UpgradeRequest`:

| Action | platform admin | updater | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|--------|:--------------:|:-------:|:---------------------------------------:|:------:|:------:|:---------:|:------------:|
| `read`, `list` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `open` | ✅ | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `request` | ✅¹ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `cancel` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `claim` | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `slot_for_update`, `for_update`, `timed_out`, `expire`, `release`, `close` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | `:upgrades` |

`Security.UpgradeReport`:

| Action | platform admin | updater | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|--------|:--------------:|:-------:|:---------------------------------------:|:------:|:------:|:---------:|:------------:|
| `read`, `list` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `report` | ❌ | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

`Security.UpdaterCredential`:

| Action | platform admin | updater | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|--------|:--------------:|:-------:|:---------------------------------------:|:------:|:------:|:---------:|:------------:|
| `read`, `list` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `mint` | ✅¹ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `revoke` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `live_by_token_hash`, `live_by_id`, `touch_last_used` | ❌ | ❌ | ❌ | ❌ | ❌ | ❌ | `:upgrades` |

¹ Not while the console shares an origin with several organizations' sites
([above](#platform-admin-power-while-the-console-shares-an-origin)). `cancel`
on a request and `revoke` on a credential are in
`ConsoleOrigin.power_reducing/0` and stay allowed: one only takes a wish
away, the other only ends a credential.

All three are tenant-less and gated on the effective platform role
(`Accounts.Checks.PlatformAdmin`, never `OrgAdmin`), so a site admin, the
default site's included, reads and writes nothing.

**No API key.** Every ✅ in the platform admin column is for a signed-in
person. Each of those policies starts with
`forbid_if AshAuthentication.Checks.UsingApiKey`, so a platform admin's key
is refused `request`, `cancel`, `read`, `list` and `open` on a request,
`read` and `list` on a report, and `mint`, `revoke`, `read` and `list` on a
credential, whatever its access (`read`, `draft_write`
or `read_write`): a refused read answers nothing, or `Forbidden` under
`authorize_with: :error`. Asking for an upgrade or withdrawing one is done
in the console, so the event names a person who was there. The forbid does
not reach the updater's `open`: the updater is not an account and carries no
key.

The **updater** is `%KilnCMS.Security.Updater{}`, the actor of the program
outside the app that swaps the image. It is not a person: it has no `:id` and
no `:role`, so `Scoping.effective_tier/2` answers `:none` and no check
written for people admits it. `Security.Checks.Updater` is its only grant,
and these two resources are the only ones that name it
(`test/kiln_cms/security/updater_test.exs`). It reads the open request, the
one that is pending or claimed with its time not run out, judged on the
database's clock in a read that writes nothing; claims it; and writes
reports. It cannot list requests, read a report, ask or cancel.

`claim`, `cancel`, `expire` and `close` lock the row and judge its state and
time as locked, reading the database's clock once the lock is held. A refusal by the row is
`Security.Errors.UpgradeRequestRefused`, not a permission refusal. The
credential on a claim and on a report is the actor's own, never an input,
and a claimed request is closed only by a terminal report from the
credential that claimed it. Every change is recorded in the instance
security log, in its own transaction; no read is. Neither resource has a
destroy, a report has no update, and neither is on JSON:API, GraphQL or MCP.

**The credential.** `Security.UpdaterCredential` is what the updater
presents: a token that starts with `kilnup_`, stored only as a SHA-256 hash
and returned once, by `mint`. It has a name, an expiry (required, in the
future and at most 365 days away), and optionally up to 100 addresses or
ranges it may be used from, validated as an API key's are. It belongs to no
account and no site. No read returns the hash, to anyone: every read action
deselects it. `revoke` is idempotent: a second revoke answers the row as it
stood and records nothing. `mint` and the first `revoke` are recorded in the
instance security log, in the action's transaction
(`updater_credential_minted`, `updater_credential_revoked`).

**A revoke releases the claim.** An admin cannot cancel a claimed request,
so the first `revoke` of a credential also ends the open request that
credential claimed: as `Security.upgrades_system/0`, in the revoke's
transaction, it locks the row holding the slot (`slot_for_update`) and marks
it `expired` (`release`, which records `upgrade_request_expired` with
`reason: credential_revoked`), whether or not the claim's time has run out.
A new request can be made at once. A pending request and one claimed by
another credential are untouched, a second revoke releases nothing, and if
the release is refused or fails the revoke does not commit.

**A claim judges its credential again.** The plug admits a credential before
the claim's transaction begins. Once `claim` holds the request's lock it
reads the credential again (`live_by_id`, on the database's clock) and a
credential revoked or expired since claims nothing, a repeat of its own
earlier claim included (`UpgradeRequestRefused`, `credential_not_live`).
`revoke` writes `revoked_at` and then locks the slot in one transaction, so
whichever of the two takes the request's lock first, no revoked credential
is left holding an open request
(`test/kiln_cms/security/upgrade_request_race_test.exs`). No action
changes a credential's name, networks or expiry, and none deletes one. The
updater actor itself reaches no action of this resource: it cannot read,
mint or revoke credentials, its own included. The three routes that accept
the credential are in [api.md](api.md#updater-endpoints).

## Security alerts — `SiteSecurityAlerts`, `AlertDispatch` (#2245)

`CMS.SiteSecurityAlerts`:

| Action | org admin (incl. platform admin) | editor | viewer | anonymous | System actor |
|---|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | `:security_alerts` |
| `save`, `update`, `destroy` | ✅ | ❌ | ❌ | ❌ | ❌ |

`Security.PlatformAlertSettings`:

| Action | platform admin | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `read` | ✅ | ❌ | ❌ | ❌ | ❌ | `:security_alerts` |
| `save` | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

`Security.AlertDispatch`:

| Action | admin | editor | viewer | anonymous | System actor |
|---|:---:|:---:|:---:|:---:|:---:|
| `read`, `deliver_summary`, `mark_failed` | ❌ | ❌ | ❌ | ❌ | ❌ (⚙️ AshOban triggers) |
| `undelivered_platform_notices` | ❌ | ❌ | ❌ | ❌ | `:operator` |
| `deliver_alert` | ❌ | ❌ | ❌ | ❌ | `:operator`: a pending `platform_notice` row, not marked failed, under a day old (⚙️ AshOban triggers: every row) |
| `prune` | ❌ | ❌ | ❌ | ❌ | `:operator` (⚙️ AshOban schedule) |

A site's alert settings are an `OrgSettings` row: tenant-scoped, admin-only to
read and write, another site's admin sees nothing. A dispatch row is nobody's:
it has no create action (`Security.AlertGate` inserts in raw SQL), and every
action is refused to every person, admin included; only the AshOban triggers,
the scheduled prune and the operator's pre-rollback drain of platform notices
(#3509, `Security.PlatformNoticeDrain`) reach it.

The platform's alert settings are one tenant-less row, gated on the effective
platform role (`Accounts.Checks.PlatformAdmin`, never `OrgAdmin`). Every save
is recorded in the instance security log (`platform_alerts_changed`). A save
that turns a kind off also writes a platform notice (#2811): the row as it was
is read for the comparison as `Security.alerts_system/0` with
`authorize_with: :error`, so a refused read fails the save, and the notice is
inserted in raw SQL like every dispatch row. No policy changed.

`User.notify_on_security_alert` (the mute of a site alert's email) is in
`User`'s self-or-admin field policy, and written through
`:update_notification_prefs`. `Validations.OwnSecurityAlertMute` refuses a
change to it by anyone but the account holder: a platform admin may edit
another account's other preferences, not silence its security alerts.

## Security posture — `Security.PostureReport` (#2252)

| Action | org admin | platform admin | editor | viewer | anonymous | System actor |
|--------|:---------:|:--------------:|:------:|:------:|:---------:|:------------:|
| `run` (generic action) | ✅ (own org; site checks only) | ✅ (any org; site and deployment checks) | ❌ | ❌ | ❌ | ❌ |
| `snapshot` (generic action, #2521) | ✅ (own org; site checks only) | ✅ (any org; site and deployment checks) | ❌ | ❌ | ❌ | ❌ |

`run` is the [Security posture](security-posture.md) page's action;
`snapshot` is the same report for monitoring, in English, with every
result's `details` emptied, and reused for 30 seconds per site and scope set
on each node (`Posture.snapshot/2`). The resource has no data layer and
stores nothing else. One policy covers both actions: `forbid_if
Accounts.Checks.DraftWriteKey` (a `:draft_write` key is refused whoever owns
it, since such a key may draft and nothing else), then `authorize_if
Checks.OrgAdmin`. The site
is the action's tenant, never an argument; with no tenant it is the default
site, which an admin of another site is refused on, and so is an admin whose
membership is still waiting for approval. What a caller *gets* is decided
inside the action from the same actor: every caller gets the `:site` checks,
and a caller whose effective platform role is `:admin` (standing or by a live
grant) also gets the `:deployment` checks (`Posture.scopes_for/1`, shared by
both actions). The console page re-checks the tier
on **Run checks again**, as the security log does.

Three checks read rows no policy would show the caller, with
`authorize?: false` and a written reason at the call site: the site's
administrators and editors (`Posture.Checks.SecondFactor`, through
`Scoping.users_with_tier_query/2`, as the review roster reads it), the
platform administrators (`Posture.Checks.OperatorSecondFactor`), and every
valid API key with its owner (`Posture.Checks.ApiKeys`). Each reaches the page
only as counts and, under **Details**, email addresses and key names; the last
two are `:deployment` checks, shown only to platform admins. The idle-timeout,
allowlist and password-policy checks read through their existing
`:accounts` and `:admin_allowlist` grants (above), with no new grant. At most
three reports of one site run at once on a node; a fourth is refused with
`Security.Errors.PostureBusy`, which is not a permission refusal (the JSON
endpoint answers it `503` with `retry-after: 5`). Not on JSON:API, GraphQL or
MCP: `snapshot` is exposed only at `GET /api/security/posture`, without
`details` ([API guide](api.md#security-posture-monitoring)); `run` is the
page's alone.

## Plugin health — `Security.PluginHealthReport` (#2571)

| Action | platform admin | site admin (any site, default included) | editor | viewer | anonymous | System actor |
|--------|:--------------:|:---------------------------------------:|:------:|:------:|:---------:|:------------:|
| `cached` (generic action) | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |
| `check` (generic action, #3136) | ✅¹ | ❌ | ❌ | ❌ | ❌ | ❌ |

¹ With a bearer JWT or a `read_write` key, and not while the console shares
an origin with several organizations' sites (below).

`cached` answers `Kiln.Plugins.Health.cached/0`, the installed plugins'
health from the node's cache, or `nil` when the node holds no fresh check.
It never makes a request and never starts a check, not even in the
background. The resource has no data layer and stores nothing. The policy is
`forbid_if Accounts.Checks.DraftWriteKey` (a `:draft_write` key is refused
whoever owns it), then `authorize_if Accounts.Checks.PlatformAdmin`: the
effective platform role, so a live temporary admin grant counts and an
expired one does not. A site administrator is refused, the default site's
included: the report describes the whole installation, as on **System →
Plugins**, and it is the same on every site, so the action takes no tenant.
Not on JSON:API, GraphQL or MCP: exposed only at
`GET /api/security/plugin-health`
([API guide](api.md#plugin-health-monitoring)).

`check` calls `Kiln.Plugins.Health.warm(force: true)`: it starts a forced
check on the node in the background, which asks hex.pm and the notices feed,
at most once a minute per node (a floor shared with System's **Check plugins
now**), and answers at once with `started`, `in_flight`, `floored`, `busy`
(nothing could be started; the endpoint's `503`), `disabled` or
`nothing_to_check`. Each call is logged with the actor's id.
The policy is `forbid_if Accounts.Checks.DraftWriteKey`, then
`forbid_if Accounts.Checks.ApiKeyWithoutWriteAccess` (a `read` key is
refused, since the call makes the server send requests), then
`authorize_if Accounts.Checks.PlatformAdmin`. `check` is in
`KilnCMS.Accounts.ConsoleOrigin.power_neutral/0` (#3863), so a platform
administrator may call it while the console shares an origin too
([ADR 0093](decisions/0093-platform-admin-power-writes-only-what-reduces-power-and-reads-no-personal-data-while-the-console-shares-an-origin.md)). No tenant. Not on JSON:API, GraphQL or MCP:
exposed only at `POST /api/security/plugin-health/check`
([API guide](api.md#start-a-plugin-health-check)).

## Automation & newsletter

`Automation.Rule`, `Newsletter.Subscriber`, `Newsletter.Segment`,
`Newsletter.SegmentMembership`, `Newsletter.NewsletterSend` all carry the same
single policy: `authorize_if OrgAdmin` on every action. Admin-only across the
board; editors, viewers and anonymous callers get nothing. Creating a
campaign (`Newsletter.send_as_newsletter/2`) runs under that policy as the
sender (#1655) — the console's tier check is UX, not the gate.

`Newsletter.Subscriber`, the console's searchable list (#3008):

| Action | admin | editor | viewer | anonymous | `:newsletter` system actor |
|--------|:-----:|:------:|:------:|:---------:|:--------------------------:|
| `admin_list` (`Newsletter.search_subscribers/2`) | ✅ | 🔎 nothing | 🔎 nothing | 🔎 nothing | 🔎 nothing |

`admin_list` adds no policy of its own. The blanket policy admits `OrgAdmin`,
and its `forbid_unless` refuses the system actor any action it does not name,
this one included; the member's self bypass does not name it either. A refusal
is a filtered read, so the console shows an empty list rather than an error;
`authorize_with: :error` turns it into `Ash.Error.Forbidden`. The system
actor's grants in [The system actor](#the-system-actor) are unchanged.

The public newsletter flows (`subscribe`, `confirm`, `unsubscribe`) run as the
**system** behind signed-token checks. The send pipeline runs as the
**system actor** (`Newsletter.system/0`; see [The system actor](#the-system-actor)),
and the send guard reads the target segment as the sender. The two token reads
(`by_confirm_token`, `by_unsubscribe_token`) declare `multitenancy :bypass`
deliberately — the token is the secret, and the confirming visitor has no
tenant context.

## Delivery internals — `PublishedArtifact`, `ReferenceEdge`, `BlockEmbedding`, `SyncExposure`

| Resource | read | `create` / `update` / `destroy` |
|---|---|---|
| `Firing.PublishedArtifact` | ✅ whoever may read the **source document** | ❌ **everyone, incl. admin** (the generic `refire`, which queues a fire and writes nothing itself: ✅ editor / admin, and the `:overlay` system actor) |
| `Firing.ReferenceEdge` | ✅ editor / admin | ❌ **everyone, incl. admin** |
| `Search.BlockEmbedding` | ✅ editor / admin | ❌ **everyone, incl. admin** |
| `Firing.SyncExposure` | ❌ **everyone, incl. admin** | ❌ **everyone, incl. admin** |

These have no caller-facing write path: the firing engine, the search indexer
and the sync API write them as the **system**, so nobody — admin included — can create,
update or destroy one through a policy meant for people. All three now say so in
the policy block rather than being reached around it: each admits
`%KilnCMS.SystemActor{}` by name (#1402, and see
[The system actor](#the-system-actor)). `Search.TagEmbedding` — absent from the
table only because nothing caller-facing reads it — has the same shape.

All three used to read `authorize_if always()`. That was tightened in #565, and
the reason it was safe is that every production reader is a system path:
`Firing.Delivery` / `Firing.Engine.read/4` for artifacts, `Firing.References`
for the re-fire wave, `Search.BlockIndexer` / `Search.BlockSearch` /
`Search.Related` for embeddings. What changed is what an *actor-carrying*
caller sees. Every one of those system paths now carries
`%KilnCMS.SystemActor{}` rather than `authorize?: false`.

`PublishedArtifact` is the one that mattered: it holds the **rendered body** of a
document, so a blanket grant meant the audience axis enforced on `Content` was
not re-enforced one tier down — paid, gated content was readable in artifact
form. Its read now runs `Firing.Checks.DocumentReadable`, a manual (runtime)
check that re-reads the source document under the caller's own authorization and
keeps only the artifacts whose document came back. It **delegates** to the
content policy instead of restating it, for two reasons: `document_type` is
polymorphic (`:page`, `:post`, `:entry` for every dynamic type) with no
relationship to join through, and a denormalized `audience` column would lag the
document, because firing is asynchronous. Editors short-circuit the check.

The other two are enumeration surfaces — the link graph (including edges from
unpublished drafts) and `ancestor_context` block text from every indexed
document, drafts included — so they are simply editor-and-up.

## In-app notifications — `Notifications.Notification` (#1320)

| Action | own recipient | another user (any role) | anonymous |
|--------|:-------------:|:-----------------------:|:---------:|
| read (`read`, `for_user`, `unread_for_user`) | ✅ | 🔎 nothing | 🔎 nothing |
| `mark_read`, `mark_unread` | ✅ | ❌ | ❌ |
| `notify` (create) | ❌ | ❌ | ⚙️ actor-less only |
| `unread_about` (the notifier's duplicate check, #1785) | ❌ | ❌ | ⚙️ actor-less only |
| `about_check` (the notifier's duplicate check for one read-back check, #3980) | ❌ | ❌ | ⚙️ actor-less only |
| `forget_actor`, `forget_recipient` (erasure: blank the actor on others' rows; delete the erased account's own, #2514) | ❌ | ❌ | ⚙️ actor-less only |
| `refresh` (replace a collapsing unread row's `title`, `excerpt` and `details`, #2229) | ❌ | ❌ | ⚙️ actor-less only |

`authorize_if expr(user_id == ^actor(:id))` is the whole read policy, and this
is the one resource in the tree with **no admin bypass at all**. A notification
list is a reading history — who was named in which review note, which drafts
someone is watching — and a platform admin has no operational need for it. The
sibling `Accounts.PushSubscription` *does* have an admin bypass (an operator
has to be able to see where a device came from); this deliberately does not.

`notify` is the notifier's write, and it addresses somebody *other* than
whoever acted, so it cannot be authorized against the acting user. Rather than
calling it with `authorize?: false`, it is gated `forbid_if actor_present()` +
`authorize_if always()`: the policy still runs and still decides, so an
authenticated caller that reaches the action is refused by a rule a reader can
see. `KilnCMS.Notifications.record_in_app/1` is the only caller.

`refresh` is on the same terms (#2229). A backup notice collapses like a
registration notice, but says the newest run: while a recipient's
`:backup_failed` or `:backup_partly_offsite` row is unread, the next one
replaces its `title`, `excerpt` and `details`
(`KilnCMS.Notifications.record_in_app_refreshing/1`, under the notifier's
advisory lock) instead of writing a second row. It accepts nothing else, so
it can't change who a row is for, its anchor or its read state. Marking a
backup notice read when its run recovers
(`KilnCMS.Notifications.mark_backup_recovered/2`) and when the Backups page
opens is done as the recipient, through `unread_for_user` and the
recipient-only `mark_read`.

`unread_about` is the one read on the same terms, and for the same reason: before
writing a review request, publish notice or return to draft, the notifier asks
whether that recipient already has the same one waiting unread for the same
document, and writes nothing if so (#1785). It answers about a recipient who is
not the caller, so it is actor-less only. The self-only read policy names its
three actions rather than `action_type(:read)`, so a read added later matches
no policy and is refused until it gets one.

`about_check` is `unread_about` for a notice about one read-back check (#3980):
whether the recipient already has the row about that check, read or not, so a
job that runs twice writes it once
(`KilnCMS.Notifications.record_once_per_check!/2`). Marking such a notice read
when a newer check opens or verifies
(`KilnCMS.Notifications.mark_still_shown_read/4`) is done as the recipient, as
for a backup notice.

An actor-less *read* (of the three self-only reads) is fail-closed for free: `^actor(:id)` templates to `nil`,
the filter reduces to `user_id == NULL`, and no row satisfies it.

Org-scoped (`multitenancy strategy :attribute, attribute :org_id`) — a user who
edits two sites sees each site's notifications in that site's console only.

## Saved views — `CMS.SavedView` (#1593)

| Action | admin | editor (owner) | editor (not owner) | viewer | anonymous |
|--------|:-----:|:--------------:|:------------------:|:------:|:---------:|
| read (`read`, `visible`) — private view | ✅ | ✅ | 🔎 nothing | 🔎 nothing | 🔎 nothing |
| read — shared view | ✅ | ✅ | ✅ | 🔎 nothing | 🔎 nothing |
| `create` (private) | ✅ | ✅ | — | ❌ | ❌ |
| `create` / `update` with `shared: true` | ✅ | ❌ | ❌ | ❌ | ❌ |
| `update`, `destroy` — private view | ✅ | ✅ | ❌ | ❌ | ❌ |
| `update`, `destroy` — shared view | ✅ | ❌ | ❌ | ❌ | ❌ |

A saved view is a named filter on the content list, so it is an editor's
resource: `forbid_unless OrgEditor` heads every policy. An editor manages their
own private views; sharing a view with the whole site, and editing or deleting
a shared one, is an admin's (`OrgAdmin` bypass), so the team's view cannot be
renamed out from under it by one member. Org-scoped like every console row: a
view saved on one site is never listed on another. Erasing an account deletes
its private views on every site as part of the erasure (`authorize?: false`,
filtered to that owner, #2514); its shared views stay.

## Webhook deliveries — `WebhookDelivery`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `recent`), `create`, `record_attempt`, `mark_recovered`, `scrub_payload`, `destroy` | ✅ | ❌ | ❌ | ❌ |

Delivery history is admin-only. The delivery pipeline writes the row and its
attempts as the system actor (never `destroy`), and the `prune_deliveries` and
`scrub_retraction_payloads` AshOban triggers run under the
`AshObanInteraction` bypass.

## Propagation records — `Propagation`

| Action | admin | editor | viewer | anonymous |
|--------|:-----:|:------:|:------:|:---------:|
| read (`read`, `completed_since`, `open_since`), `open`, `settle_cdn`, `complete`, `destroy` | ✅ | ❌ | ❌ | ❌ |

Propagation records (#1927) are admin-only. The webhook pipeline opens and
settles them and the CDN purge worker records the purge half, each as its
system actor (never `destroy`); the `prune_propagations` AshOban trigger runs
under the `AshObanInteraction` bypass.

## Read-back checks — `ReadbackTarget`, `ReadbackCheck`

| Resource | Action | admin | editor | viewer | anonymous |
|----------|--------|:-----:|:------:|:------:|:---------:|
| `ReadbackTarget` | read, create, update, destroy | ✅ | ❌ | ❌ | ❌ |
| `ReadbackCheck` | read | ✅ | ❌ | ❌ | ❌ |
| `ReadbackCheck` | `open`, `acknowledge`, `record_look`, `supersede`, `mark_not_delivered`, `requeue`, `expire`, `destroy` | ❌ | ❌ | ❌ | ❌ |

A read-back target (#3951) is an admin's approval for Kiln to fetch one page
address per webhook endpoint and content type; the endpoint and the target must
both belong to the request's site. An update is refused when the stored address,
condition or switch is no longer what the admin was shown, unless it only
switches the target off. What the pages then showed is written by the
webhook pipeline's system actor alone, and no person can write or delete a
result. The `prune_readback_checks` AshOban trigger runs under the
`AshObanInteraction` bypass.

When a withdrawal's check ends with the page still showing the document,
`KilnCMS.Readback.StillShownWorker` tells the same admins of the check's site as
hear of a failing webhook (`KilnCMS.Webhooks.HealthNotice.recipients/1`, #3980).
It reads the check as `Webhooks.system/0` and the site as `Accounts.system/0`,
both with `authorize_with: :error`, so a refused read fails the job instead of
passing for "no check". `User.notify_on_webhook_failure` mutes the email only.

## The API-key axis

Role and audience are not the only axes. An actor authenticated by a `kiln_…`
API key carries an immutable **access scope** (`:read`, `:read_write` or
`:draft_write`), and three checks gate on it:

| Check | Matches |
|---|---|
| `KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess` | an API-key actor whose key is *not* `:read_write` — i.e. a `:read` key, or any key whose record cannot be inspected (**fails closed to read-only**) |
| `AshAuthentication.Checks.UsingApiKey` | *any* API-key actor, regardless of scope |
| `KilnCMS.Accounts.Checks.DraftWriteKey` | an actor whose key is `:draft_write`, in three modes: `:any` (also the `forbid_if` on `Security.PostureReport` and `Security.PluginHealthReport`), `:outside_allowlist` (the `forbid_if` on `Content`), `:within_allowlist` (the grant inside `EditableContentType`'s policy) |
| `KilnCMS.Accounts.Checks.McpKeyWithoutLiveWrites` | an `/mcp` call (`kiln_surface: :mcp`, or AshAi's tool-listing probe) by an API-key actor whose key is not a `:read_write` key minted with `live_writes: true`. A key record that cannot be inspected matches (fails closed). Never matches off `/mcp` |

Applied as `forbid_if` clauses placed **before** the `OrgAdmin` bypass, so a key
minted on an admin account cannot skip them:

| Resource | `create` / `update` | `destroy` | `purge` (hard delete) |
|---|---|---|---|
| `Page`, `Post`, `Entry` | forbid `ApiKeyWithoutWriteAccess` | forbid `ApiKeyWithoutWriteAccess` | forbid **any** API key |
| `MediaItem`, `Tag`, `TagGroup`, `Category` | forbid `ApiKeyWithoutWriteAccess` | forbid **any** API key | — |
| `Tagging`, `ContentLink`, `RelatedLink` | forbid `ApiKeyWithoutWriteAccess` (all write types) | — | — |
| `Tag`, `TagGroup`, `Category` `update`; `ContentLink` `create_link`, `update_link` | also forbid `McpKeyWithoutLiveWrites` | — | — |

`ApiKeyWithoutWriteAccess` is untouched and still matches a `:draft_write` key,
so **every resource above refuses it** — media, taxonomy, menus, links — except
`Page`/`Post`/`Entry`, which carve it back in through `DraftWriteKey` (#2273):

| `:draft_write` on content | |
|---|---|
| Allowed | `create`; `update` and `autosave` of a row that is `state == :draft` AND `author_id ==` the key owner |
| Refused | everything else, by allowlist: every other update action (`submit_for_review` included: a human moves work into review), publish/unpublish/schedule/archive, `destroy`, `purge`, a published row (also "Live · draft"), an in-review or archived row, another author's draft, any `scheduled_at` change |
| Ordering | the `forbid_if ... mode: :outside_allowlist` sits ABOVE the `OrgAdmin` bypass, so promoting the key's owner after mint widens nothing |
| Mint | admin-only; lifetime capped by `:draft_write_key_max_ttl_days` (default 30); owner must have no editor/admin tier (defense in depth, `Validations.DraftWriteKey`) |
| Rotate | `ApiKey :rotate` (`POST /api/keys/rotate`): only the `:draft_write` key itself, unrevoked, unexpired, inside the admin-set `rotatable_until` (`RotatableDraftWriteKey`; admins and every other actor refused). No input; the successor copies owner, scope, name, networks and window, expires at `min(now + TTL cap, rotatable_until)`, and the presenting key is revoked under a row lock in the same transaction. Reuse of a rotated-away key on that endpoint (after 120 s) revokes the lineage and mails platform admins (`ApiKeyReuse`) |
| Reads | published, audience-permitted content plus the key owner's **own drafts** (`DraftWriteOwnDrafts`, so a PATCH can load its row). Version history: only versions of such drafts, nothing for a viewer-tier owner via the revisions API. That scope is per owner, so a second key on the same owner reads the first key's draft history (and coalesces its autosaves over it); the per-key provenance fields are therefore never written to version `changes` (`ignore_attributes`). A promoted owner reads as that role |
| Preview links | `POST …/preview-token` is bounded to drafts the key's owner authored, on top of the editor-tier gate (`PreviewToken.mint/3`); a viewer-tier owner mints none |
| Links | a draft cannot set tags, category or related links (those writes are refused to the key) |
| Provenance fields | `created_via_key_id`, `created_via_key_name`, `on_behalf_of` on `Content` are public attributes behind **field policies**: visible to `ReadableContentType` (editor/admin tier) and to a `:draft_write` key for drafts it created (`DraftWriteOwnProvenance`); everyone else (anonymous, preview-link, viewer tier, another key) gets them omitted (JSON:API) or null (GraphQL). `field_policy :*` is `authorize_if always()`, so no other field changes |

The net rule: a `:read` key may read whatever its owner may read and write
nothing; a `:read_write` key may author as its owner, and over `/mcp` may
update taxonomy or write payload links only when minted with `live_writes`; a `:draft_write` key may only create and edit its own drafts; **no** key may hard-delete
anything, whoever owns it.

## Block field policies — `editable_by`

A third, finer axis sits *inside* the block tree. A `Kiln.Block` field may
declare `editable_by: [roles]` (`Kiln.Block.Policy`); absent that, any editor
may edit it, and admins may edit everything. Today `KilnCMS.Blocks.Quote`
declares `field :featured, editable_by: [:admin]`.

Enforcement is at the resource boundary, not in the UI:
`KilnCMS.CMS.Changes.EnforceBlockFieldPolicy` runs on every content create and
update, so the write API's `block_tree` argument, MCP tools and GraphQL
mutations are all covered — not just the editor form, which additionally filters
the fields it renders. An existing block (matched by id) may keep whatever value
it already had; a new block must carry the field's declared default.

Omitting a restricted field is not the same as setting it to its default, and
used to be treated as if it were: a **wholly id-less** tree that leaves the
field out now fails when any stored block of that type holds a non-default
value, rather than silently clearing it (#566). The remedy the error names is
to send each block's id — a tree carrying ids is judged block by block as
before, so inserting a new block beside a restricted one is unaffected.

Nested children of a `columns` block are raw maps rather than union members, so
they get no `uuid_primary_key` of their own. They are covered first by requiring
the whole tree's multiset of role-restricted non-default nested values to be
identical before and after a non-admin write (#774): such a value can be neither
introduced nor dropped, but a column already holding an admin-set value may be
resubmitted unchanged.

A count alone cannot say *which* child holds a value. The content editor stamps
each nested child an `"id"`, and where those ids exist the check binds each
admin-set value to the child holding it (#865): a child returning under a known
id must return with that id's value, and a child that held a restricted
non-default value must return under the same id still holding it. Independently,
an id naming **two** children in one submission is always refused — that
collision would otherwise let a decoy satisfy the binding while the rendered
child lost the value.

The binding is **required, not gated** (#954, #865): an id-less submission
against an identified stored tree is refused, not silently downgraded to the
count-only multiset. `KilnCMS.CMS.Calculations.BlockIds` is what makes that
enforceable — it's what closed the gap that used to require gating (nested
child ids were unreadable on a draft) — and it, along with the two narrow
carve-outs that remain (`restore_version`, and a stored tree whose children
never had ids to begin with), is documented in full at
`KilnCMS.CMS.Changes.EnforceBlockFieldPolicy`'s moduledoc rather than
repeated here.

See residual risk 9 in [`threat-model.md`](threat-model.md) for what this does
and does not guarantee — in particular that a wholly id-less stored tree keeps
the re-target until stamped, and that reusing another block's id remains open.

## Coverage

Every resource registered in `:ash_domains` appears above.
`test/kiln_cms/policy_coverage_test.exs` fails the build if a resource is ever
added without `Ash.Policy.Authorizer` and a `policies` block — the failure mode
that matters, since a resource with no authorizer is not merely unprotected but
silently world-writable.
