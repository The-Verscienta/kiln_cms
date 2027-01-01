defmodule KilnCMS.CMS.ReleaseItem do
  @moduledoc """
  One pending change inside a `KilnCMS.CMS.ContentRelease` (#500): "publish this
  page" or "take this post down", when the release goes live.

  Anchored the soft-polymorphic way every cross-type pointer in Kiln is —
  `content_type` + `content_id`, no foreign key — because content is spread
  across `Page`/`Post` plus every admin-defined dynamic type (D17), which share
  the `Entry` table. `KilnCMS.Firing.ReferenceEdge` is the precedent; `Comment`,
  `Task` and `Consent` use the same `{type, id}` pair.

  ## One open release per record

  > A record can appear in at most one open release.

  That is enforced by the database, not by the application: the
  `:one_pending_per_content` identity is a **partial** unique index over
  `(org_id, content_type, content_id) WHERE status = 'pending'`. Two editors
  adding the same page to two different releases at the same moment is exactly
  the race a check-then-insert loses, and it is the race that produces a
  half-planned campaign nobody can see.

  A partial index cannot reach across to the parent release's `state`, so
  `status` carries the reservation on the item itself and the release's own
  transitions maintain it (`KilnCMS.CMS.Releases`):

    * `:pending` — reserved. Set on add; held while the release is open,
      scheduled, publishing, or failed-and-retryable.
    * `:applied` — the change was made at go-live. Rollback undoes exactly these.
    * `:skipped` — the change was already true when the release fired (someone
      published the page by hand first). Not a failure: the release's desired end
      state holds. Rollback leaves these alone, because the release didn't put
      them there.
    * `:cancelled` — removed from the release, or the release was archived
      without shipping.
    * `:rolled_back` — undone by a group rollback.

  ## Prior state, captured at go-live

  `prior_state` and `prior_version_id` are recorded **before** each item's
  transition runs, which is the only moment they are knowable. They are what
  makes group rollback exact rather than approximate: an unpublish item knows
  which published version was live before it took the content down, so rolling
  back restores *that* body even if someone edited the record while it was dark.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource, AshJsonApi.Resource]

  @statuses [:pending, :applied, :skipped, :cancelled, :rolled_back]

  @doc "Every lifecycle status a release item can hold."
  @spec statuses() :: [atom()]
  def statuses, do: @statuses

  # Read-only over JSON:API beside `KilnCMS.CMS.ContentRelease` (see its
  # `json_api` block for why there are no write routes). Reachable as
  # `/api/json/releases/:id?include=items` or directly, filtered by release:
  # `/api/json/release-items?filter[release_id]=…`. The item names its content
  # the way everything cross-type in Kiln does — `content_type` + `content_id` —
  # so a client resolves the document through the type's own route, under that
  # route's own read policy. `added_by_id` (a User id) is not `public?`.
  json_api do
    type "release_item"

    includes [:release]

    routes do
      base "/release-items"
      index :read
      get :read
    end
  end

  admin do
    resource_group :content
    table_columns [:content_type, :action, :status, :inserted_at]
  end

  postgres do
    table "release_items"
    repo KilnCMS.Repo

    references do
      # Deleting a release takes its items with it — the items have no meaning
      # without the bundle, and the destroy action refuses on any release that
      # actually shipped (`Validations.ReleaseDeletable`).
      reference :release, on_delete: :delete
    end

    # SQL for the partial `:one_pending_per_content` identity, so the generated
    # unique index only constrains rows still reserving their content.
    identity_wheres_to_sql one_pending_per_content: "status = 'pending'"

    custom_indexes do
      index [:org_id, :release_id, :status], name: "release_items_release_status_index"

      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:added_by_id],
        name: "release_items_added_by_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end
  end

  actions do
    defaults [:read]

    create :add do
      description "Add a content record to a release."
      primary? true
      accept [:release_id, :content_type, :content_id, :action]

      validate KilnCMS.CMS.Validations.KnownContentType
      # Granular RBAC (#332) reaches this resource through the `content_type`
      # attribute, not through the resource being written — see the validation.
      # Without it, "add to release" is a hole straight through the type scope,
      # and the release preview link renders whatever went through it.
      validate KilnCMS.CMS.Validations.EditableReleaseContent
      # Inside the write's transaction, with the release row locked, so a
      # go-live claim can't commit between the check and the insert (#2740).
      # `FOR UPDATE`, not the item writes' `FOR SHARE`, so adds to one release
      # take turns and the size cap below counts exactly (#3073).
      validate {KilnCMS.CMS.Validations.ReleaseOpenForEdit, lock: :update},
        before_action?: true

      # A stale/bogus content_id would otherwise sit :pending until go-live,
      # where a single unresolvable item aborts the whole atomic release
      # (`Releases.apply_all/4` rolls back on the first `fetch_record` miss).
      validate KilnCMS.CMS.Validations.ReleaseContentExists
      # Last, because it is the only one that costs a count query — no point
      # paying for it on an add the cheaper checks already refused (#837).
      # In the transaction, and declared AFTER `ReleaseOpenForEdit`: before_action
      # hooks run in declaration order, so the count runs under the add's
      # `FOR UPDATE` and sees every earlier add committed (#3073). It must not
      # lock the release itself; see `ReleaseWithinSizeLimit`.
      validate KilnCMS.CMS.Validations.ReleaseWithinSizeLimit, before_action?: true
      change KilnCMS.CMS.Changes.StampReleaseItemAdder
    end

    update :set_action do
      description "Flip what the release will do to this record: publish or unpublish."
      accept [:action]
      require_atomic? false

      # Editing in place rather than cancel-and-re-add, which is what correcting
      # a mis-picked action used to cost. That round trip is not merely tedious:
      # cancelling frees the content's `:pending` reservation, so between the two
      # writes another release can legitimately claim the record and the re-add
      # fails — leaving the item out of the release an editor was only trying to
      # correct. One update never drops the reservation.
      validate KilnCMS.CMS.Validations.ReleaseOpenForEdit, before_action?: true

      # Only while the item is still a plan. An `:applied` item's action is the
      # historical record of what the release DID, and rollback reads its
      # captured `prior_state` against it. Both guards, doing different jobs:
      # the validation gives the console a readable refusal, and the `filter`
      # puts the same condition in the UPDATE's own WHERE clause so a flip that
      # races the go-live worker onto an item it just applied matches no row
      # (a `StaleRecord` error) instead of rewriting history — the same
      # compare-and-swap shape `ContentRelease`'s `:start` uses, and for the
      # same reason.
      validate attribute_equals(:status, :pending)
      change filter(expr(status == :pending))
    end

    update :cancel do
      description "Remove the item from its release; the content is free again."
      accept []
      require_atomic? false

      validate KilnCMS.CMS.Validations.ReleaseOpenForEdit, before_action?: true
      change set_attribute(:status, :cancelled)
    end

    # System actions, run by `KilnCMS.CMS.Releases` inside the go-live /
    # rollback transaction. Not reachable by any actor (no policy authorizes
    # them) — the release's own admin-gated transitions are the gate.
    update :mark_applied do
      description "System: the item's change was made at go-live."
      accept []
      require_atomic? false

      argument :prior_state, :atom
      argument :prior_version_id, :uuid

      # Compare-and-swap (#2740): only a still-pending item is applied. The
      # release-row lock in `ReleaseOpenForEdit` already refuses a cancel once
      # the release is claimed; this keeps the item row honest on its own. A
      # miss is a `StaleRecord`, which aborts the go-live as a whole.
      change filter(expr(status == :pending))
      change set_attribute(:status, :applied)
      change set_attribute(:prior_state, arg(:prior_state))
      change set_attribute(:prior_version_id, arg(:prior_version_id))
      change set_attribute(:applied_at, &DateTime.utc_now/0)
    end

    update :mark_skipped do
      description "System: the item's change was already true when the release fired."
      accept []
      require_atomic? false

      argument :prior_state, :atom

      change filter(expr(status == :pending))
      change set_attribute(:status, :skipped)
      change set_attribute(:prior_state, arg(:prior_state))
      change set_attribute(:applied_at, &DateTime.utc_now/0)
    end

    update :mark_rolled_back do
      description "System: the item's change was undone by a group rollback."
      accept []
      require_atomic? false

      change set_attribute(:status, :rolled_back)
    end

    # The unvalidated twin of `:cancel`, for `Changes.CancelPendingReleaseItems`
    # and `KilnCMS.CMS.StrandedReleaseItemSweep` (#3072). The first runs from an
    # `after_action` hook on the release's own `:archive`, by which point the
    # release row already reads `:archived` inside the transaction — so
    # `:cancel`'s `ReleaseOpenForEdit` validation would refuse the very write
    # that archiving requires; the second frees items on releases that already
    # closed.
    update :mark_cancelled do
      description "System: the release was closed out without shipping this item."
      accept []
      require_atomic? false

      # Compare-and-swap (#3072), like `:mark_applied`: only a still-pending
      # item is cancelled. An `:applied` or `:rolled_back` item is rollback's
      # record and must never be rewritten from a stale read; a miss is a
      # `StaleRecord`, which both callers take as "already free".
      change filter(expr(status == :pending))
      change set_attribute(:status, :cancelled)
    end

    read :for_release do
      description "A release's items, in the order they were added."
      argument :release_id, :uuid, allow_nil?: false

      filter expr(release_id == ^arg(:release_id))
      prepare build(sort: [inserted_at: :asc])
    end

    read :for_release_with_status do
      description "A release's items in one status (go-live and rollback both scan this)."
      argument :release_id, :uuid, allow_nil?: false
      argument :status, :atom, allow_nil?: false

      filter expr(release_id == ^arg(:release_id) and status == ^arg(:status))
      prepare build(sort: [inserted_at: :asc])
    end

    read :for_releases do
      description "Items across several releases at once (the console's item counts)."
      argument :release_ids, {:array, :uuid}, allow_nil?: false

      filter expr(release_id in ^arg(:release_ids))
    end

    read :pending_in_going_live_release do
      description """
      The pending item, if any, that puts one content record live with a
      release that is scheduled or publishing (`/mcp` edit guard), or in a
      state this release of Kiln does not know, which may be either (#3508).
      """

      argument :content_id, :uuid, allow_nil?: false

      filter expr(
               content_id == ^arg(:content_id) and status == :pending and
                 release.state not in ^KilnCMS.CMS.ContentRelease.not_going_live_states()
             )
    end

    read :pending_for_content do
      description "The open reservation on one content record, if any."
      argument :content_type, :string, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false

      filter expr(
               content_type == ^arg(:content_type) and content_id == ^arg(:content_id) and
                 status == :pending
             )
    end
  end

  policies do
    # No blanket `OrgAdmin` bypass, for the reason spelled out on
    # `KilnCMS.CMS.ContentRelease`: a bypass skips every policy below it, which
    # would let a human call the `mark_*` writes and rewrite the `prior_state` /
    # `prior_version_id` that rollback restores from. `OrgEditor` matches admins
    # too, so nothing legitimate is lost.
    # The release worker (a system actor, #1659) lists a release's items by
    # status, and reads nothing else.
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      forbid_unless action(:for_release_with_status)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :releases}
    end

    # Editors compose a release's contents.
    policy action([:add, :set_action, :cancel]) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
    end

    # The go-live and rollback item writes, which capture the `prior_state` /
    # `prior_version_id` rollback restores from. Only the release worker's
    # system actor is admitted; no person, admin included, may call them.
    policy action([:mark_applied, :mark_skipped, :mark_rolled_back]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :releases}
    end

    # Except `:mark_cancelled`, which the system actor may run (#1659):
    # archiving an unshipped release frees its pending items
    # (`Changes.CancelPendingReleaseItems`, as `KilnCMS.CMS.Bookkeeping.system/0`)
    # — the archiving editor may not reach a `mark_*` write, by the design
    # above. It sets the status alone; `prior_state` / `prior_version_id` are
    # the go-live writes', and those stay the release worker's.
    policy action(:mark_cancelled) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :cms_bookkeeping}
    end
  end

  # Multi-tenancy (epic #336): an item belongs to the same site as its release
  # and its content. `global?: true` keeps the tenant optional.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # Soft polymorphic reference to the content record — not an FK, so it can
    # reach dynamic `:entry` types by name too (matches Comment / Task).
    attribute :content_type, :string, allow_nil?: false, public?: true
    attribute :content_id, :uuid, allow_nil?: false, public?: true

    attribute :action, :atom do
      description "What the release does to this record when it goes live."
      constraints one_of: [:publish, :unpublish]
      default :publish
      allow_nil? false
      public? true
    end

    attribute :status, :atom do
      constraints one_of: @statuses
      default :pending
      allow_nil? false
      public? true
    end

    # Captured immediately BEFORE the item's transition runs — see the moduledoc.
    # `KnownAtom` (#4083): a state a newer release recorded loads as a
    # `KilnCMS.Types.UnknownAtom` instead of failing every read of the item, and
    # rollback refuses it (`KilnCMS.CMS.Releases`).
    attribute :prior_state, KilnCMS.Types.KnownAtom do
      constraints one_of: KilnCMS.CMS.Content.states()
      writable? false
      public? true
    end

    attribute :prior_version_id, :uuid do
      writable? false
      public? true
    end

    attribute :applied_at, :utc_datetime_usec do
      writable? false
      public? true
    end

    attribute :added_by_id, :uuid do
      writable? false
      public? false
    end

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :release, KilnCMS.CMS.ContentRelease do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :added_by, KilnCMS.Accounts.User do
      source_attribute :added_by_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end

  identities do
    # The issue's conflict rule, enforced in Postgres: at most one PENDING item
    # per content record per org. See the moduledoc for why this is a partial
    # index on the item rather than a check against the release's state.
    identity :one_pending_per_content, [:content_type, :content_id] do
      where expr(status == :pending)
      message "is already in another open release"
    end
  end
end
