defmodule KilnCMS.CMS.FormFile do
  @moduledoc """
  One file a visitor attached to a form entry (part of #2263): what it is and
  where its bytes are. The bytes are in **private** storage under
  `storage_key`; nothing links to them, and a site admin downloads them through
  `KilnCMSWeb.FormFileDownloadController`.

  `KilnCMS.Forms.Files` is the only writer, for a form's `:file` fields
  (`KilnCMS.Forms.Uploads`).

  ## The row outlives its entry

  Both foreign keys are `ON DELETE SET NULL`. An entry can go in many ways (a
  click, the spam prune, the retention prune and an erasure in plain SQL, a
  cascade from its deleted form), and the row left behind is the only record of
  which file to delete. A cascade would strand the file.

  `attached_at` is set once, when the row is linked to its entry, and tells the
  two kinds of unlinked row apart:

    * **set**: the entry is gone, whatever deleted it, or was refused after
      the file was stored (`:release`). The file is due now;
    * **not set**: an upload in progress, or one whose entry was never stored.
      It is due an hour after it began (`@abandoned_after`).

  ## Deleting

  `KilnCMS.Forms.FileSweepWorker` claims a due row (`:claim`), deletes the file
  and then the row (`:remove`). Claiming also clears the file's name, which can
  be a person's: a row may have to wait for its store. `:claim` and `:attach` are
  single `UPDATE`s that exclude each other: a claimed row can't be attached, and
  an attached row whose entry is there can't be claimed. So a file in use is
  never deleted, without a lock held while a remote store answers.

  ## Who may do what

  Reading is for site admins, like the entries. No person can write, admins
  included: the form pipeline registers and attaches (`:forms`), and the sweep
  claims and removes (`:form_file_sweep`). Not in JSON:API, GraphQL or MCP.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  # How long an upload may take to get its entry. Far past any request.
  @abandoned_after 60

  @cleared_filename "deleted"

  @doc "Minutes after which a file that never got an entry is deleted."
  @spec abandoned_after_minutes() :: pos_integer()
  def abandoned_after_minutes, do: @abandoned_after

  postgres do
    table "form_files"
    repo KilnCMS.Repo

    references do
      reference :form, on_delete: :nilify
      reference :form_submission, on_delete: :nilify
    end

    custom_indexes do
      # What the two foreign keys look up when a form or an entry is deleted.
      # Not led by `org_id`, which that lookup doesn't have.
      index [:form_id], name: "form_files_form_index", all_tenants?: true
      index [:form_submission_id], name: "form_files_submission_index", all_tenants?: true

      # The sweep: the unlinked rows of one site, in its order.
      index [:org_id, :sweep_claimed_at, :id],
        name: "form_files_unlinked_index",
        where: "form_submission_id IS NULL",
        all_tenants?: true
    end
  end

  actions do
    defaults [:read]

    # The download's read: the file only under the form and the entry it
    # belongs to, so a link with another entry's id finds nothing.
    read :for_download do
      get? true
      argument :id, :uuid, allow_nil?: false
      argument :form_id, :uuid, allow_nil?: false
      argument :form_submission_id, :uuid, allow_nil?: false

      filter expr(
               id == ^arg(:id) and form_id == ^arg(:form_id) and
                 form_submission_id == ^arg(:form_submission_id)
             )
    end

    # The sweep's work list. `claimed_before` is when the run began: a row it
    # has claimed since doesn't come back in the same run. Rows that failed
    # before come last, so they never keep the others waiting. The stores named
    # by `skip_operator` and `skip_profiles` are the ones this run leaves alone;
    # `only_new` leaves out every row that was ever claimed.
    read :due do
      argument :claimed_before, :utc_datetime_usec, allow_nil?: false
      argument :limit, :integer, allow_nil?: false, constraints: [min: 1, max: 1000]
      argument :only_new, :boolean, allow_nil?: false, default: false
      argument :skip_operator, :boolean, allow_nil?: false, default: false
      argument :skip_profiles, {:array, :uuid}, allow_nil?: false, default: []

      filter expr(
               is_nil(sweep_claimed_at) or
                 (not (^arg(:only_new)) and sweep_claimed_at < ^arg(:claimed_before))
             )

      filter expr(
               (is_nil(storage_profile_id) and not (^arg(:skip_operator))) or
                 (not is_nil(storage_profile_id) and
                    storage_profile_id not in ^arg(:skip_profiles))
             )

      filter expr(
               is_nil(form_submission_id) and
                 (not is_nil(attached_at) or inserted_at <= ago(^@abandoned_after, :minute))
             )

      prepare build(sort: [sweep_claimed_at: :asc_nils_first, id: :asc])

      prepare fn query, _context ->
        Ash.Query.limit(query, Ash.Query.get_argument(query, :limit))
      end
    end

    # Before the file is stored, so that a crash leaves a row without a file
    # and never a file without a row.
    create :register do
      primary? true

      accept [
        :form_id,
        :field_name,
        :filename,
        :content_type,
        :byte_size,
        :sha256,
        :storage_key,
        :storage_profile_id,
        :scanned_at
      ]
    end

    # Once the store has said it has the file.
    update :mark_stored do
      accept []
      change filter(expr(is_nil(stored_at) and is_nil(sweep_claimed_at)))
      change set_attribute(:stored_at, &DateTime.utc_now/0)
    end

    # Links the file to its entry, once, and only to an entry of the form it
    # was uploaded to. A row whose file was never stored, one the sweep has
    # claimed, or one already linked matches nothing and is refused as stale.
    update :attach do
      accept []
      argument :form_id, :uuid, allow_nil?: false
      argument :form_submission_id, :uuid, allow_nil?: false

      change filter(
               expr(
                 is_nil(attached_at) and is_nil(form_submission_id) and not is_nil(stored_at) and
                   is_nil(sweep_claimed_at) and form_id == ^arg(:form_id)
               )
             )

      change set_attribute(:form_submission_id, arg(:form_submission_id))
      change set_attribute(:attached_at, &DateTime.utc_now/0)
    end

    # Given up by the form pipeline: the entry this file came with was refused
    # after the file was stored (a full form, a second file that failed). Due
    # now instead of in an hour, like the file of a deleted entry.
    update :release do
      accept []

      change filter(
               expr(
                 is_nil(attached_at) and is_nil(form_submission_id) and is_nil(sweep_claimed_at)
               )
             )

      change set_attribute(:attached_at, &DateTime.utc_now/0)
    end

    # Taken by the sweep before it deletes the file. Repeats the conditions of
    # `:due`: the row was read a moment ago. Claiming a claimed row again is
    # how a run that failed is retried.
    update :claim do
      accept []

      change filter(
               expr(
                 is_nil(form_submission_id) and
                   (not is_nil(attached_at) or inserted_at <= ago(^@abandoned_after, :minute))
               )
             )

      change set_attribute(:sweep_claimed_at, &DateTime.utc_now/0)
      change set_attribute(:filename, @cleared_filename)
    end

    # The file was found and is about to be deleted.
    update :start_delete do
      accept []
      change filter(expr(is_nil(form_submission_id) and not is_nil(sweep_claimed_at)))
      change set_attribute(:delete_started_at, &DateTime.utc_now/0)
    end

    # After the file is gone.
    destroy :remove do
      primary? true
      change filter(expr(is_nil(form_submission_id) and not is_nil(sweep_claimed_at)))
    end
  end

  policies do
    # A visitor's document: site admins only, like the entry it came with. The
    # sweep reads its own work list and nothing else.
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      forbid_unless action(:due)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :form_file_sweep, action: :due}
    end

    # No clause for a person: a row an admin could write names any private
    # file as one to serve, or to delete.
    policy action_type([:create, :update, :destroy]) do
      forbid_unless action([
                      :register,
                      :mark_stored,
                      :attach,
                      :release,
                      :claim,
                      :start_delete,
                      :remove
                    ])

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :forms, action: [:register, :mark_stored, :attach, :release]}

      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: :form_file_sweep, action: [:claim, :start_delete, :remove]}
    end
  end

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

    # Every field is `public? false`: this table has no API surface.

    # The form field's machine name. Moved by `FormSubmission`'s `:rename_key`.
    attribute :field_name, :string do
      allow_nil? false
      public? false
      constraints max_length: KilnCMS.Limits.identifier()
    end

    # What the visitor called it, cleaned (`KilnCMS.Forms.Files.clean_filename/2`).
    # `sensitive?`, like the storage key: not in a log or a crash report.
    attribute :filename, :string,
      allow_nil?: false,
      public?: false,
      sensitive?: true,
      constraints: [max_length: 255]

    # From the file's bytes, never from the browser.
    attribute :content_type, :string, allow_nil?: false, public?: false
    attribute :byte_size, :integer, allow_nil?: false, public?: false

    # Of the bytes that were scanned, which are the bytes that are stored.
    attribute :sha256, :string, allow_nil?: false, public?: false

    attribute :storage_key, :string, allow_nil?: false, public?: false, sensitive?: true

    # The store the file went to, like `MediaItem.storage_profile_id`: nil is
    # the operator's. The file is read and deleted there, whatever store the
    # site uses now (#1559).
    attribute :storage_profile_id, :uuid, public?: false

    attribute :scanned_at, :utc_datetime_usec, allow_nil?: false, public?: false

    # When the store said it had the file. Not set: nothing says it ever did.
    attribute :stored_at, :utc_datetime_usec, writable?: false, public?: false
    attribute :attached_at, :utc_datetime_usec, writable?: false, public?: false
    attribute :sweep_claimed_at, :utc_datetime_usec, writable?: false, public?: false
    # When the sweep found the file and set out to delete it. If it is missing
    # after that, this is why.
    attribute :delete_started_at, :utc_datetime_usec, writable?: false, public?: false

    timestamps()
  end

  relationships do
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end

    belongs_to :form, KilnCMS.CMS.Form do
      attribute_writable? true
      public? false
    end

    belongs_to :form_submission, KilnCMS.CMS.FormSubmission do
      attribute_writable? false
      public? false
    end
  end

  identities do
    # One file per field. Unlinked rows (NULL) never collide.
    identity :one_per_field, [:form_submission_id, :field_name]
    identity :unique_storage_key, [:storage_key]
  end
end
