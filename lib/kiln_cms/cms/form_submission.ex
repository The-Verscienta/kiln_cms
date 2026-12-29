defmodule KilnCMS.CMS.FormSubmission do
  @moduledoc """
  One accepted submission of an admin-defined `Form`: the coerced `data` map
  (only defined field keys, JSON-native values), a moderation `status`, and
  when it arrived. Privacy-first like the rest of the analytics surface: **no
  IP, no user agent** — rate limiting uses the IP transiently and discards it.

  Written exclusively by `KilnCMS.Forms.submit/3` (validation, honeypot, and
  rate limiting happen there); admin-only to read, moderate, delete, or export.
  The form pipeline's mail workers read one submission back by id
  (`:for_delivery`, #2992), so their jobs carry no submitted data.

  ## Moderation (#477)

  Every create is scored by `KilnCMS.CMS.Changes.ScoreFormSubmission` against
  the `Kiln.Forms.SpamCheck` registry: `spam_score` is the summed weight of
  every check that flagged it, and `status` starts `:spam` once that score
  clears `Kiln.Forms.SpamCheck.threshold/0`, `:new` otherwise. An admin can
  correct either direction with `:mark_spam`/`:mark_reviewed` — the latter
  covers both "reviewed a `:new` one" and "the scorer was wrong, this is
  fine", since both mean a human looked and it's not spam.

  `:spam` rows are excluded from the autoresponder/webhook dispatch (the
  private `record/3` inside `KilnCMS.Forms.submit/3`) and pruned after
  `Application.compile_env(:kiln_cms, [:forms, :spam_retention_days], 30)`
  days by a nightly `AshOban` trigger.

  ## Retention (#2265)

  Every entry, whatever its status, is deleted once its form's retention has
  passed (`KilnCMS.Forms.Retention`: the form's own `retention_days`, else the
  site default, else never), by `:prune_expired`, which
  `KilnCMS.Forms.RetentionWorker` runs daily. `:erase_by_email` deletes a
  site's entries that hold one address, for an erasure request. Both record a
  `form_entries_deleted` security event.

  ## Files (part of #2263)

  A file attached to an entry (`KilnCMS.CMS.FormFile`) is deleted with it,
  whichever way the entry goes: the row outlives the entry, unlinked, and
  `KilnCMS.Forms.FileSweepWorker` deletes its file. Each deletion here queues
  that at once.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshOban, AshAdmin.Resource]

  require Ash.Query

  # Days a `:spam` row is kept before the nightly prune. Non-spam rows are
  # never pruned by this trigger.
  @spam_retention_days Application.compile_env(:kiln_cms, [:forms, :spam_retention_days], 30)

  @doc "Days a spam-flagged submission is retained before the nightly prune."
  @spec spam_retention_days() :: pos_integer()
  def spam_retention_days, do: @spam_retention_days

  # Named rather than "not spam" (#3508), so a status a newer release adds is
  # held until that release runs again.
  @counted_statuses [:new, :reviewed]
  @known_statuses @counted_statuses ++ [:spam]

  @doc """
  The statuses of an accepted entry: one that is mailed, dispatched and counted
  toward a form's entry limits. Neither `:spam` nor a status this release
  doesn't know (`KilnCMS.Types.UnknownAtom`) is one.
  """
  @spec counted_statuses() :: [atom()]
  def counted_statuses, do: @counted_statuses

  admin do
    resource_group :content
    table_columns [:form_id, :status, :spam_score, :inserted_at]
  end

  postgres do
    table "form_submissions"
    repo KilnCMS.Repo

    references do
      reference :form, on_delete: :delete
    end

    custom_indexes do
      # The per-address entry limit's count (#3843,
      # `KilnCMS.CMS.Changes.EnforceFormEntryLimits`): one form's non-spam
      # entries from one address. Not led by `org_id`: a form belongs to one
      # site, so `form_id` already narrows to it. CONCURRENTLY: a plain build
      # blocks this table's writes, and so every form submission.
      index [:form_id, :limit_email],
        name: "form_submissions_limit_email_index",
        where: "status <> 'spam'",
        all_tenants?: true,
        concurrently: true
    end
  end

  oban do
    use_tenant_from_record? true

    triggers do
      # Nightly spam-row prune — mirrors WebhookDelivery's ledger prune.
      # Legitimate submissions (:new/:reviewed) are never touched by this.
      trigger :prune_spam do
        action :destroy
        queue :default
        scheduler_cron "35 3 * * *"
        list_tenants KilnCMS.Accounts.ListOrgIds

        where expr(status == :spam and inserted_at <= ago(^@spam_retention_days, :day))

        worker_read_action :read
        worker_module_name KilnCMS.CMS.FormSubmission.Workers.PruneSpam
        scheduler_module_name KilnCMS.CMS.FormSubmission.Schedulers.PruneSpam
      end
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:form_id, :data, :locale]

      # Not stored — only the scorer's `Kiln.Forms.SpamCheck.Checks.FillTime`
      # reads it, via the change below. `KilnCMS.Forms.submit/3` computes it
      # from a signed render-time token; a headless/JSON caller with no
      # rendered page to time simply omits it.
      argument :fill_time_ms, :integer

      # What human verification decided (#2249), from
      # `KilnCMS.Challenge.Gate.form/3`; nil when the form asked for none.
      # Stored on `challenge` below by the scorer, which also holds every
      # outcome but `:passed` as spam.
      argument :challenge, :atom,
        constraints: [one_of: [:passed, :missing, :wrong_host, :unavailable]]

      change KilnCMS.CMS.Changes.ScoreFormSubmission

      # The form's entry limits (#2264), after scoring: a full form refuses
      # spam too, but spam never counts and is never refused per address.
      change KilnCMS.CMS.Changes.EnforceFormEntryLimits

      # The files sent with it (#2263), linked once it is stored.
      change KilnCMS.CMS.Changes.AttachFormFiles
    end

    # Confirmed spam: the scorer missed it, or an admin caught something new.
    #
    # Neither re-mark touches an entry whose status this release doesn't know
    # (#3508): the newer release that wrote it decides what becomes of it.
    update :mark_spam do
      accept []
      change filter(expr(status in ^@known_statuses))
      change set_attribute(:status, :spam)
    end

    # A human looked and it's not spam — whether it started `:new` or the
    # scorer flagged it wrongly. Either way the mail/webhook gate
    # (`KilnCMS.Forms.record/3`) only ever runs once, at submit time, so
    # correcting a false positive here does not retroactively fire them.
    #
    # Taking an entry out of spam makes it count towards `max_entries`, so a
    # full form refuses it (#3813) with the same `FormEntryLimit` error and
    # lock a submission gets. `:new` → `:reviewed` counts nothing new and is
    # never refused; the per-address limit only ever refuses new submissions.
    update :mark_reviewed do
      accept []
      require_atomic? false
      change filter(expr(status in ^@known_statuses))
      change set_attribute(:status, :reviewed)
      change KilnCMS.CMS.Changes.EnforceFormEntryLimits
    end

    # Submissions of one form, newest first, optionally filtered by
    # moderation status (the form-builder Entries tab).
    read :recent_for_form do
      argument :form_id, :uuid, allow_nil?: false
      argument :status, :atom, constraints: [one_of: [:new, :reviewed, :spam]]

      filter expr(
               form_id == ^arg(:form_id) and
                 (is_nil(^arg(:status)) or status == ^arg(:status))
             )

      prepare build(sort: [inserted_at: :desc], limit: 100)
    end

    # The CSV export's read: same filter as above, no row cap.
    read :for_export do
      argument :form_id, :uuid, allow_nil?: false
      argument :status, :atom, constraints: [one_of: [:new, :reviewed, :spam]]

      filter expr(
               form_id == ^arg(:form_id) and
                 (is_nil(^arg(:status)) or status == ^arg(:status))
             )

      prepare build(sort: [inserted_at: :desc])
    end

    # The one submission a form mail job was queued for (#2992): the
    # notification and autoresponder workers carry the submission's id, not
    # its data, and read it back here when they run, as `Forms.system/0`.
    # Scoped by the action itself to the one id the job names, so the grant
    # below cannot list submissions.
    read :for_delivery do
      get? true
      argument :id, :uuid, allow_nil?: false
      filter expr(id == ^arg(:id))
    end

    # How many of one form's submissions carry `key` in their `data` (#2345):
    # the form builder's notice after a field rename, which entries stay
    # under the old key. Counted by key name, so entries left by a deleted
    # field of the same name count too, and so do `:spam` rows.
    #
    # A generic action rather than a count over a filtered read, so a refused
    # caller gets `{:error, %Ash.Error.Forbidden{}}` instead of a read that
    # silently counts 0. Admin-only under the policy below: `OrgAdmin` is the
    # one check that admits it, and `forbid_unless action([:create,
    # :for_delivery])` refuses everyone else, the `:forms` system actor
    # included. The count itself reads with the caller's actor and tenant.
    action :count_with_key, :integer do
      argument :form_id, :uuid, allow_nil?: false

      argument :key, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      run fn input, context ->
        form_id = input.arguments.form_id
        key = input.arguments.key

        __MODULE__
        |> Ash.Query.filter(form_id == ^form_id and fragment("jsonb_exists(?, ?)", data, ^key))
        |> Ash.count(Ash.Context.to_opts(context))
      end
    end

    # Moves one form's stored values from key `from` to key `to` (#2344): the
    # form builder's opt-in "rename the key in these entries" after a field's
    # machine name changed. One SQL `UPDATE`, in the action's transaction with
    # the audit event, so it is all or nothing however many entries the form
    # has. A row that already holds `to` is
    # left as it is and counted as skipped: a value is never overwritten.
    #
    # Admin-only under the policy below, like `:count_with_key`. The checks it
    # makes before writing (`to` is a current field, `from` is not) are in
    # `KilnCMS.CMS.FormSubmission.RenameKey`.
    action :rename_key, :map do
      constraints fields: [
                    renamed: [type: :integer, allow_nil?: false],
                    skipped: [type: :integer, allow_nil?: false]
                  ]

      argument :form_id, :uuid, allow_nil?: false
      # The field that was renamed: it must still be named `to`.
      argument :field_id, :uuid, allow_nil?: false

      argument :from, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      argument :to, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      transaction? true
      run KilnCMS.CMS.FormSubmission.RenameKey
    end

    # Deletes one form's entries that are past its retention (#2265) and
    # returns how many went. The cutoff is never an argument: the action
    # reads the form and the site default itself, so a caller can only ever
    # delete what the form's own setting says is due. Run daily for every
    # form by `KilnCMS.Forms.RetentionWorker` as the `:form_retention` system
    # actor; admins may run it too. Not transactional: it deletes in batches,
    # each its own transaction, so a large backlog's progress survives a
    # timeout (#3813). See `KilnCMS.CMS.FormSubmission.PruneExpired`.
    action :prune_expired, :integer do
      argument :form_id, :uuid, allow_nil?: false

      transaction? false
      run KilnCMS.CMS.FormSubmission.PruneExpired
    end

    # An erasure request (#2265): deletes every entry of this site in which
    # any field's value is `email` (trimmed, case-insensitive) and returns
    # how many went. Admin-only. See `KilnCMS.CMS.FormSubmission.EraseByEmail`.
    action :erase_by_email, :integer do
      argument :email, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      transaction? true
      run KilnCMS.CMS.FormSubmission.EraseByEmail
    end
  end

  policies do
    # The nightly prune trigger runs as a system job.
    bypass AshOban.Checks.AshObanInteraction do
      authorize_if always()
    end

    # Submission contents are visitor-provided data — admin eyes only. The
    # accept pipeline (`KilnCMS.Forms.submit/3`) writes, after validating, as
    # `KilnCMS.Forms.system/0` (#1659), and the two form mail workers read the
    # one submission their job names back through `:for_delivery` (#2992).
    # Admitted to those two actions alone: the `:forms` system can record a
    # submission and read one by id, but never list, re-mark, delete or count
    # one (`:count_with_key` and `:erase_by_email` are admin-only).
    #
    # The retention prune (#2265) is its own subsystem, `:form_retention`,
    # admitted to `:prune_expired` alone: it deletes only what a form's own
    # retention says is due, and cannot read or list an entry.
    policy always() do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      forbid_unless action([:create, :for_delivery, :prune_expired])

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :forms, action: [:create, :for_delivery]}

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :form_retention, action: :prune_expired}
    end
  end

  changes do
    change KilnCMS.CMS.Changes.SweepFormFiles, on: [:destroy]
  end

  # Multi-tenancy (epic #336): a submission belongs to the same site as its form.
  # `global?: true` keeps the tenant optional; the delivery-path create
  # (`KilnCMS.Forms.record`, `authorize?: false`) MUST carry the form's tenant so
  # the submission lands in the right site (see `KilnCMS.Forms`).
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant (the form's org) on
    # the delivery-path create, else the default org.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # Coerced field values, keyed by FormField name.
    attribute :data, :map, allow_nil?: false, default: %{}, public?: true

    # The locale of the page the form was submitted from, when known.
    attribute :locale, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # Moderation status (#477). Not writable directly — only
    # `Changes.ScoreFormSubmission` (on create) and the `:mark_spam`/
    # `:mark_reviewed` actions ever set it. A `KnownAtom` (#3508): an entry in
    # a status this release doesn't know is held here. It is not mailed, not
    # counted (`counted_statuses/0`) and not re-marked.
    attribute :status, KilnCMS.Types.KnownAtom do
      constraints one_of: @known_statuses
      default :new
      allow_nil? false
      writable? false
      public? true
    end

    # The summed weight of every `Kiln.Forms.SpamCheck` that flagged this
    # submission — 0 for a clean one. Kept even when `status` is later
    # corrected by hand, so "the scorer thought this was a 65" stays visible
    # after an admin marks it reviewed.
    attribute :spam_score, :integer do
      default 0
      allow_nil? false
      writable? false
      public? true
    end

    # Human verification (#2249): `:passed`, or why the submission was held —
    # `:missing` (no token), `:wrong_host` (solved on a host this deployment
    # does not serve) or `:unavailable` (the provider could not answer, or
    # this node could not run the check). nil when the form asked for no
    # check. Set only by `Changes.ScoreFormSubmission`, from the create's
    # argument. A `KnownAtom` (#3508): an outcome this release doesn't know is
    # shown as its stored text.
    attribute :challenge, KilnCMS.Types.KnownAtom do
      constraints one_of: [:passed, :missing, :wrong_host, :unavailable]
      writable? false
      public? true
    end

    # The address the per-address entry limit counts this entry under
    # (#3843): the first email field, in form order, the submission filled,
    # trimmed and lowercased. nil when it filled none. Set on create by
    # `Changes.EnforceFormEntryLimits`, and stored so the count reads an
    # index instead of every entry's `data`; an entry keeps the address it
    # was counted under when the form's fields change later. The autoresponder
    # is mailed to this address only (`Autoresponder.charged_for?/2`).
    # Internal: not
    # in the API, the CSV export, or anything else that lists attributes.
    attribute :limit_email, :string do
      writable? false
      public? false
    end

    timestamps()
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :form, KilnCMS.CMS.Form do
      allow_nil? false
      public? true
    end
  end
end
