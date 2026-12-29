# Granular RBAC

Kiln's editorial roles are `:admin` / `:editor` / `:viewer`. Granular RBAC
([issue #332](https://github.com/The-Verscienta/kiln_cms/issues/332)) adds
finer axes on top, so a blog editor can't touch marketing pages.

**Status: shipped — Phase 1 and Phase 2 slices 1–4, plus per-org tiers
(#419).** The sections below are in the order they landed; read this summary
for the current model.

## The model today

| Axis | What it scopes | Section |
|---|---|---|
| **Tier** (`:admin`/`:editor`/`:viewer`) | the capability level, **per org** — a membership's `role` | Per-org capability tiers |
| **`editable_types`** | which content types an editor may create and update | Phase 1 |
| **`readable_types`** | which types' drafts / in-review / archived content an editor sees, and which types' comments and tasks they see and work on | Phase 2, slice 2 |
| **`field_grants`** | which attributes an editor may change, per type | Phase 2, slice 3 |
| **Custom `Role`** | a named, org-owned bundle of the three scope axes | Phase 2, slice 4 |
| **`audiences`** | which *published*, audience-gated content a consumer can read — a separate axis from editorial scope | [memberships.md](memberships.md) |
| **Temporary tier** (`granted_role`) | a *higher* tier that expires on its own, on the membership or the user | Temporary tiers |

Each scope axis lives on the org membership (`KilnCMS.Accounts.OrgMembership`),
on its custom role, and on the user; the effective value resolves
membership → role → user, first non-empty wins (for `field_grants`, per type:
the first level that has the type's key wins, even with `[]`). Admins bypass
the scope axes.
Everything is managed per org at **`/editor/team`** (platform admins only); the user-level
columns are the single-org fallback, set through `:manage_access`.

## Phase 1: `editable_types`

Each user has an **`editable_types`** list (on `KilnCMS.Accounts.User`) — the
content types an editor may **create and update**:

- **Empty (the default)** — no restriction; the editor may author every type.
  Existing editors are therefore unchanged.
- **Non-empty** (e.g. `["post"]`) — the editor may author only those types;
  create/update on any other type is forbidden.

Admins **bypass** this entirely (they can author any type), and viewers/anonymous
callers never gain authoring access. The type name is the resource's
`__kiln_content_type__` (`"page"`, `"post"`, project types, and `"entry"` for the
dynamic (D17) types as a group).

## How it's enforced

A single policy check, `KilnCMS.CMS.Checks.EditableContentType`, replaces the
"is an editor" authorization on the content **create/update** policy in the
`KilnCMS.CMS.Content` macro. Because every content type is built from that macro,
the scope applies uniformly to compiled and project types with no per-type code.

The scope is judged on the site being worked in: a member of a non-default site
is held to the `editable_types` of their membership on that site. The content
list's **New** buttons and the translations dashboard's Missing chips and
translation actions follow the same site, so they offer what the policy allows.
An editor who reaches **New** for a type outside their list anyway (an old
link, or a grant removed while the page was open) lands on the access-denied
page, which names the type and says it is added under **Team** (see
[When someone is turned away from a console page](account-administration.md#when-someone-is-turned-away-from-a-console-page)).
In code, `KilnCMS.Accounts.Scoping.permitted?/4` and `explicitly_permits?/4`
take as their second argument a bare org id, an `%Organization{}`, or a query,
changeset, action input or map carrying `:tenant`; `nil` or a tenant-less
subject means the default site, and any other shape (an integer, an atom, a
list) raises `ArgumentError`.

Phase 1 scoped authoring only; read scoping arrived with `readable_types` in
Phase 2, slice 2 (below).

## Managing it

Per org, use **`/editor/team`** (Phase 2, slice 4, below).
The user-level columns — the fallback for accounts without a membership — are
set through the `:manage_access` action (alongside `role` and `audiences`):

```elixir
KilnCMS.Accounts.manage_user_access!(user, %{editable_types: ["post"]}, actor: admin)
```

## Phase 2, slices 1+2 (shipped)

**Membership-resolved scoping (slice 1).** With multi-tenancy (#336), the
scope axes live on `KilnCMS.Accounts.OrgMembership` too, so one account can be
a blog editor on site A and unrestricted on site B. The policy checks resolve
the *effective* scope via `KilnCMS.Accounts.Scoping`: a **non-empty**
membership scope for the request's org wins; otherwise the user column applies
(the single-org fallback — existing deployments are unchanged). A tenant-less
request resolves against the default org, the same org its writes stamp.

**Affiliation is fail-closed.** A user who holds memberships gets **no**
editorial scope on an org they have no membership for — the org resolves from
the client-controlled host, so falling back to the (typically empty =
unrestricted) user column there would let a scoped editor escape their
restriction by switching hosts. Accounts with no memberships at all (pre-#336
data) keep the user-column behavior everywhere. Affiliation is memoized per
process for a few seconds, so the several checks in one request cost one
lookup.

**A membership that cannot be read is not "no membership".** When the database
does not answer the lookup, `Scoping` raises
`KilnCMS.Accounts.Scoping.LookupError` instead of falling back to the user
column, and the action fails. A check before the write changes nothing. After a
content write the membership can be read once more, to decide which fields the writer
is shown; if that read fails, the write is already stored and the caller still
gets the error. A page, a JSON:API request and an
MCP request are answered with a `503`, not a refusal; the API error's code is
`temporarily_unavailable`, which GraphQL gives as a top-level error when the check
came before the operation. Nothing is memoized, so the next request asks again.
API clients should [look before they repeat a
write](json-api.md#retrying-a-write-safely).
`Scoping.audiences/2` answers `[]` instead, so a signed-in reader still gets the
public pages, without their gated ones. On a site whose second-factor policy or
idle timeout needs the tier, the public pages are served as to a visitor while
the read fails, and the session is kept. A platform admin needs no lookup.
Background jobs use `Scoping.fetch_tier/2`, which returns the error, so a job
that acts on a tier fails or retries rather than recording that the person lost
their access.

**Read-axis scoping (slice 2).** `readable_types` (same shape and defaults as
`editable_types`, on both the user and the membership) scopes **editorial
visibility**: for types outside a non-empty scope, an editor no longer sees
drafts/in-review/archived content — they read those types like any signed-in
consumer (published, audience-gated). Published visibility is never narrowed;
the consumer-facing audience axis is untouched. Enforced by one policy check,
`KilnCMS.CMS.Checks.ReadableContentType`, replacing the editors-see-everything
grant in the Content macro's read policy **and** in the PaperTrail version
policies — a version's `changes` carry the full document snapshot, so history
follows the same scope as the document. Set via `:manage_access` (user) or
the membership, like the other axes.

Interplay with the write axis: an **explicit** `editable_types` entry implies
editorial visibility for that type (restricting reads never revokes granted
authoring), but an *empty* (unrestricted) editable scope does not widen reads
— it would dissolve every read restriction. When scoping `readable_types`,
scope `editable_types` alongside it.

**Comments and tasks follow the read scope.** A comment or task stores its
content's type name, and an editor reads and works on it only when that type
is in their editorial read scope: their `readable_types` plus any explicit
`editable_types` entry, or every type when `readable_types` is empty. This is
decided by type, so it holds on published documents too: an editor scoped to
posts can read a published page but not its discussion or tasks. Admins see
every type; viewers see none. The same rule picks who can be `@`-mentioned,
who can be assigned a task, and who is mailed about either
(`KilnCMS.CMS.EditorialReadScope`; see
[Who can see a discussion](comments.md#who-can-see-a-discussion)).

## Phase 2, slice 3 (shipped) — per-field write grants

`field_grants` (user + membership, same membership-wins resolution) maps a
content-type name to the attribute names an editor may **change** on existing
documents of that type — `%{"post" => ["title", "blocks"]}`. No entry for a
type means no per-field restriction. An **empty list** is a restriction, not
its absence: `%{"post" => []}` lets the editor change *no* field of an
existing post (creating posts and running workflow verbs still work).

An **admin-defined (dynamic) type is named by its own name**, not by `entry` —
`%{"recipe" => ["title"]}` binds recipes and nothing else (#927). This differs
from `editable_types`, which still groups every dynamic type under `entry`; the
two axes are resolved by different code, and only the field axis is per-type
today. Note the failure mode this fixed: a key that resolves to nothing reads as
*no restriction*, so a grant naming a type the resolver could not match failed
**open** rather than closed. Enforced by one generic change,
`KilnCMS.CMS.Changes.EnforceFieldGrants`, on every update action in the
Content macro (not Ash `field_policies`, which gate reads — write-gating
inspects the changeset).

Deliberate semantics:

- Only **user-supplied, actually-changing** input violates — the editor form
  posts every field on save, and resubmitting unchanged values must pass.
- Workflow transitions (`submit_for_review`, …) carry no content attributes
  and pass untouched: a grant scopes *what* may be edited, not *which verbs*
  run (verbs have their own policies).
- The headless `block_tree` argument writes the `blocks` attribute, so it
  requires the `"blocks"` grant. The block tree is **one attribute** —
  sub-block grants are out of scope (`Kiln.Block.Policy`'s schema-declared
  `editable_by` covers block-field granularity in the editor).
- Relationship arguments (tags, related links) are curation, not attributes —
  ungoverned by grants.
- **Changing an entry's type is held to both types' grants.** An update that
  sends another `type_definition_id` must find that key, and every other field
  it changes, in the old type's list and in the new type's; a type the editor
  has no list for limits nothing. The team page doesn't offer
  `type_definition_id` (the content editor never changes a type), so an editor
  who moves entries through the API needs it added to `field_grants` from code.
  What the entry takes along is in
  [Change the type of an entry](extending-content.md#change-the-type-of-an-entry).
- **A grant outlives its type.** Entries of an archived type stay editable, and
  the type's `field_grants` and `field_read_grants` still apply to them. If
  Kiln can't tell which type an entry has, an editor with any such list is
  treated as allowed none of its fields.
- Creates are ungoverned: authoring a *new* document is gated by
  `editable_types`; grants refine stewardship of existing content. The one
  exception is **duplication** (`KilnCMS.CMS.Duplication`), the only create
  that carries *another record's* values: a field-granted editor's copy carries
  only the attributes their grant names (blocks only with the `"blocks"`
  grant). Two attributes are exempt — `title`, because the copy needs one to
  exist, and `audience`, because dropping it would fall back to the `:public`
  default and quietly *widen* access to a gated body. Links stay ungoverned
  there too.
- `custom_fields` as a bare key grants every custom field, as before. A
  single custom field, a group or one sub-field of a group is granted with a
  dotted key (`custom_fields.<name>`), and the private ones can also be hidden
  from an editor: see
  [Per-custom-field grants and read restrictions](#per-custom-field-grants-and-read-restrictions).
- **Version restores require full field access**: `restore_version` rewrites
  the whole document from a snapshot (via force-changes the param inspection
  can't see), so any editor under a field grant for the type is refused the
  verb outright. So is an editor with a read restriction on the type (below):
  a restore would overwrite the values they cannot see.
- Grant maps resolve **per type key** across the levels (membership → role →
  user): an override for one type never discards another level's restriction
  on a different type. A key falls through only when it is absent; a `[]` at
  the membership stops resolution there, so it overrides a role's list for
  that type.

## Per-custom-field grants and read restrictions

Custom fields (see [extending-content.md](extending-content.md)) can be granted
one at a time, and a private custom field can be hidden from some editors.
Both live on the same three levels as the other axes (membership, custom
role, user; the first level that names the type wins), and both apply to
editors only: admins are exempt, and so are system and actor-less writes.

### Write: `field_grants` keys

An entry in a type's `field_grants` list can be:

| Entry | Lets the editor change |
|---|---|
| `custom_fields` | every custom field (the original grant, unchanged) |
| `custom_fields.<name>` | that one top-level field |
| `custom_fields.<group>` | a whole group field, including adding, removing and reordering its rows |
| `custom_fields.<group>.<sub>` | that one sub-field, in every row of the group |
| `custom_fields.<flexible>` | a whole Flexible content field: every item, and adding, removing and reordering them |
| `custom_fields.<flexible>.<item type>` | the items of that one item type: edit, add and remove them. Not the items of other types, and not reordering |
| `access_password` | set, change or remove the page's passphrase lock. Not an attribute (the editor sends it as an argument), so no other entry covers it: an editor with a `field_grants` list for the type needs this entry to touch the lock |

Field names are lower-case letters, digits and underscores, starting with a
letter, so the dot is unambiguous. Saving a role with a malformed entry
(`custom_fields.Name`, `custom_fields.a.b.c`) is refused, instead of silently
granting nothing. Whether the name is a real field is not checked at save: a
stale name is shown as "(not found)" in the pickers. Link fields are not
granted on their own (they ride on the reference they belong to), and computed
fields are never written by anyone.

- **Only the keys the editor changes are judged**, among the fields they can
  read. Re-sending a stored value,
  in whatever spelling the form uses, is not a change, so saving a document
  whose other fields are out of the editor's reach works. A change outside the
  grant is refused with "custom_fields.price cannot be changed: outside your
  field grant for this content type" (the key named is the one that failed).
- **Creates are held to the keys too, but only for a role that lists a
  `custom_fields.*` entry.** A key outside the grant may carry only its
  default on a new document. A role with just the bare `custom_fields` key (or
  none) keeps the old rule: creating a document is ungoverned.
- **A flexible field is judged item by item.** Items are matched by their
  `_id`, so inserting one is not a reorder. A changed, added or removed item
  needs the entry for its type; an item whose type changes needs both; putting
  the surviving items in a different order needs the whole-field entry. A
  change anywhere inside an item, including its nested items, is a change to
  that item's type. Copies and imports carry only the items of the granted
  types. The console shows a flexible field read-only unless the whole field is
  granted (the same as a group with only sub-field entries); the grant is
  enforced on every write path.
- **A hidden field cannot be sent at all** (below), on a create or an update.
  Any value for it, the stored one and a blank included, is refused with
  "custom_fields.notes cannot be changed: outside your field grant for this
  content type", and nothing is written. Leave the key out: an update keeps
  the stored value, and a create gets the field's default. A client that sends
  back the `custom_fields` it read is fine, because a hidden field is not in it.

### Read: `field_read_grants`

`field_read_grants` is a map of type to the private custom fields the editor
may see, with the same type keys as `field_grants`:

```elixir
%{
  field_grants: %{"post" => ["title", "custom_fields.summary"]},
  field_read_grants: %{"post" => ["custom_fields.internal_notes"]}
}
```

- A type with no key is unrestricted. `[]` hides every private field of the
  type. `"custom_fields"` shows all of them, and `custom_fields.<name>` one.
- **A field the editor may write is always readable.** Reading is implied by
  the write grant.
- **Only top-level `private: true` fields can be restricted.** A field that is
  not private is world-readable on published content, cached anonymous
  responses and fired artifacts, so hiding it from one role would promise
  something Kiln cannot deliver. Group sub-fields cannot be private, so they
  cannot be hidden (they can still be write-granted).
- **A read-granted field can't stop being private.** Switching it to public in
  the field definition is refused ("can't be turned off while a role or
  member's read grant for this type names the field"); remove it from the role
  or member first. Saving a read grant that names a field that exists but is
  not private is refused too ("... is not a private custom field of ...").
- **The editor does not see a hidden field anywhere**: not in the document
  form, the content list's columns, filter, sort and CSV/JSON export, version
  history and diffs, nor in JSON:API, GraphQL and MCP responses (mutation
  responses and subscription pushes included). Filtering or sorting on a hidden
  name answers like an unknown field. An editor from whom any type on the site
  hides a field can't filter or sort by the whole `custom_fields` map either,
  on content or through a category, tag, tag group or media item. A restricted
  editor's save leaves hidden values exactly as stored.
- **History goes by the type at the time.** For an entry that has changed type,
  each version is shown under the grants for the type it had when the version
  was written.
- **A field they can read but not change is shown read-only** in the editor
  ("Your role can see this field but not change it."). This now also applies to
  an editor holding an old whole-attribute grant that omits `custom_fields`.
- **Version restore is refused** for an editor with a read restriction on the
  type, with the same message as for a field grant.
- **Duplicates, translations, copies and imports** carry only the custom
  fields the actor may write; hidden and unwritable values are left out.
- **Known limit: a hidden required field blocks creating.** If a private field
  that is `required` is hidden from the editor, their create, copy or import
  of that type fails validation, because they cannot supply the value.
  Either make the field optional, or let that role read it.

**Actor-less surfaces are unaffected, and need not be.** Fired artifacts,
webhooks, the change feed, RSS and the `kiln_reporting_v1` SQL views read as no
Kiln user and already leave out every `private` field
(see [reporting.md](reporting.md)), so a read restriction only narrows *which
editors* see a private field.

### Restrict custom fields on a role

Start on `/editor/team` as a platform admin, in the **Custom roles** section,
on a role (or **Edit** on a member) whose type has custom fields. A private
custom field must exist on the type for the read picker to appear.

1. Open the type's row under **Field grants** and choose **Only these fields**
   in **Fields of Post** (for example).
2. Under **Individual custom fields**, tick the fields they may change. A
   group's own box lets them add, remove and reorder its rows; the indented
   boxes beneath it change one sub-field in every row. A flexible field's own
   box covers all its items, and the boxes beneath it are its item types (edit,
   add and remove the items of that type). Leave all of them
   unticked and tick **Custom fields (all of them)** for the old all-or-nothing
   grant.
3. Below, in **Custom fields they can read**, choose **Only these private
   fields** and tick the private fields they may see (or **All private
   fields**). **None of them** hides every private field; on a role the first
   choice is **All private fields** (no restriction), on a member it is the
   inherit choice.
4. Click **Add role** on a new role, or **Save** on an existing role or
   member. The role's row summarizes the scope, for example
   `fields: Post: title, custom_fields.summary · can read: Post: custom_fields.internal_notes`.

| Message | Meaning |
|---|---|
| "Pick at least one field, or choose None of them." | **Only these private fields** with nothing ticked. |
| "... is not a valid field name for ..." | A `field_grants` or `field_read_grants` entry is malformed. |
| "... is not a private custom field of ..." | A read grant names a field that is not private. |
| "custom_fields.<name> cannot be changed: outside your field grant for this content type" | The editor changed a field outside their grant, or a client sent a field that is hidden from them. Leave the key out. |

## Phase 2, slice 4 (shipped) — custom roles + `/editor/team`

**Custom roles.** `KilnCMS.Accounts.Role` is a named, org-owned bundle of the
three grant axes — define "Blog editor" once, assign it to memberships via
`role_id`. Resolution becomes membership-attribute → role-attribute →
user-column (non-empty wins at each level), so a membership can still override
its role per axis. Deleting a role nilifies assignments (members fall back to
their own scope), and drops the open pages and sockets of everyone who held it, as
an edit of the role does, so they reconnect under what is left to them. The
capability *tier* (`:admin`/`:editor`/`:viewer`) stays
on the user — a custom role refines an editor's scope, it does not replace the
tier, and the built-ins therefore need no seeded rows: a membership without a
custom role simply has no extra restriction bundle.

**Team UI.** `/editor/team` (platform admins only; an admin of one site is sent
to the access-denied page) manages the current org's members —
add by email (an address with a confirmed account is added, any other is
[invited](account-administration.md#invite-someone-to-a-site)), set tier / custom role / per-member scope
overrides, grant a temporary tier, remove — and its custom roles. The three
scope axes are set with pickers (#2141): content types are ticked from the
site's own list, and each content type's field grant is a choice between no
restriction, **Only these fields** and **No fields**. Roles and memberships
themselves are changed by platform admins only (`/editor/team`'s policies, as
in [memberships.md](memberships.md)).

What the pickers store:

| Picker choice | Type axis stores | Field grant for the type stores |
|---|---|---|
| **No restriction from this role** (role) / **Inherit (custom role, then account)** (member) | `[]` | no key |
| **Only these types** / **Only these fields** | the ticked list | the ticked list |
| **No fields (can't change existing documents)** | — | `[]` |

- **Only these…** with nothing ticked is refused, never saved as `[]`: on a
  type axis `[]` means *no restriction*, so an empty pick would silently widen
  the axis to every type.
- Built-in types are ticked one by one. Every custom (dynamic) type is one
  choice, **Custom content types (all of them)**, stored as `"entry"`,
  because `editable_types` and `readable_types` still group them under that
  key. Field grants list each custom type on its own row, under its own name.
- The fields offered for a type are the ones its edit actions accept, named
  the way enforcement compares them (`title` and `blocks` cover the working
  copy too; `custom_fields` is the grant for all custom fields, and the
  individual custom fields are listed beneath it, see below). Developers
  can read the same list from
  `KilnCMS.CMS.Changes.EnforceFieldGrants.grantable_fields/1`.
- A saved form is **merged onto the stored value**: a stored type name, grant
  key or field name this site no longer recognizes is shown marked
  "(not found)" with its current state and kept on save; unticking it removes
  it. A role saved without any change is not written at all (the page says
  "No changes."), because every role update drops the live connections of
  everyone holding the role.
- **A form opened on older field grants is refused.** If the role's or member's
  field grants changed after you clicked **Edit** (someone renamed a custom
  field, which moves its grants, or another admin saved), **Save** writes
  nothing. The form closes and the page says someone else changed it. Click
  **Edit** again and redo the change. From code, `Accounts.update_role/3` and
  `Accounts.update_org_membership/3` return `Ash.Error.Changes.StaleRecord`:
  read the record again.
- On a member, **Only these…** *replaces* the custom role's list or grant for
  that axis or type — it can widen past the role — and **No fields** overrides
  the role's grant. Under **Inherit**, the form shows what currently applies:
  "Currently inherited: …", taken from the custom role picked in the form, else
  the account.
- Each role's and member's row on `/editor/team` summarizes its scope in the
  pickers' own words, as does "Currently inherited: …" on the type axes: a
  built-in type by its label ("Page", "Post"), `entry` as "Custom content
  types (all of them)", and any other stored key as "<key> (not found)", for
  example `edit: Page, Custom content types (all of them), recipe (not found)`.
  A custom type's own name on a type axis reads "(not found)" because the type
  axes match custom types only through `entry`: such a key allows nothing.
  This is display only: the stored values are still the keys.

### A field rename can copy account grants onto a membership

Per-field grants can be set on the account itself, which applies on every site
where neither the membership nor its custom role has a list for the type. When a
custom field named in such a list is renamed, Kiln writes the account's list for
that type onto the person's membership of the field's site, with the new name
(#3903). They can do there what they could before, and the account's list still
serves their other sites, where the old name may be another field. Write and read
grants are copied separately. A membership or custom role that has its own list,
even an empty one, gets no copy.

**The copy stays.** On `/editor/team` the list shows as the member's own, and from
then on a change to the account's list, or a list added to their custom role, no
longer reaches this member for that type. To go back to following those, edit the
member and set the type to **Inherit**.

An account with no membership on any site follows the rename through its own list
(fields of the default site only). Its open pages reconnect once, so they use the
new name. The person stays signed in.

### Scope a custom role

Start on `/editor/team` as a platform admin, in the **Custom roles** section.

1. In the new-role form, type a **Name** (for example "Blog editor") and an
   optional **Description**.
2. Under **Content types they may edit**, choose **Only these types**. The
   site's content types appear as checkboxes; tick **Post**.
3. Under **Content types they may read in the editor**, leave
   **No restriction from this role**, or choose **Only these types** and tick
   the types whose drafts, comments and tasks members should see. Types they
   may edit are always readable.
4. Under **Field grants**, open the row for **Post** (under **Built-in**). In
   **Fields of Post**, choose **Only these fields** and tick **Title** and
   **Blocks**. To stop members changing a type's existing documents at all,
   choose **No fields (can't change existing documents)** instead.
5. Click **Add role**. The page says "Role added.", and the role's row
   summarizes its scope, for example
   `edit: Post · fields: Post: title, blocks`.
6. Assign the role to members: click **Edit** on a member, pick it under
   **Custom role**, and click **Save**.

The role above stores:

```elixir
%{
  editable_types: ["post"],
  readable_types: [],
  field_grants: %{"post" => ["title", "blocks"]}
}
```

To change it later, click **Edit** on the role's row, change the pickers, and
click **Save**. Saving a role closes every member's open console pages
(their LiveView connections), so a narrowed role takes effect at once; they
stay signed in and reload under the new scope. A `mix kiln.fields.import
--grants` dry run, or an import that rolls back, closes nobody's pages; an
applied import closes them after it commits.

A save, an import or a delete that changes a role's field grants is in the
site's **Security log** as **Role field grants changed**, with who did it, how
many entries and content types changed, and whether the role now allows more
than before ([The security log](security-events.md#what-is-recorded)).

Giving a member a custom role, another one or none is recorded there too, as
**Member custom role changed**, with who did it, the member and the roles' ids,
never their names. Deleting a role records one for each member who held it.

### Override one member's scope

1. On `/editor/team`, click **Edit** on the member's row. A viewer with no
   custom role is listed under **Readers**, below the members, and can be found
   there by email.
2. Each axis starts at **Inherit (custom role, then account)**, with
   "Currently inherited: …" showing what applies now. Choosing a different
   **Custom role** in the same form updates that line.
3. Choose **Only these types** (or, on a field-grant row, **Only these
   fields** or **No fields**) for the axis to override, tick the values, and
   click **Save**. The page says "Saved."

A save that changes the member's own field grants is in the site's **Security
log** as **Member field grants changed**, with who did it, how many entries and
content types changed, and whether the grants now allow more than before
([The security log](security-events.md#what-is-recorded)).

### When the pickers refuse a save

| Message | Meaning |
|---|---|
| "Pick at least one type, or choose No restriction from this role." | A role's type axis is on **Only these types** with nothing ticked. |
| "Pick at least one type, or choose Inherit." | The same, on a member. |
| "Pick at least one field, or choose No fields." | A field-grant row is on **Only these fields** with nothing ticked. |

A refused save writes nothing: the other axes keep their stored values too.

An editor held to a field grant sees "cannot be changed: outside your field
grant for this content type" on a field outside it, and any grant on a type
(including **No fields**) refuses restoring an old version of it: "restoring
a version requires full field access for this content type".

The accounts it can add from — every registration on the instance, with the
platform role, password resets and account removal — are at `/editor/accounts`:
see [Account administration](account-administration.md).

## Per-org capability tiers (shipped — #419)

The membership's `role` is the member's **effective tier on that org**:
`OrgAdmin`/`OrgEditor` policy checks (resolving through the same memoized
`Scoping` affiliation) replace the global-role grants on every org-scoped
resource, and the web layer (route gates, console nav, workflow buttons)
reads `Scoping.effective_tier/2`. Semantics:

- a **platform admin** (`User.role == :admin`) keeps `:admin` everywhere —
  the operator break-glass; user/org/membership administration itself stays
  on the global role (that's where tiers are granted);
- members get their membership tier; affiliated users have **no tier** on
  orgs they hold no membership for (fail-closed, like the scope axes);
- accounts with no memberships at all keep `User.role` (pre-#336 data).
- a membership that is not `:active` (a registration [awaiting approval](account-administration.md#approving-registrations),
  or rejected, #2251) grants **no tier** on its org, and still makes the
  account affiliated.
- an **erased** account (#2774) has **no tier** on any org, whatever its
  memberships hold; erasure demotes them too
  ([Removing an account](account-administration.md#removing-an-account)).

So `/editor/team`'s tier select now *governs*: an org can promote a global
viewer to site editor, or demote a global editor to site viewer, without
touching their other sites.

## Temporary tiers (shipped)

Either tier — the site tier on a membership, or the platform role on the user —
can be granted for a bounded window: "editor on this site until Friday". Two
columns carry it, `granted_role` and `granted_role_expires_at`, and the standing
`role` is never overwritten, so expiry is a comparison rather than a scheduled
write. A loaded `role` is always the standing tier; `Scoping.effective_tier/2`
and `Checks.PlatformAdmin` apply a live grant through
`KilnCMS.Accounts.RoleGrant.effective_role/1` at the moment they decide.

Grant a site tier from `/editor/team` (on the member's Edit panel) and a platform
role from `/editor/accounts`. A grant carries **no scope axes** — it moves the
tier only, leaving `editable_types`, `readable_types`, `field_grants` and the
custom role exactly as they were.

The member's row on `/editor/team` leads with the tier that applies on the site
now, and while a grant is live a line under it says until when and what it
returns to ("Editor is temporary: until …, then Viewer."). See
[See which role applies now](account-administration.md#see-which-role-applies-now).

Full rules: [Account administration](account-administration.md).

## Later phases

- **Per-dynamic-type `editable_types`** (that axis still groups every dynamic
  type under the `entry` key; `field_grants` became per-type in #927).
