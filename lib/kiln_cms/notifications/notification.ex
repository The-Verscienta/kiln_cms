defmodule KilnCMS.Notifications.Notification do
  @moduledoc """
  One persisted in-app notification — the third channel of
  `KilnCMS.Notifications` (#1320), alongside the email and the Web Push it
  already dispatched.

  Until this existed, an editor who does not read email and has not granted
  push found out about an `@mention`, a returned-to-draft or a task assignment
  only by reopening the document. The bell and `/editor/inbox` read these rows.

  ## It is not a second recipient decision

  A row is written from the *same* place, and on the same already-filtered
  recipient list, that enqueues the mail job — `KilnCMS.Notifications`'
  `notify/4` and `enqueue_comment/5`, past `wants?/2`. That is the whole point
  of persisting here rather than at the lifecycle call sites: a reviewer who
  muted `notify_on_review_request` must not find the event waiting in their
  inbox anyway, and two independent recipient rules would drift the first time
  one of them changed. See that module's moduledoc.

  ## The subject is a soft-polymorphic anchor, and a snapshot

  `content_type` + `content_id` (+ optional `block_id`) — the same anchor
  `KilnCMS.CMS.Comment` and `KilnCMS.CMS.Task` use, and soft for the same
  reason: it has to resolve across compiled content types and dynamic `:entry`
  types alike, and `block_id` names a block that lives in a jsonb array rather
  than a table. `KilnCMS.Notifications.Link.editor_path/1` turns the trio into the
  console deep link.

  `title` (and `excerpt`, for a comment) are **copied at notify time** rather
  than loaded on read. Two reasons: the inbox would otherwise load N records
  across M content types to render one list, and a notification is a record of
  something that happened — an item that silently re-titles itself when the
  document is renamed is no longer a description of the event. The same values
  already travel in the email body, so this stores nothing the recipient was
  not entitled to at the moment they were notified.

  ## Reading is self-only, with no admin bypass

  `authorize_if expr(user_id == ^actor(:id))` is the whole read policy. There
  is deliberately **no** `bypass actor_attribute_equals(:role, :admin)` — the
  sibling `KilnCMS.Accounts.PushSubscription` has one so an operator can see
  where a device came from, but a notification list is a reading history: who
  was named in which review note, which drafts someone is watching. A platform
  admin has no operational need for it, and an install's operator reading it is
  precisely the thing a notification centre should not make easy.

  With no actor, `^actor(:id)` templates to `nil` and the filter reduces to
  `user_id == NULL`, which no row satisfies — a system read returns nothing
  rather than everything.

  ## Changes are announced, so a read on one device lands on the others

  Both updates carry `KilnCMS.Notifications.Changes.Announce`, which broadcasts
  a content-free `:notifications_changed` on the recipient's own topic after
  the write commits. The count is a view of the data rather than of one
  LiveView's clicks, so reading a notification on a phone drops the badge on
  the desktop — and a session that did not make the change is exactly the one
  that could not otherwise know. The create side is announced by
  `KilnCMS.Notifications.record_in_app/1`, its only caller.

  ## A document-level event is waiting once, not once per repeat

  A review request, publish notice or return to draft that is still **unread**
  for the same recipient and document is not recorded a second time (#1785):
  an editor submitting the same page twice left the reviewer two identical
  "asked for a review" rows. `KilnCMS.Notifications.record_in_app/1` checks
  with `:unread_about` under a transaction-scoped advisory lock on
  (tenant, recipient, event, document), so two submits racing each other
  still leave one row. Once the row is read, the next occurrence is new
  again. Comment, mention and task events are never collapsed: each is a
  different thing to read. Nor is `:withdrawn_page_still_shown` (#3980): two
  rows about one document are two endpoints' pages, or two withdrawals.
  `:about_check` keeps a job that runs twice from writing one check's row twice. A registration notice (`:registration_pending`,
  #2251) collapses the same way, anchored on the site (`content_id` is the
  org's id): it says the queue has someone in it, so a second applicant while
  it is unread adds nothing. A backup notice (`:backup_failed`,
  `:backup_partly_offsite`, #2229) collapses too, anchored on the default
  org, but is refreshed (`:refresh`) rather than left as it was: it says the
  newest run, so an admin opening it reads the failure that is current.

  `:notify` is the counterpart: system-only, because it writes a row addressed
  to somebody *other* than whoever acted. It is gated by `forbid_if
  actor_present()` rather than called with `authorize?: false`, so the policy
  still runs and still decides — an authenticated request that reaches this
  action is refused by a rule a reader can see, instead of by the absence of
  one.

  ## The actor's name is a snapshot, so erasure has to reach it

  `actor_name` sits in *other people's* inboxes, which is exactly where
  `KilnCMS.Accounts.Changes.AnonymizeUser` would never look. So each row also
  records the acting account's `actor_id` — never rendered, only the key
  erasure finds rows by — and `KilnCMS.Notifications.anonymize_actor/1` blanks
  both through `:forget_actor`, which is system-only on the same terms as
  `:notify`.
  """
  use Ash.Resource,
    otp_app: :kiln_cms,
    domain: KilnCMS.Notifications,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Limits
  alias KilnCMS.Notifications.Changes.Announce

  postgres do
    table "notifications"
    repo KilnCMS.Repo

    references do
      # A deleted account's notifications go with it: every row is addressed
      # to that one user and is meaningless without them.
      reference :user, on_delete: :delete
    end

    custom_indexes do
      # Every read this resource has is "one user's notifications, newest
      # first", within a tenant. One composite index serves the inbox list,
      # the dropdown, and — on its leading prefix — the unread count, which
      # additionally narrows on `read_at IS NULL`.
      index [:org_id, :user_id, :inserted_at], name: "notifications_user_lookup_index"

      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:actor_id],
        name: "notifications_actor_id_account_ref_index",
        all_tenants?: true,
        concurrently: true
    end
  end

  actions do
    defaults [:read]

    create :notify do
      description "Record one notification for one recipient (system-only — see the moduledoc)."
      primary? true

      accept [
        :user_id,
        :event,
        :content_type,
        :content_id,
        :block_id,
        :title,
        :excerpt,
        :actor_id,
        :actor_name,
        :details
      ]
    end

    read :for_user do
      description "The signed-in user's notifications, newest first (bell + inbox)."
      argument :user_id, :uuid, allow_nil?: false

      filter expr(user_id == ^arg(:user_id))
      prepare build(sort: [inserted_at: :desc])
    end

    read :unread_for_user do
      description "The unread subset — what the bell's count is a count of."
      argument :user_id, :uuid, allow_nil?: false

      filter expr(user_id == ^arg(:user_id) and is_nil(read_at))
      prepare build(sort: [inserted_at: :desc])
    end

    read :unread_about do
      description "An unread document-level row for one recipient, event and document (system-only — see the moduledoc)."

      argument :user_id, :uuid, allow_nil?: false
      argument :event, :atom, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false

      filter expr(
               user_id == ^arg(:user_id) and event == ^arg(:event) and
                 content_id == ^arg(:content_id) and is_nil(block_id) and is_nil(read_at)
             )

      prepare build(limit: 1)
    end

    read :about_check do
      description "One recipient's row about one read-back check, read or not (system-only — see the moduledoc)."

      argument :user_id, :uuid, allow_nil?: false
      argument :event, :atom, allow_nil?: false
      argument :content_id, :uuid, allow_nil?: false
      argument :check_id, :string, allow_nil?: false

      filter expr(
               user_id == ^arg(:user_id) and event == ^arg(:event) and
                 content_id == ^arg(:content_id) and
                 fragment("(?->>'check_id') = ?", details, ^arg(:check_id))
             )

      prepare build(limit: 1)
    end

    update :mark_read do
      description "Mark one notification read. Idempotent: re-marking keeps the first timestamp."
      accept []
      require_atomic? false

      # Not `set_attribute`: the first read is when the recipient actually saw
      # it, and a second click (or a bulk sweep passing over an already-read
      # row) must not move that timestamp forward.
      change fn changeset, _context ->
        case Ash.Changeset.get_data(changeset, :read_at) do
          nil -> Ash.Changeset.force_change_attribute(changeset, :read_at, DateTime.utc_now())
          _already_read -> changeset
        end
      end

      change Announce
    end

    update :mark_unread do
      description "Put one notification back in the unread count."
      accept []
      require_atomic? false
      change set_attribute(:read_at, nil)
      change Announce
    end

    # A collapsing row that is still unread, told the newer news (#2229): a
    # second backup failure while the first notice is unread says the newest
    # run, not the first. Never who it is for, its anchor or its read state.
    update :refresh do
      description "Replace an unread row's title, excerpt and details (system-only — see the moduledoc)."
      accept [:title, :excerpt, :details]
    end

    update :forget_actor do
      description "Blank who did it, for an erased account (system-only — see the moduledoc)."
      accept []
      change set_attribute(:actor_name, nil)
      change set_attribute(:actor_id, nil)
    end

    # The erased account's own inbox (#2514): the rows are addressed to it and
    # name what it was told, so erasure deletes them rather than leaving them
    # on a tombstone nobody can sign in to read.
    destroy :forget_recipient do
      description "Delete an erased account's own notifications (system-only — see the moduledoc)."
    end
  end

  policies do
    # Self-only, and nothing above it. No admin bypass — see the moduledoc.
    # Named rather than `action_type(:read)` so the notifier's own duplicate
    # check below is not also held to "is the recipient"; a read action added
    # later matches no policy and is refused until it is given one.
    policy action([:read, :for_user, :unread_for_user]) do
      authorize_if expr(user_id == ^actor(:id))
    end

    # The notifier's check for an unread row it is about to repeat (#1785).
    # Actor-less on the same terms as `:notify`, which it runs next to: it
    # answers "is this already waiting?" for a recipient who is not the
    # caller, so it is refused to any request carrying an actor.
    # `:about_check` is the same question about one read-back check (#3980).
    policy action([:unread_about, :about_check]) do
      forbid_if actor_present()
      authorize_if always()
    end

    # The recipient's own read state. Named rather than `action_type(:update)`
    # so the erasure sweep below is not also held to "is the recipient", which
    # an actor-less system write never is.
    policy action([:mark_read, :mark_unread]) do
      authorize_if expr(user_id == ^actor(:id))
    end

    # The notifier's refresh of a row it would otherwise repeat (#2229): the
    # row is addressed to someone other than whoever acted, as for `:notify`.
    policy action(:refresh) do
      forbid_if actor_present()
      authorize_if always()
    end

    # Erasure (`KilnCMS.Notifications.anonymize_actor/1` and
    # `forget_recipient/1`): the first rewrites rows that belong to other
    # recipients, the second deletes an erased account's own; both are the
    # system's, like `:notify`, and refused to any request carrying an actor.
    policy action([:forget_actor, :forget_recipient]) do
      forbid_if actor_present()
      authorize_if always()
    end

    # The write addresses someone other than whoever acted, so it cannot be
    # authorized against the actor at all: it is the notifier's, and the
    # notifier has none. A call carrying an actor is a request that found its
    # way here, and is refused.
    policy action(:notify) do
      forbid_if actor_present()
      authorize_if always()
    end
  end

  # Multi-tenancy (epic #336): a notification belongs to the site whose content
  # it is about. A user who edits two sites sees each site's notifications in
  # that site's console and not in the other's — the same scoping every other
  # editorial read already has. The other's inbox says at most how many are
  # unread there (`KilnCMS.Notifications.unread_on_other_sites/2`). `global?: true` outside strict mode keeps the
  # tenant optional, matching `KilnCMS.CMS.Task`.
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

    # Which event happened. The same names `KilnCMS.Notifications` dispatches
    # under, so one vocabulary covers all three channels — `:comment_mention`
    # included, which is a distinct event from `:comment_added` precisely
    # because being named is the stronger signal.
    #
    # `KnownAtom`, not `:atom`: an event a newer release added loads as
    # `KilnCMS.Types.UnknownAtom` instead of failing the bell, the inbox and
    # mark-all-read (#2509). Writes stay limited to the list below.
    attribute :event, KilnCMS.Types.KnownAtom do
      allow_nil? false
      public? true

      constraints one_of: [
                    :submitted_for_review,
                    :published,
                    :returned_to_draft,
                    :comment_added,
                    :comment_resolved,
                    :comment_mention,
                    :task_assigned,
                    # A retraction webhook that exhausted its retries (#1926),
                    # to the site's admins — `KilnCMS.Webhooks.RetractionLost`.
                    :retraction_lost,
                    # A webhook endpoint gave up its first delivery in a row,
                    # or was auto-disabled after too many, to the site's admins
                    # — `KilnCMS.Webhooks.HealthNotice`. `content_type`
                    # "webhook_endpoint", `content_id` the endpoint.
                    :webhook_failing,
                    :webhook_disabled,
                    # Someone confirmed their address and waits for approval
                    # (#2251), to the site's admins — one row per admin and
                    # site, about the queue rather than the applicant
                    # (`KilnCMS.Notifications.Registrations`).
                    :registration_pending,
                    # A security alert (#2245), to a site's member admins or the
                    # platform admins: `content_type` "security_alert_dispatch"
                    # ("platform_security_alert" for a platform alert, #2642),
                    # `content_id` the `KilnCMS.Security.AlertDispatch` row.
                    :security_alert,
                    # An `alerts_silenced` notice (#2245): someone made the site's
                    # alerts quieter. Same anchor as `:security_alert`.
                    :security_notice,
                    # A backup run failed, or reached only some of its off-site
                    # destinations (#2229), to every platform admin
                    # (`KilnCMS.Backups.ReportWorker`). `content_type`
                    # "platform_backups", `content_id` the default org's id;
                    # `details` names the run.
                    :backup_failed,
                    :backup_partly_offsite,
                    # A withdrawal's read-back check ended with the page still
                    # showing the document (#3980), to the site's admins —
                    # `KilnCMS.Readback.StillShownNotice`. Anchored on the
                    # document; `details` names the check.
                    :withdrawn_page_still_shown,
                    # A media item was restricted to an audience and the
                    # public files it used before could not be deleted, to the
                    # site's admins — `KilnCMS.Media.PublicCopyRemoval`.
                    # `content_type` "media_item", `content_id` the item.
                    :restricted_file_still_public
                  ]
    end

    # Soft polymorphic reference to the content the event happened on (matches
    # Comment / Task / Consent / HistoryAnchor), not an FK — it has to reach
    # dynamic `:entry` types too.
    attribute :content_type, :string do
      allow_nil? false
      public? true
      constraints max_length: Limits.identifier()
    end

    attribute :content_id, :uuid, allow_nil?: false, public?: true

    # The block the event is anchored to, when there is one — a comment thread
    # or a block-anchored task. `nil` is a document-level event. Soft, like
    # `Comment.block_id`: blocks live in a jsonb array, not a table, so a
    # deleted block leaves the notification pointing at a document rather than
    # cascading away.
    attribute :block_id, :uuid do
      allow_nil? true
      public? true
    end

    # The subject's title as it read when the event happened — see the
    # moduledoc on why this is a snapshot.
    attribute :title, :string do
      allow_nil? false
      public? true
      constraints max_length: Limits.line()
    end

    # A taste of the comment, for comment events. Already truncated by
    # `KilnCMS.Notifications` to the same length the email uses.
    attribute :excerpt, :string do
      allow_nil? true
      public? true
      constraints max_length: Limits.paragraph()
    end

    # What a security row's excerpt is made of (#2642): the alert's phase,
    # kind, change, count, display address and so on, so the bell and inbox
    # can say it in the reader's language (`KilnCMSWeb.NotificationText`).
    # `excerpt` keeps the English line, which is what a release without this
    # column shows. Nothing here the excerpt did not already say. A backup
    # notice names its run here (#2229), a registration notice its console URL
    # (#2515), and a still-shown notice its check, endpoint (masked) and look
    # (#3980). Nil for every other event.
    attribute :details, :map do
      allow_nil? true
      public? true
    end

    # Who did it, by their chosen display name. Nil for actor-less events
    # (scheduled publishing, automation) — privacy #214: never the email
    # local-part.
    attribute :actor_name, :string do
      allow_nil? true
      public? true
      constraints max_length: Limits.line()
    end

    # Which account did it — not rendered anywhere, and not an FK (accounts
    # are erased, never deleted). It exists so erasure can find the
    # `actor_name` snapshots above; see the moduledoc.
    attribute :actor_id, :uuid do
      allow_nil? true
      public? false
    end

    # When the recipient saw it. Nil = unread, which is what the bell counts.
    attribute :read_at, :utc_datetime_usec do
      allow_nil? true
      writable? false
      public? true
    end

    timestamps()
  end

  relationships do
    belongs_to :user, KilnCMS.Accounts.User do
      allow_nil? false
      attribute_writable? true
    end
  end
end
