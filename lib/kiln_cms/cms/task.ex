defmodule KilnCMS.CMS.Task do
  @moduledoc """
  An editorial task (#501, the *ownership* half of editorial collaboration —
  `KilnCMS.CMS.Comment` from #404 is the *discussion* half): "who owns this
  content next, and by when." Kiln's workflow states say what stage content
  is in but never who's on the hook for the next step.

  Anchored the same soft-polymorphic way as `Comment` / `Consent` /
  `HistoryAnchor` — `content_type` + `content_id`, no FK, because it has to
  resolve across compiled content types AND dynamic `:entry` types alike.
  Deliberately lightweight: no sub-tasks, no priority levels, no board — an
  assignee, a due date, a note, and a status.

  ## Block anchoring

  Optionally narrowed one level further by `block_id` — the same stable
  `Kiln.Block` id `Comment` anchors to, and soft for the same reason (blocks
  live in a jsonb array, not a table). `nil` is the original shape and stays
  the default: a task on the whole document. A `block_id` says "this
  *paragraph* is what needs work", which is what turns a block's comment
  thread into accountable follow-up without leaving the block.

  Because the anchor is soft, deleting a block does **not** delete its tasks —
  they become orphans, still readable through `:for_content`, shown with a
  "block removed" label rather than vanishing silently. Nothing cascades.

  A record's open tasks are auto-completed when it publishes (see
  `KilnCMS.CMS.Changes.AutoCompleteTasks`, attached to `:publish` /
  `:publish_scheduled`) — publishing is the natural "done" signal for
  "get this reviewed/finished", and an editor who forgets to close out their
  own task shouldn't leave a stale queue entry behind. Reopening is manual.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  admin do
    resource_group :content
    table_columns [:content_type, :block_id, :assignee_id, :due_on, :status, :inserted_at]
  end

  postgres do
    table "tasks"
    repo KilnCMS.Repo

    custom_indexes do
      # `block_id` trails the content columns rather than getting an index of
      # its own: `:for_content` (three-column equality) still matches on the
      # leading prefix, and `:for_block` gets the whole key. Same single-index
      # shape `Comment` uses for the same pair of reads.
      index [:org_id, :content_type, :content_id, :block_id],
        name: "tasks_content_lookup_index"

      index [:org_id, :assignee_id, :status], name: "tasks_assignee_lookup_index"

      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:assignee_id],
        name: "tasks_assignee_id_account_ref_index",
        all_tenants?: true,
        concurrently: true

      index [:completed_by_id],
        name: "tasks_completed_by_id_account_ref_index",
        all_tenants?: true,
        concurrently: true

      index [:creator_id],
        name: "tasks_creator_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end
  end

  actions do
    defaults [:read]

    # The automation's idempotency probe (docs/content-lifecycles.md): the
    # health sweep re-fires every day a record stays overdue, so the reaction
    # asks this before creating anything. Narrow on purpose — content, kind and
    # open-ness — because that triple is exactly "someone has already been asked
    # to do this and has not done it yet".
    read :open_for_content_kind do
      description "Open tasks of one kind on one piece of content."
      argument :content_type, :string, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false
      argument :kind, :atom, allow_nil?: false

      filter expr(
               content_type == ^arg(:content_type) and content_id == ^arg(:content_id) and
                 kind == ^arg(:kind) and status == :open
             )
    end

    create :assign do
      description "Assign an editorial task on a piece of content."
      primary? true

      accept [
        :content_type,
        :content_id,
        :block_id,
        :assignee_id,
        :due_on,
        :note,
        :auto_complete_on_publish,
        :created_by_rule_id,
        :kind
      ]

      validate KilnCMS.CMS.Validations.AssigneeIsEditor
      validate KilnCMS.CMS.Validations.AssigneeReadsContentType

      # `created_by_rule_id` exists for automation's actor-less calls (see
      # that attribute's docs); a real actor is a human editor, who never
      # speaks for a rule (#1252 review — otherwise unenforced, so any caller
      # with an actor could set it and spoof automation's provenance).
      validate fn changeset, context ->
        with %{id: _} <- context.actor,
             true <- not is_nil(Ash.Changeset.get_attribute(changeset, :created_by_rule_id)) do
          {:error, field: :created_by_rule_id, message: "can only be set by automation"}
        else
          _ -> :ok
        end
      end

      change fn changeset, context ->
        case context.actor do
          %{id: id} -> Ash.Changeset.force_change_attribute(changeset, :creator_id, id)
          _ -> changeset
        end
      end

      change KilnCMS.CMS.Changes.NotifyTaskAssigned
      change KilnCMS.CMS.Changes.BroadcastTaskBlock
    end

    update :update do
      description "Reassign a task, change its due date / note, or re-anchor it to a block."
      primary? true
      accept [:assignee_id, :due_on, :note, :auto_complete_on_publish, :block_id]
      require_atomic? false

      validate KilnCMS.CMS.Validations.AssigneeIsEditor

      # Only on a reassignment: a scope narrowed since must not block a due
      # date change or the task's completion by someone else.
      validate KilnCMS.CMS.Validations.AssigneeReadsContentType do
        where changing(:assignee_id)
      end

      # Reassigning resets the overdue-webhook gate: a task handed to someone
      # new shouldn't stay silently gated by the previous assignee's overdue
      # notice (and a later due-date push past "today" makes it not-overdue
      # again anyway, so the flag would be stale either way).
      change fn changeset, _context ->
        if Ash.Changeset.changing_attribute?(changeset, :assignee_id) or
             Ash.Changeset.changing_attribute?(changeset, :due_on) do
          Ash.Changeset.force_change_attribute(changeset, :overdue_notified_on, nil)
        else
          changeset
        end
      end

      change {KilnCMS.CMS.Changes.NotifyTaskAssigned, only_when: :reassigned}
      change KilnCMS.CMS.Changes.BroadcastTaskBlock
    end

    update :complete do
      description "Mark a task done."
      accept []
      require_atomic? false

      change KilnCMS.CMS.Changes.BroadcastTaskBlock
      change set_attribute(:status, :done)
      change set_attribute(:completed_at, &DateTime.utc_now/0)

      change fn changeset, context ->
        case context.actor do
          %{id: id} -> Ash.Changeset.force_change_attribute(changeset, :completed_by_id, id)
          _ -> changeset
        end
      end
    end

    update :reopen do
      description "Reopen a completed task."
      accept []
      require_atomic? false

      change KilnCMS.CMS.Changes.BroadcastTaskBlock
      change set_attribute(:status, :open)
      change set_attribute(:completed_at, nil)
      change set_attribute(:completed_by_id, nil)
      change set_attribute(:overdue_notified_on, nil)
    end

    # System action: the digest worker's claim on a `task.overdue` event, so
    # the same task doesn't re-fire that event every day it stays overdue (the
    # email digest, by contrast, is SUPPOSED to repeat daily — see
    # `KilnCMS.Notifications.TaskDigestWorker`). Written in the same
    # transaction as the dispatch, and atomic: the check reads the row in the
    # UPDATE itself, so of two runs that both read the task as newly overdue,
    # the second is refused rather than firing again (#1659).
    update :mark_overdue_notified do
      accept []

      change atomic_update(
               :overdue_notified_on,
               expr(
                 if is_nil(overdue_notified_on) do
                   today()
                 else
                   error(Ash.Error.Changes.InvalidAttribute, %{
                     field: :overdue_notified_on,
                     message: "task.overdue already claimed for this task"
                   })
                 end
               )
             )
    end

    read :for_content do
      argument :content_type, :string, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false

      filter expr(content_type == ^arg(:content_type) and content_id == ^arg(:content_id))
      prepare build(sort: [inserted_at: :asc])
    end

    read :for_block do
      description "A single block's tasks — the block-anchored twin of `Comment.for_block`."
      argument :content_type, :string, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false
      argument :block_id, :uuid, allow_nil?: false

      filter expr(
               content_type == ^arg(:content_type) and content_id == ^arg(:content_id) and
                 block_id == ^arg(:block_id)
             )

      prepare build(sort: [inserted_at: :asc])
    end

    read :open_for_content do
      description """
      Every open task on a piece of content, block-anchored or not — one query
      the editor groups by `block_id` in memory to drive per-block counts.

      Deliberately not a grouped/aggregate read: an editor open on a document
      has tens of tasks, not thousands, and returning the rows means the same
      query serves both the gutter counts and the task list without a second
      round trip. Grouping server-side would save nothing and cost a read that
      can't show *which* tasks.
      """

      argument :content_type, :string, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false

      filter expr(
               content_type == ^arg(:content_type) and content_id == ^arg(:content_id) and
                 status == :open
             )

      prepare build(sort: [inserted_at: :asc])
    end

    read :for_assignee do
      description "An assignee's open tasks (the my-tasks queue)."
      argument :assignee_id, :uuid, allow_nil?: false

      filter expr(assignee_id == ^arg(:assignee_id) and status == :open)
      prepare build(sort: [due_on: :asc_nils_last])
    end

    # Org-wide, system reads (calendar chips + the digest worker) — scoped by
    # tenant, not by actor, since both callers already resolve their own
    # authorization context (calendar: the viewing editor; digest: a cron job
    # with none).
    read :open_due_between do
      description "Open tasks due within a date window (calendar chips, digest)."
      argument :from, :date, allow_nil?: false
      argument :to, :date, allow_nil?: false

      filter expr(
               status == :open and not is_nil(due_on) and due_on >= ^arg(:from) and
                 due_on <= ^arg(:to)
             )

      prepare build(sort: [due_on: :asc])
    end

    read :due_within do
      description "Open tasks due today-or-earlier, or within `to` (the digest worker)."
      argument :to, :date, allow_nil?: false

      filter expr(status == :open and not is_nil(due_on) and due_on <= ^arg(:to))
      prepare build(sort: [due_on: :asc])
    end

    read :newly_overdue do
      description "Open, overdue tasks that haven't fired a task.overdue event yet."

      filter expr(
               status == :open and not is_nil(due_on) and due_on < today() and
                 is_nil(overdue_notified_on)
             )
    end
  end

  policies do
    bypass KilnCMS.CMS.Checks.OrgAdmin do
      authorize_if always()
    end

    # Editor-facing only — no audience/public-read carve-out, same as Comment:
    # a task is never part of a delivered document.
    #
    # The editor grant follows the editorial read scope (`readable_types`) by
    # the task's own `content_type` (`Checks.EditorialAnchorReadable`), as on
    # Comment: an editor scoped to posts neither sees, assigns, edits,
    # completes nor reopens a task on a page — not even one assigned to them.
    # `AssigneeReadsContentType` keeps such tasks from being handed to them.
    #
    # The system actor is admitted for the same two action types (#1402):
    # `KilnCMS.Automation.RuleWorker` assigns an intelligence reaction's
    # findings as a task (#946) and probes for an open lifecycle review before
    # creating another. `AssigneeIsEditor` still vets the assignee — validations
    # run whatever the actor is — and `creator_id` stays unstamped, since the
    # actor has no `:id`: `created_by_rule_id` is the provenance.
    #
    # Publishing (`KilnCMS.CMS.Bookkeeping.system/0`) and the task digest
    # (`KilnCMS.Notifications.system/0`) read tasks too, and only read them
    # (#1747).
    policy action_type([:create, :read]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :automation}
      authorize_if KilnCMS.CMS.Checks.EditorialAnchorReadable
      forbid_unless action_type(:read)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: [:cms_bookkeeping, :notifications]}
    end

    # Of the updates, the system actor may run two ONLY (#1659):
    #   * `:complete` — a publish completes the record's open tasks
    #     (`Changes.AutoCompleteTasks`, as `KilnCMS.CMS.Bookkeeping.system/0`),
    #     and a scheduled publish has no person to do it as;
    #   * `:mark_overdue_notified` — the task digest's "already fired
    #     task.overdue" claim (`Notifications.TaskDigestWorker`).
    # Reassigning, editing or reopening a task stays an editor's. Each update
    # is admitted to its own caller only (#1747): the automation worker, which
    # opens tasks, may not complete one.
    policy action_type(:update) do
      authorize_if KilnCMS.CMS.Checks.EditorialAnchorReadable
      forbid_unless action([:complete, :mark_overdue_notified])

      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :cms_bookkeeping, action: :complete}

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :notifications, action: :mark_overdue_notified}
    end
  end

  # Multi-tenancy (epic #336): a task belongs to the same site as the content
  # it targets. `global?: true` keeps the tenant optional.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant on a scoped
    # create, else the default org; never accepted from input.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # Soft polymorphic reference to the content item (matches Comment /
    # Consent / HistoryAnchor), not an FK — has to reach dynamic `:entry`
    # types too.
    attribute :content_type, :string, allow_nil?: false, public?: true
    attribute :content_id, :uuid, allow_nil?: false, public?: true

    # Optional narrowing to one block (`Kiln.Block`'s `uuid_primary_key :id`),
    # not FK-checked — blocks are embedded in a jsonb array, not a table, the
    # same reason `Comment.block_id` is soft. Unlike `Comment`'s, nullable:
    # `nil` is a task on the whole document, which is every task that existed
    # before this column and the default for the settings-panel form.
    attribute :block_id, :uuid do
      allow_nil? true
      public? true
    end

    attribute :due_on, :date, public?: true
    attribute :note, :string, public?: true, constraints: [max_length: KilnCMS.Limits.paragraph()]

    # Whether publishing this task's content completes it (#818).
    #
    # **`nil` is a third value, not a missing one**: it means "whatever the site
    # is set to" (`SiteEditorialSettings.auto_complete_tasks_on_publish`).
    # `true`/`false` override that for this task alone, which is the case the
    # site setting cannot serve — a follow-up task deliberately outliving the
    # publish it hangs off.
    #
    # So `allow_nil? true` and no default. A default of `true` here would be a
    # different feature: every task would carry an explicit opt-in written at
    # assign time, and changing the site setting afterwards would move none of
    # them. Resolve the pair with `KilnCMS.CMS.TaskSettings.auto_complete?/2`.
    attribute :auto_complete_on_publish, :boolean do
      allow_nil? true
      public? true
    end

    attribute :status, :atom do
      constraints one_of: [:open, :done]
      default :open
      allow_nil? false
      public? true
    end

    # Who raised this task, in kind rather than by creator. `:manual` is an
    # editor assigning work; `:lifecycle_review` is one raised automatically
    # because a record's freshness lapsed (docs/content-lifecycles.md);
    # `:intelligence_finding` is one raised by an editorial-intelligence
    # reaction's `deliver_as: "task"` (#946) — a distinct kind from
    # `:lifecycle_review` since it isn't a freshness sweep (#1252 review).
    #
    # A column rather than a convention on `note`, because it is what makes the
    # automated half *idempotent*: a daily sweep re-fires for as long as content
    # stays overdue, and "is there already an open lifecycle task on this
    # content" has to be a query, not a string match on a human-editable field.
    # It is also the axis the task list filters on — an editor who wants to see
    # what they personally were asked to do should not have to wade through a
    # quarter's worth of automated review reminders.
    attribute :kind, :atom do
      constraints one_of: [:manual, :lifecycle_review, :intelligence_finding]
      default :manual
      allow_nil? false
      public? true
    end

    attribute :completed_at, :utc_datetime_usec do
      writable? false
      public? true
    end

    attribute :completed_by_id, :uuid do
      writable? false
      public? true
    end

    # Set when the digest worker claims the `task.overdue` event for this task,
    # in the same transaction as its dispatch, so it fires once rather than
    # once per day — see `:mark_overdue_notified`. Cleared on reassignment/due-date change/reopen.
    attribute :overdue_notified_on, :date do
      writable? false
      public? false
    end

    # The user who created the task — stamped from the acting user, not
    # accepted from input.
    #
    # `allow_nil? true` (#946): an editorial-intelligence reaction assigns a
    # task with no actor at all (see `KilnCMS.Automation.RuleWorker`), so
    # there is no user to stamp — the stamping `change` in `:assign` simply
    # leaves this unset in that case. `created_by_rule_id` carries the honest
    # provenance instead of inventing a system user (see that attribute).
    attribute :creator_id, :uuid do
      allow_nil? true
      writable? false
      public? true
    end

    # Which automation rule assigned this task, when nothing did (#946) — set
    # only when `creator_id` is nil. A bare uuid, not FK-checked, matching the
    # `automation_rule_id` precedent on `KilnCMS.Social.Post` /
    # `KilnCMS.Newsletter.NewsletterSend`.
    attribute :created_by_rule_id, :uuid, public?: true

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :assignee, KilnCMS.Accounts.User do
      allow_nil? false
      attribute_writable? true
      public? true
    end

    belongs_to :creator, KilnCMS.Accounts.User do
      source_attribute :creator_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :completed_by, KilnCMS.Accounts.User do
      source_attribute :completed_by_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end
end
